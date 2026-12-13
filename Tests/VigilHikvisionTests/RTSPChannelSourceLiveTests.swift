// The RTSP-only branch, end to end, against a server that answers.
//
// 1.6c's ten cases drive this same path through the injectable
// `RTSPSlotProbing` seam — an answer sheet, not a socket. This is the one
// case where nothing is injected: `makeHikvisionDriver` with its default
// `rtsp:` argument installs the production `RTSPProbe()`, and the device is
// `scripts/teststream.sh` — mediamtx plus the ffmpeg relays that publish
// `/Streaming/Channels/101,102,301,302` and nothing at 201/202. So every
// assertion below is about what a driver built from a config actually
// returns for a server that really served those paths: the branch, the
// sweep, the gap, the ids.
//
// Runs only with the test source up AND `VIGIL_STREAM_SMOKE=1` set — the
// same switch 1.6b's live cases and `scripts/check.sh`'s smoke step use. CI
// never sets it (hosted CI cannot start a container), so the evidence for
// this case is a local run, quoted into the PR body rather than implied by
// a green check.
//
//   scripts/teststream.sh start && scripts/teststream.sh check
//   VIGIL_STREAM_SMOKE=1 swift test --filter VigilHikvisionTests
//   scripts/teststream.sh stop

import Foundation
import XCTest
@testable import VigilHikvision
import VigilCore
import VigilStream
import VigilTestKit

final class RTSPChannelSourceLiveTests: XCTestCase {
    /// The RTSP-only config: `httpPort` absent is the branch trigger —
    // `HikvisionDriver.isRTSPOnly` reads a nil exactly like a 0 — and
    // `maxChannels: 3` covers the source's deliberate gap at channel 2.
    ///
    /// 127.0.0.1 only, as every live case in this repo: the source is local
    /// and a public address has no business being dialled by a test.
    private func liveDevice() -> DeviceConfig {
        DeviceConfig(id: "nvr-live", vendor: .hikvision, host: "127.0.0.1",
                     rtspPort: 8554, username: "vigil", maxChannels: 3)
    }

    private func liveSecrets() throws -> any SecretStore {
        let store = MemorySecretStore()
        // The source never challenges (mediamtx, default open config), so the
        // value is read by nothing; a non-empty one is what the sweep demands
        // before it asks anything of any device.
        try store.setPassword("streamtest", for: "nvr-live")
        return store
    }

    /// Same contract 1.6b's live cases use: the env var selects the case,
    /// the script's rc decides liveness. A run without the source fails
    /// loudly rather than reporting three empty channels as a swept NVR.
    private func requireStream() throws -> Bool {
        guard ProcessInfo.processInfo.environment["VIGIL_STREAM_SMOKE"] == "1" else {
            throw XCTSkip("local RTSP test source not selected "
                          + "(set VIGIL_STREAM_SMOKE=1 with scripts/teststream.sh up)")
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = ["scripts/teststream.sh", "check"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            XCTFail("scripts/teststream.sh check failed — start it: scripts/teststream.sh start")
            return false
        }
        return true
    }

    /// The whole RTSP-only path, once: branch → one sweep → two channels
    /// with a gap between them, carrying the ids the server served.
    ///
    /// What is NOT re-proven here, because a count is the whole point of
    /// those and the production probe keeps no tally: the one-sweep
    /// memoization and the lockout rules are 1.6c's injected cases, where
    /// the slot counter can say "asked 6, and again asked 6". A live server
    /// cannot see the difference between one sweep and two, so this case
    /// asserts only what a live server makes authoritative: which channels,
    /// which ids, which shapes.
    func testBranchSweepsTheRealSourceIntoTwoChannelsAndAGap() async throws {
        guard try requireStream() else { return }
        let lockout = LockoutGuard.scratch()
        // No `rtsp:` argument, on purpose: the default is the production
        // RTSPProbe(), and this call is byte-for-byte what 1.9's command
        // will make. The injection seam stays 1.6c's territory.
        let driver = makeHikvisionDriver(liveDevice(), secrets: try liveSecrets(),
                                         guard: lockout)

        // The channel list: what a sweep can say about this source is
        // "1 and 3 answer". Channel 2 is absent, not offline — an RTSP-only
        // device cannot tell an empty NVR input from an input that does not
        // exist, and `RTSPChannelSource` ships the gap unreported rather
        // than as a row a wall grid would render as a broken camera. The
        // names are synthesized — the source has no name for anything, and
        // a server that answers 404s cannot be the evidence for a label.
        let channels = try await driver.channels()
        print("EVIDENCE live channels=\(channels.map(\.number)) "
              + "names=\(channels.map(\.name)) online=\(channels.map(\.online))")
        XCTAssertEqual(channels, [
            Channel(number: 1, name: "Channel 1", online: true),
            Channel(number: 3, name: "Channel 3", online: true),
        ])

        // The streams, per channel: ids the server actually served, main
        // before sub, and each slot's codec and size as ITS OWN SDP said —
        // 101/301 are the H.264 1080p relay, 102/302 the H.265 640x360 one.
        // A per-channel loop would hide a swap of the two.
        let ch1 = channels[0]
        let ch3 = channels[1]
        let s1 = try await driver.streams(for: ch1)
        let s3 = try await driver.streams(for: ch3)
        print("EVIDENCE live streams 1=\(s1.map { "\($0.id):\($0.codec) \($0.width)x\($0.height) fps\($0.fps)" }) "
              + "3=\(s3.map { "\($0.id):\($0.codec) \($0.width)x\($0.height) fps\($0.fps)" })")
        XCTAssertEqual(s1.map(\.id), ["101", "102"])
        XCTAssertEqual(s3.map(\.id), ["301", "302"])
        for (profiles, main, sub) in [(s1, ("h264", 1920, 1080), ("h265", 640, 360)),
                                      (s3, ("h264", 1920, 1080), ("h265", 640, 360))] {
            XCTAssertEqual(profiles.count, 2)
            XCTAssertEqual(profiles[0].codec, main.0)
            XCTAssertEqual([profiles[0].width, profiles[0].height], [main.1, main.2])
            XCTAssertEqual(profiles[1].codec, sub.0)
            XCTAssertEqual([profiles[1].width, profiles[1].height], [sub.1, sub.2])
            // fps is 0 on every probed profile, always: an SDP names no
            // frame rate this sweep reads, and measuring one would mean
            // counting frames, which a discovery pass refuses to do.
            XCTAssertEqual(profiles[0].fps, 0)
            XCTAssertEqual(profiles[1].fps, 0)
        }

        // The URL the operator would actually play, composed from
        // addressing plus the device-served id — the whole reason an id is
        // an address in this contract. No credentials in it, ever.
        let url = driver.rtspURL(for: s1[0])
        print("EVIDENCE live rtspURL=\(url.absoluteString)")
        XCTAssertEqual(url.absoluteString, "rtsp://127.0.0.1:8554/Streaming/Channels/101")
        XCTAssertNil(url.user)
        XCTAssertNil(url.password)

        // The branch's other half, live: the members that need the HTTP API
        // the config says does not exist refuse rather than half-answer.
        // The sweep answered everything above, so this `.unreachable` is
        // the branch refusing, not a device down.
        do {
            _ = try await driver.probe()
            XCTFail("an RTSP-only device has no deviceInfo document; the branch installs no HTTP client")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .unreachable)
        }

        // And nothing here was a rejection: a 404 on a gap is an answer,
        // and a server that never challenged refused nothing.
        let rejected = await lockout.isRejected("nvr-live")
        XCTAssertFalse(rejected, "the gaps answered; answering is not refusing")
    }
}
