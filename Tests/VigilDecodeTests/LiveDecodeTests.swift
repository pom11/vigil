import Foundation
import IPCamKit
import XCTest
@testable import VigilDecode

/// The 0.4-era local RTSP source, decoded: samples demuxed off the wire by
/// the same transport the probe uses, a format description built from the
/// source's own SDP sprop, and a real 1080p frame out of
/// `VTDecompressionSession`.
///
/// Gated exactly as `RTSPProbeLiveTests` is — these run only with the test
/// source up AND `VIGIL_STREAM_SMOKE=1`, the same switch
/// `scripts/check.sh` uses for its smoke step:
///
///   scripts/teststream.sh start && scripts/teststream.sh check
///   VIGIL_STREAM_SMOKE=1 swift test --filter VigilDecodeTests
///   scripts/teststream.sh stop
final class LiveDecodeTests: XCTestCase {

    private func requireStream() throws -> Bool {
        guard ProcessInfo.processInfo.environment["VIGIL_STREAM_SMOKE"] == "1" else {
            throw XCTSkip("local RTSP test source not selected "
                          + "(set VIGIL_STREAM_SMOKE=1 with scripts/teststream.sh up)")
        }
        // Liveness is the script's verdict, not this test's guess — a run
        // without the source fails loudly rather than reporting an empty
        // frame count.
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

    func testLocalSourceFramesDecodeAtTheirDescribedSize() async throws {
        guard try requireStream() else { return }
        let session = RTSPClientSession(
            url: "rtsp://127.0.0.1:8554/main",
            credentials: Credentials(username: "vigil", password: "streamtest"),
            transport: .tcp)
        let description = try await session.start()
        defer { Task { await session.stop() } }

        let video = try XCTUnwrap(description.video, "the source publishes video")
        switch video.codec {
        case .h264: break // /main is the H.264 publisher
        case .h265: XCTFail("/main is the H.264 publisher, not h265")
        @unknown default: XCTFail("unknown codec \(video.codec)")
        }
        let sps = try XCTUnwrap(video.sps, "/main's SDP carries an SPS")
        let pps = try XCTUnwrap(video.pps, "/main's SDP carries a PPS")
        let formatDescription = try SDPParameterSets.formatDescription(
            codec: .h264, parameterSets: [sps, pps])
        let decoder = try VideoDecoder(codec: .h264,
                                       formatDescription: formatDescription)

        // /main publishes at 30fps with a keyframe every second; the
        // deadline is generous, the assertion is the frame itself.
        let deadline = Date().addingTimeInterval(30)
        var frame: CVPixelBuffer?
        var consumed = 0
        for try await item in session.frames() {
            guard case .video(let sample) = item else { continue }
            consumed += 1
            let encoded = EncodedSample.joiningAVCC(nalus: sample.nalus,
                                                    isKeyframe: sample.isKeyframe,
                                                    presentationTime: sample.timestamp)
            do {
                if let decoded = try decoder.decode(encoded) {
                    frame = decoded
                    break
                }
            } catch DecodeError.awaitingKeyframe {
                continue // frames before the first IDR are skipped, not errors
            }
            if Date() > deadline { break }
        }

        let decoded = try XCTUnwrap(frame, "a frame out of the local source "
                                          + "(\(consumed) samples consumed)")
        let width = CVPixelBufferGetWidth(decoded)
        let height = CVPixelBufferGetHeight(decoded)
        print("EVIDENCE live decoded \(width)x\(height) after \(consumed) samples")
        XCTAssertEqual([width, height], [1920, 1080],
                       "the frame matches the frame the SDP describes")

        // And the tile helper, on the live frame: 2.4's wall scales real
        // frames, not harness ones.
        let tile = try TileScaler.scale(decoded, width: 480, height: 270)
        XCTAssertEqual([CVPixelBufferGetWidth(tile), CVPixelBufferGetHeight(tile)],
                       [480, 270])
    }
}
