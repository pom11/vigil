import CoreMedia
import CoreVideo
import Foundation
import XCTest
@testable import VigilDecode

/// The acceptance core, offline: a real encoder's H.264 and H.265 samples,
/// both framings, through a real `VTDecompressionSession` — frames out the
/// other side, at the encoder's dimensions.
///
/// The live local-source case is `LiveDecodeTests` (same file role
/// `RTSPProbeLiveTests` plays for `VigilStream`): these cases prove the
/// decode path on the machine, no server, no gate.
final class RoundTripTests: XCTestCase {

    private func decoder(for output: EncodeHarness.Output) throws -> VideoDecoder {
        let description = try SDPParameterSets.formatDescription(
            codec: output.codec, parameterSets: output.parameterSets)
        return try VideoDecoder(codec: output.codec, formatDescription: description)
    }

    func assertFrame(_ buffer: CVPixelBuffer, width: Int, height: Int,
                     context: String = "") {
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), width, "\(context) width")
        XCTAssertEqual(CVPixelBufferGetHeight(buffer), height, "\(context) height")
        XCTAssertGreaterThan(CVPixelBufferGetBytesPerRow(buffer), 0,
                             "\(context) bytesPerRow")
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer),
                       VideoDecoder.outputPixelFormat, "\(context) pixel format")
        // IOSurface-backed buffers report no base address until locked —
        // the lock-then-read is the honest check, not an assumption.
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        XCTAssertNotNil(CVPixelBufferGetBaseAddress(buffer), "\(context) base address")
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    }

    func testH264RealGOPDecodesEveryFrame() throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 640, height: 360,
                                              frames: 12)
        let decoder = try decoder(for: output)
        var decoded = 0
        for sample in output.samples {
            if try decoder.decode(sample) != nil { decoded += 1 }
        }
        XCTAssertEqual(decoded, 12, "keyframe plus eleven P frames, every one a frame")
    }

    func testH264AnnexBAcceptedSameAsAVCC() throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 320, height: 180,
                                              frames: 4)
        let decoder = try decoder(for: output)
        for (index, sample) in output.samples.enumerated() {
            let annexB = try sample.reframed(to: .annexB)
            let buffer = try XCTUnwrap(try decoder.decode(annexB), "frame \(index)")
            assertFrame(buffer, width: 320, height: 180, context: "annexB \(index)")
        }
    }

    func testH265RealGOPDecodes() throws {
        let output = try EncodeHarness.encode(codec: .h265, width: 320, height: 180,
                                              frames: 6)
        let decoder = try decoder(for: output)
        var decoded = 0
        for sample in output.samples {
            if try decoder.decode(sample) != nil { decoded += 1 }
        }
        XCTAssertEqual(decoded, 6)
    }

    /// The full 2.2 chain, offline: encoder parameter sets base64'd the way
    /// an SDP sprops them, parsed back, made a format description, decoded.
    /// The live test drives this same chain with a server's sprops.
    func testSpropStringToPixelBufferChain() throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 320, height: 180,
                                              frames: 2)
        let sprop = output.parameterSets.map { $0.base64EncodedString() }
            .joined(separator: ",")
        let parsed = try SDPParameterSets.parse(sprop)
        XCTAssertEqual(parsed, output.parameterSets)
        let description = try SDPParameterSets.formatDescription(codec: .h264,
                                                                 parameterSets: parsed)
        let decoder = try VideoDecoder(codec: .h264, formatDescription: description)
        let buffer = try XCTUnwrap(try decoder.decode(output.samples[0]))
        assertFrame(buffer, width: 320, height: 180, context: "sprop chain")
    }

    /// Frames before the first keyframe are refused as a consumer error,
    /// not attempted as a decode error — mid-GOP starts are the one
    /// mistake a live consumer will actually make, 2.1 included.
    func testFirstSampleMustBeKeyframe() throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 128, height: 96,
                                              frames: 1)
        let decoder = try decoder(for: output)
        var late = output.samples[0]
        late.isKeyframe = false
        XCTAssertThrowsError(try decoder.decode(late)) { error in
            XCTAssertEqual(error as? DecodeError, .awaitingKeyframe)
        }
        // Refusing did not poison the session: the same sample, honestly
        // flagged, decodes.
        let buffer = try XCTUnwrap(try decoder.decode(output.samples[0]))
        assertFrame(buffer, width: 128, height: 96, context: "after refusal")
    }

    /// A parameter-set-only access unit — in-band SPS/PPS with no picture
    /// — is nothing to decode, and `nil` says that; it is not a frame and
    /// it is not a failure.
    func testParameterOnlySampleIsNilNotError() throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 128, height: 96,
                                              frames: 1)
        let parameterOnly = EncodedSample.joiningAVCC(nalus: output.parameterSets,
                                                      isKeyframe: true,
                                                      presentationTime: 0)
        let decoder = try decoder(for: output)
        XCTAssertNil(try decoder.decode(parameterOnly))
    }

    func testReframingRoundTrips() throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 128, height: 96,
                                              frames: 3)
        for (index, sample) in output.samples.enumerated() {
            let annexB = try sample.reframed(to: .annexB)
            let back = try annexB.reframed(to: .avcc)
            XCTAssertEqual(try NALUnits.split(back.bytes, framing: .avcc),
                           try NALUnits.split(sample.bytes, framing: .avcc),
                           "frame \(index) survives both re-framings byte for byte")
        }
    }

    func testSplitRefusesTruncatedAVCC() throws {
        var truncated = Data()
        truncated.appendAVCCLength(10)
        truncated.append(contentsOf: [0x65, 0x01])
        XCTAssertThrowsError(try NALUnits.split(truncated, framing: .avcc)) { error in
            XCTAssertEqual(error as? DecodeError, .malformedAVCC)
        }
    }

    func testSplitParsesAnnexBStartCodeForms() throws {
        var bytes = Data()
        bytes.append(contentsOf: [0x00, 0x00, 0x01])
        bytes.append(contentsOf: [0x67, 0x0A, 0x0B])
        bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
        bytes.append(contentsOf: [0x68, 0x0C])
        bytes.append(contentsOf: [0x00, 0x00, 0x01])
        bytes.append(contentsOf: [0x65, 0x0D, 0x0E, 0x00]) // trailing zero: padding, trimmed
        let nalus = try NALUnits.split(bytes, framing: .annexB)
        XCTAssertEqual(nalus, [
            Data([0x67, 0x0A, 0x0B]),
            Data([0x68, 0x0C]),
            Data([0x65, 0x0D, 0x0E]),
        ])
    }

    func testCloseRefusesFurtherDecoding() throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 128, height: 96,
                                              frames: 1)
        let decoder = try decoder(for: output)
        decoder.close()
        XCTAssertThrowsError(try decoder.decode(output.samples[0])) { error in
            XCTAssertEqual(error as? DecodeError, .closed)
        }
    }
}
