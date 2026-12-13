import Foundation
import XCTest
@testable import VigilStream
import VigilCore
import VigilTestKit

/// The three cases the plan names, run against the real local RTSP source.
///
/// These are the only cases in the suite that talk to a server that is not
/// this process, so they run only with the test source up AND
/// `VIGIL_STREAM_SMOKE=1` set — the same switch `scripts/check.sh` uses for its
/// smoke step. CI never sets it: hosted CI cannot start a container, so the
/// evidence for these three cases is a local run, and the PR body says so
/// rather than implying coverage that does not exist.
///
///   scripts/teststream.sh start && scripts/teststream.sh check
///   VIGIL_STREAM_SMOKE=1 swift test --filter VigilStreamTests
///   scripts/teststream.sh stop
final class RTSPProbeLiveTests: XCTestCase {
    /// The source's Hikvision-named paths: 101/102 (channel 1) and 301/302
    /// (channel 3), with 201/202 served by nothing. Channel 2 is the gap.
    private func liveDevice(maxChannels: Int = 3) -> DeviceConfig {
        DeviceConfig(id: "nvr-live", vendor: .hikvision, host: "127.0.0.1",
                     rtspPort: 8554, username: "vigil", maxChannels: maxChannels)
    }

    private func liveSecrets() throws -> any SecretStore {
        let store = MemorySecretStore()
        try store.setPassword("streamtest", for: "nvr-live")
        return store
    }

    private func requireStream() throws -> Bool {
        guard ProcessInfo.processInfo.environment["VIGIL_STREAM_SMOKE"] == "1" else {
            throw XCTSkip("local RTSP test source not selected "
                          + "(set VIGIL_STREAM_SMOKE=1 with scripts/teststream.sh up)")
        }
        // Liveness is the script's verdict, not this test's guess: a run
        // without the source fails loudly rather than reporting 32 empty slots.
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

    /// The plan's case: channel 1 answers, channel 2 is a gap, channel 3
    /// answers — and the gap is an empty slot, not an error.
    func testGapsAreEmptyNotErrors() async throws {
        guard try requireStream() else { return }
        let probe = RTSPProbe()
        let guardFile = LockoutGuard.scratch()

        let channels = try await probe.probeChannels(device: liveDevice(),
                                                    secrets: try liveSecrets(),
                                                    guard: guardFile)
        print("EVIDENCE live channels=\(channels.map { $0.number }) "
              + "main=\(channels.map { $0.main?.id ?? "-" }) "
              + "sub=\(channels.map { $0.sub?.id ?? "-" })")

        XCTAssertEqual(channels.map(\.number), [1, 3],
                       "channel 2 answers nothing at either slot")
        XCTAssertEqual(channels[0].main?.id, "101")
        XCTAssertEqual(channels[0].sub?.id, "102")
        XCTAssertEqual(channels[1].main?.id, "301")
        XCTAssertEqual(channels[1].sub?.id, "302")
        XCTAssertFalse(channels.contains(where: \.empty),
                       "a gap is absent from the list, never a row that reads as broken")
        let rejected = await guardFile.isRejected("nvr-live")
        XCTAssertFalse(rejected, "the gaps are not rejections")
    }

    /// The plan's case: codec and resolution, read out of IPCamKit's own
    /// description of the device's SDP.
    ///
    /// The two values are asserted per SLOT, not per channel, because the
    /// source serves a different codec on each: 101/301 are the H.264 1080p
    /// stream, 102/302 the H.265 640x360 one.
    func testCodecAndResolution() async throws {
        guard try requireStream() else { return }
        let probe = RTSPProbe()
        let guardFile = LockoutGuard.scratch()

        let channels = try await probe.probeChannels(device: liveDevice(maxChannels: 1),
                                                    secrets: try liveSecrets(),
                                                    guard: guardFile)
        let main = try XCTUnwrap(channels.first?.main)
        let sub = try XCTUnwrap(channels.first?.sub)
        print("EVIDENCE main \(main.id)=\(main.codec) \(main.width)x\(main.height) fps=\(main.fps); "
              + "sub \(sub.id)=\(sub.codec) \(sub.width)x\(sub.height) fps=\(sub.fps)")

        XCTAssertEqual(main.id, "101")
        XCTAssertEqual(main.codec, "h264")
        XCTAssertEqual([main.width, main.height], [1920, 1080])
        XCTAssertEqual(sub.id, "102")
        XCTAssertEqual(sub.codec, "h265")
        XCTAssertEqual([sub.width, sub.height], [640, 360])
        // Never measured, never invented: a frame rate would mean counting
        // frames, and this sweep reads a description, not a stream.
        XCTAssertEqual(main.fps, 0)
        XCTAssertEqual(sub.fps, 0)
    }

    /// A device that never challenges has not refused anything.
    ///
    /// Named for what it proves rather than for the plan's case of the same
    /// intent: the test source runs mediamtx with its default open config, so
    /// it has no authentication to fail and cannot be the evidence for
    /// `testAuthRejectStopsProbe` — that one is `RTSPAuthRejectTests`, against
    /// a server that does refuse. What this case does prove is the mirror
    /// image, which is the failure mode a permissive server can hide: a probe
    /// that reads "no challenge" as "refused" would lock out a healthy device.
    func testServerThatNeverChallengesIsNotARejection() async throws {
        guard try requireStream() else { return }
        let probe = RTSPProbe()
        let guardFile = LockoutGuard.scratch()

        // Wrong password, and a server that never challenges: nothing here is
        // a rejection, so the sweep must complete normally rather than decide
        // that a device which never asks is refusing it.
        let channels = try await probe.probeChannels(device: liveDevice(maxChannels: 1),
                                                    secrets: try wrongSecrets(),
                                                    guard: guardFile)
        XCTAssertEqual(channels.count, 1)
        let rejected = await guardFile.isRejected("nvr-live")
        XCTAssertFalse(rejected,
                       "a server that never challenged cannot have refused anything")
    }

    private func wrongSecrets() throws -> any SecretStore {
        let store = MemorySecretStore()
        try store.setPassword("not-the-stream-password", for: "nvr-live")
        return store
    }
}
