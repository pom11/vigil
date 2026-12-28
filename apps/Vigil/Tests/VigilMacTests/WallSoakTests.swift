import Foundation
import XCTest
import IPCamKit
import VigilCore
import VigilStream
@testable import VigilMac

// 2.5C item 8 — the 2.5 soak, opt-in like the Keychain gate.
//
// Four consumers on TWO loopback publishers (`/main` + `/sub` of the
// repo's local mediamtx test source, `scripts/teststream.sh`) through
// the REAL 2.1 hub: two sessions, four shared-key consumers — the
// 2.5C budget's own shared path, loaded, for ten minutes.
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
//   * a decode soak — no VideoToolbox: no probe sits between a local
//     publisher and a decoder, and 2.2's law forbids describing a
//     decoder from invented parameter sets. What IS loaded is the
//     hub's full session machinery: connect, fan-out to shared
//     consumers, per-consumer iteration, teardown;
//   * the real-camera run — that stays OPEN, an operator card with a
//     real network.
//
// The source below is the ONLY non-production piece: production
// `IPCamKitStreamSource` hardcodes Axis channel paths, a loopback
// publisher has no such layout. The one app-TEST exception to the
// "ScriptedSource is the only source" law, opt-in and loopback-only.
//
// Opt-in marker (AppKeychainGateTests law: a hosted test inherits
// neither shell env nor argv — the switch is a FILE):
//   scripts/teststream.sh start && touch ~/.vigil-soak-gate
//   (or just run: apps/Vigil/soak.sh)
final class WallSoakTests: XCTestCase {
    /// 10 minutes, the card. Dry-run override: `echo 60 >
    /// ~/.vigil-soak-seconds` (the soak.sh env knob writes this file).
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
        let hub = StreamHub(secrets: Self.soakSecrets(), lockout: Self.tempGuard(),
                            makeSource: { LocalPublisherSource() })
        let streaming = HubTileStreaming(hub: hub)

        // Two distinct stream ids x two consumers each = four
        // consumers, TWO hub sessions — the shared-key path, loaded.
        let consumers: [(deviceId: String, path: String)] = [
            ("soak-a", "main"), ("soak-a2", "main"),
            ("soak-b", "sub"), ("soak-b2", "sub"),
        ]
        var pumps: [Task<Int, Never>] = []
        var feeds: [any TileFeed] = []
        for consumer in consumers {
            let device = DeviceConfig(id: consumer.deviceId, vendor: .axis,
                                      host: "127.0.0.1", rtspPort: 8554,
                                      username: "soak")
            let feed = try await streaming.start(
                device: device,
                profile: Self.publishedProfile(path: consumer.path))
            feeds.append(feed)
            // The load: a detached pump, counting samples — the real
            // consumer's job without the decode the header excuses.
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

    // MARK: - Plumbing (loopback-only, test-side)

    private static func soakSecrets() -> any SecretStore {
        let store = MemorySecretStore()
        // The hub's write-first rule needs a stored item to dial at
        // all; the mediamtx publisher answers any digest challenge,
        // so this password is ceremony, not secret — and it never
        // leaves the process.
        for id in ["soak-a", "soak-a2", "soak-b", "soak-b2"] {
            try? store.setPassword("soak-local-loopback", for: id)
        }
        return store
    }

    private static func tempGuard() -> LockoutGuard {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-soak-guard-\(UUID().uuidString).json")
        return LockoutGuard(fileURL: url)
    }

    private static func publishedProfile(path: String) -> StreamProfile {
        // The publisher's declared shapes (scripts/teststream.sh):
        // /main h264 1080p30, /sub hevc 640x360 at the published rate.
        // Names the source's fact, not an invention of this test.
        path == "main"
            ? StreamProfile(id: path, role: .main, codec: "h264", width: 1920, height: 1080, fps: 30)
            : StreamProfile(id: path, role: .sub, codec: "h265", width: 640, height: 360, fps: 15)
    }
}

/// The soak's source: loopback mediamtx paths verbatim
/// (`rtsp://127.0.0.1:8554/<path>`). Production's
/// `IPCamKitStreamSource` spells Axis channel paths, which no local
/// publisher serves; everything the hub does ABOVE the source — keys,
/// dedup, fan-out, iteration, teardown — is the production code under
/// test. Mirrors the production source's three obligations: no
/// credential in the URL, `authenticationFailed` mapped to
/// `authRejected` and nothing else, TEARDOWN via idempotent `stop`.
struct LocalPublisherSource: StreamSource {
    private let stored = SessionBox()

    func connect(base: String, streamId: String, username: String,
                 password: String) async throws {
        let session = RTSPClientSession(
            url: "rtsp://127.0.0.1:8554/\(streamId)",
            credentials: Credentials(username: username, password: password),
            transport: .tcp)
        stored.value = session
        do {
            let description = try await session.start()
            guard description.video != nil else {
                await session.stop()
                throw RTSPSlotError.unsupported("soak publisher \(streamId) carries no video")
            }
        } catch let error as RTSPError {
            await session.stop()
            if case .authenticationFailed = error {
                throw StreamError.authRejected(deviceId: streamId)
            }
            throw error
        }
    }

    func samples() -> ErasedSampleIterator {
        guard let session = stored.value else { return eraseSamples(NothingIterator()) }
        return eraseSamples(PublisherFrames(session.frames()))
    }

    func close() async {
        await stored.value?.stop()
    }
}

private final class SessionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var session: RTSPClientSession?

    var value: RTSPClientSession? {
        get { lock.lock(); defer { lock.unlock() }; return session }
        set { lock.lock(); session = newValue; lock.unlock() }
    }
}

private struct NothingIterator: AsyncIteratorProtocol {
    func next() async throws -> Sample? { nil }
}

/// IPCamKit frames → vigil `Sample`s, the production mapping's shape
/// without the production access: NAL units AVCC-delimited (4-byte
/// big-endian length each) — the 2.4-upstream `Sample.data` contract,
/// re-expressed here because `avccDelimit` is package-internal.
private struct PublisherFrames: AsyncIteratorProtocol {
    var base: AsyncThrowingStream<PublicCodecItem, Error>.Iterator

    init(_ stream: AsyncThrowingStream<PublicCodecItem, Error>) {
        base = stream.makeAsyncIterator()
    }

    mutating func next() async throws -> Sample? {
        while let item = try await base.next() {
            if case .video(let frame) = item {
                return Sample(codec: "soak", data: Self.delimit(frame.nalus),
                              timestamp: frame.timestamp, isKeyframe: frame.isKeyframe)
            }
        }
        return nil
    }

    static func delimit(_ nalus: [Data]) -> Data {
        var out = Data()
        for nalu in nalus {
            var length = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
            out.append(nalu)
        }
        return out
    }
}
