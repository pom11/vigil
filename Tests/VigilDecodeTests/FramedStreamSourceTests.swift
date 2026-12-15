import CoreMedia
import CoreVideo
import Foundation
import XCTest
@testable import VigilDecode
@testable import VigilStream

/// 2.4's acceptance seam, offline: a `VigilStream.StreamSource` whose
/// samples carry the framing the production adapter emits
/// (`avccDelimit` — the same function `IPCamKitStreamSource` routes every
/// frame through) feeds a real `VideoDecoder` and frames come out.
///
/// This is the one test that spans 2.1 → 2.2 on purpose: the hub's sample
/// contract and the decoder's input contract were written on separate
/// cards, and 2.4 is where a mismatch would have surfaced as a black tile.
final class FramedStreamSourceTests: XCTestCase {

    /// A `StreamSource` that replays a script — no socket, the same
    /// iterator erasure the hub drives.
    private struct Scripted: StreamSource {
        let script: [Sample]

        func connect(base: String, streamId: String, username: String,
                     password: String) async throws {}

        func samples() -> ErasedSampleIterator {
            eraseSamples(ScriptedIterator(script))
        }

        func close() async {}
    }

    private struct ScriptedIterator: AsyncIteratorProtocol {
        var remaining: [Sample]

        init(_ script: [Sample]) { remaining = script }

        mutating func next() async throws -> Sample? {
            remaining.isEmpty ? nil : remaining.removeFirst()
        }
    }

    /// The app-side map, spelled once here so the app's forwarder has a
    /// reference: hub `Sample` → `EncodedSample` is a byte copy.
    private func encode(_ sample: Sample) -> EncodedSample {
        EncodedSample(bytes: sample.data, framing: .avcc,
                      isKeyframe: sample.isKeyframe,
                      presentationTime: sample.timestamp)
    }

    func testFramedH264SamplesDecodeThroughAStreamSource() async throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 640, height: 360,
                                              frames: 12)
        // Raw NALs in, production delimiting out — exactly the path
        // IPCamKitStreamSource takes with a live frame.
        let script = try output.samples.enumerated().map { index, sample in
            Sample(codec: "h264",
                   data: avccDelimit(try NALUnits.split(sample.bytes, framing: .avcc)),
                   timestamp: Double(index),
                   isKeyframe: sample.isKeyframe)
        }
        let description = try SDPParameterSets.formatDescription(
            codec: .h264, parameterSets: output.parameterSets)
        let decoder = try VideoDecoder(codec: .h264, formatDescription: description)

        var iterator = Scripted(script: script).samples()
        var decoded = 0
        while let sample = try await iterator.next() {
            if let buffer = try decoder.decode(encode(sample)) {
                XCTAssertEqual(CVPixelBufferGetWidth(buffer), 640)
                XCTAssertEqual(CVPixelBufferGetHeight(buffer), 360)
                decoded += 1
            }
        }
        XCTAssertEqual(decoded, 12, "every framed sample of the GOP reaches a frame")
    }

    func testFramedH265SamplesUseTheThreeSetSpelling() async throws {
        // H.265 is the codec where the framing bug and the parameter-set
        // path would both bite: three sets in `[VPS, SPS, PPS]` order,
        // every NAL boundary recovered by length.
        let output = try EncodeHarness.encode(codec: .h265, width: 320, height: 180,
                                              frames: 6)
        let sets = StreamParameterSets(vps: output.parameterSets.first,
                                       sps: output.parameterSets[1],
                                       pps: output.parameterSets[2])
        XCTAssertEqual(sets.ordered, output.parameterSets,
                       "the ordered spelling is the encoder's own order")

        let description = try SDPParameterSets.formatDescription(
            codec: .h265, parameterSets: sets.ordered)
        let decoder = try VideoDecoder(codec: .h265, formatDescription: description)

        var decoded = 0
        for sample in output.samples {
            let nalus = try NALUnits.split(sample.bytes, framing: .avcc)
            let framed = Sample(codec: "h265", data: avccDelimit(nalus),
                                timestamp: sample.presentationTime,
                                isKeyframe: sample.isKeyframe)
            if try decoder.decode(encode(framed)) != nil { decoded += 1 }
        }
        XCTAssertEqual(decoded, 6)
    }
}
