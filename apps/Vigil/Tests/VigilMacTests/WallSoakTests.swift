import Foundation
import XCTest
import VigilCore
import VigilStream
@testable import VigilMac

// 2.5C item 8 — the 2.5 soak, opt-in like the Keychain gate.
//
// Four consumers on TWO publishers of the repo's LOCAL RTSP test
// source (`scripts/teststream.sh start`: mediamtx on loopback; it
// publishes /main + /sub AND relays them under the Axis channel paths,
// so the soak dials 101/102 through the PRODUCTION
// `IPCamKitStreamSource` — the soak adds no source of its own).
//
// Two distinct stream ids x two consumers each = four consumers, TWO
// hub sessions — the 2.5C budget's shared-key path, loaded, for ten
// minutes, through the real 2.1 hub: connect, dedup, fan-out,
// per-consumer iteration, teardown.
//
// What it measures: `phys_footprint` (the footprint jetsam and Xcode
// report) and `resident_size`, RAW at t=0, every minute, and at the
// end — no smoothing, no normalization; every line is printed verbatim
// and the gate reads the raw bytes, not the printed MB.
//
// Gate: growth of phys_footprint AFTER the first minute stays under
// 50 MB — minute one is warm-up (sessions dial, buffers ramp; that is
// not a leak).
//
// What this soak is NOT, stated honestly:
//   * a decode soak — no VideoToolbox: the seam below TileViewModel is
//     driven straight, and 2.2's law forbids describing a decoder from
//     parameter sets nobody probed. The full HUB path is the load;
//   * the real-camera run — that stays OPEN, an operator card with a
//     real network.
//
// Opt-in marker (AppKeychainGateTests law: a hosted test inherits
// neither shell env nor argv — the switch is a FILE):
//   scripts/teststream.sh start && touch ~/.vigil-soak-gate
//   (or just run: apps/Vigil/soak.sh)
final class WallSoakTests: XCTestCase {
    /// 10 minutes, the card. Dry-run override: soak.sh writes
    /// ~/.vigil-soak-seconds (echo 60 > that file by hand works too).
    private func soakSeconds() -> Int {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let raw = try? String(contentsOf: home.appendingPathComponent(".vigil-soak-seconds"),
                                encoding: .utf8),
           let n = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           n >= 10 {
            return n
        }
        return 600
    }

    // MARK: - The two Mach readings, raw

    /// `task_vm_info` — phys_footprint, the number the 50 MB gate reads.
    private func physFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size
                                           / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { raw in
            raw.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { ints in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), ints, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }

    /// `mach_task_basic_info` — resident_size, printed beside it,
    /// never gated (it disagrees with footprint by design; both shown).
    private func residentSize() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size
                                           / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { raw in
            raw.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { ints in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), ints, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return info.resident_size
    }

    /// One printed + remembered reading. The MB column is display;
    /// the gate works on the raw bytes carried in `marks`.
    private func sample(_ atSecond: Int, into marks: inout [(Int, UInt64)]) {
        let physMB = physFootprint().map { Double($0) / 1_048_576 } ?? -1
        let residentMB = residentSize().map { Double($0) / 1_048_576 } ?? -1
        print(String(format: "soak t=%3ds  phys_footprint=%.1f MB  resident_size=%.1f MB",
                     atSecond, physMB, residentMB))
        if let phys = physFootprint() { marks.append((atSecond, phys)) }
    }

    // MARK: - The soak

    func testFourLocalSessionsTenMinuteGrowthGate() async throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let marker = home.appendingPathComponent(".vigil-soak-gate")
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: marker.path),
            "opt-in soak: scripts/teststream.sh start, then touch ~/.vigil-soak-gate "
            + "(or run apps/Vigil/soak.sh)")

        let duration = soakSeconds()
        // The production source, the production hub — the soak adds
        // nothing between the wall's seam and the wire but a loopback
        // config the publisher answers.
        let hub = StreamHub(secrets: Self.soakSecrets(), lockout: Self.tempGuard(),
                            makeSource: { IPCamKitStreamSource() })
        let streaming = HubTileStreaming(hub: hub)

        // Shared-key dedup wants ONE device id per stream path: two
        // consumers of a path share its session, so the deviceId names
        // the PATH and both consumers ask for the same key.
        let consumers: [(deviceId: String, profile: StreamProfile)] = [
            ("soak-main", Self.channelProfile(id: "101", role: .main,
                                              codec: "h264", 1920, 1080, 30)),
            ("soak-main", Self.channelProfile(id: "101", role: .main,
                                              codec: "h264", 1920, 1080, 30)),
            ("soak-sub", Self.channelProfile(id: "102", role: .sub,
                                             codec: "h265", 640, 360, 15)),
            ("soak-sub", Self.channelProfile(id: "102", role: .sub,
                                             codec: "h265", 640, 360, 15)),
        ]

        var pumps: [Task<Int, Never>] = []
        var feeds: [any TileFeed] = []
        for consumer in consumers {
            let device = DeviceConfig(id: consumer.deviceId, vendor: .axis,
                                      host: "127.0.0.1", rtspPort: 8554,
                                      username: "soak")
            let feed = try await streaming.start(device: device,
                                                 profile: consumer.profile)
            feeds.append(feed)
            // The load: a detached pump, counting samples — the real
            // consumer's job minus the decode the header excuses.
            pumps.append(Task.detached(priority: .utility) {
                var n = 0
                while !Task.isCancelled, await feed.next() != nil { n += 1 }
                return n
            })
        }

        // t=0 + the minute cadence + the end; pumps keep draining
        // while the main task marks time.
        var marks: [(Int, UInt64)] = []
        sample(0, into: &marks)
        var elapsed = 0
        while elapsed < duration {
            let step = min(60, duration - elapsed)
            try await Task.sleep(nanoseconds: UInt64(step) * 1_000_000_000)
            elapsed += step
            sample(elapsed, into: &marks)
        }

        for feed in feeds { await feed.finish() }
        for pump in pumps { _ = await pump.value }
        await hub.stopAll()

        let marksMB = marks.map { String(format: "t=%ds %.1f MB", $0.0, Double($0.1) / 1_048_576) }
        print("soak marks: \(marksMB.joined(separator: " | "))")
        let gate = 50 * 1_048_576
        guard marks.count >= 2, let first = marks.first, let last = marks.last,
              first.0 < last.0 else {
            return XCTFail("soak collected too few marks to gate: \(marks.count)")
        }
        // "after the first minute": the baseline is the FIRST mark at
        // or after 60 s; a t=0 mark is warm-up, never the baseline.
        let baseline = marks.first { $0.0 >= 60 } ?? first
        let growth = Int64(last.1) - Int64(baseline.1)
        XCTAssertLessThan(growth, Int64(gate),
                          "phys_footprint grew "
                          + String(format: "%.1f", Double(growth) / 1_048_576)
                          + " MB after the first minute (gate 50 MB); "
                          + "marks: \(marksMB.joined(separator: " | "))")
    }

    // MARK: - Plumbing (loopback-only)

    private static func soakSecrets() -> any SecretStore {
        let store = MemorySecretStore()
        // The hub's write-first rule needs a stored item to dial at
        // all; the local publisher answers any digest challenge, so
        // this password is ceremony, not secret — and it never leaves
        // the process.
        try? store.setPassword("soak-local-loopback", for: "soak-main")
        try? store.setPassword("soak-local-loopback", for: "soak-sub")
        return store
    }

    private static func tempGuard() -> LockoutGuard {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-soak-guard-\(UUID().uuidString).json")
        return LockoutGuard(fileURL: url)
    }

    /// The publisher's declared shapes at the relayed channel ids
    /// (scripts/teststream.sh): 101 = main h264 1080p30,
    /// 102 = sub H.265 640x360. Names the source's fact, not an
    /// invention of this test.
    private static func channelProfile(id: String, role: StreamRole, codec: String,
                                       _ w: Int, _ h: Int, _ fps: Int) -> StreamProfile {
        StreamProfile(id: id, role: role, codec: codec, width: w, height: h, fps: fps)
    }
}
