import CoreVideo
import Foundation
import XCTest
@testable import VigilDecode

/// The tile-sizing helper: a decoded-shaped buffer in, a smaller
/// decoded-shaped buffer out, plus the refusals that keep a zero-size tile
/// or a YUV source from becoming a crash inside vImage.
final class ScalerTests: XCTestCase {

    func testScaleReturnsResizedBuffer() throws {
        let source = try EncodeHarness.patternFrame(width: 640, height: 360, seed: 3)
        let tile = try TileScaler.scale(source, width: 320, height: 180)
        XCTAssertEqual(CVPixelBufferGetWidth(tile), 320)
        XCTAssertEqual(CVPixelBufferGetHeight(tile), 180)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(tile),
                       VideoDecoder.outputPixelFormat)
        CVPixelBufferLockBaseAddress(tile, .readOnly)
        XCTAssertNotNil(CVPixelBufferGetBaseAddress(tile))
        CVPixelBufferUnlockBaseAddress(tile, .readOnly)
        XCTAssertGreaterThan(CVPixelBufferGetBytesPerRow(tile), 0)
    }

    /// One decoded 1080p frame to a small tile is the real call pattern:
    /// 1920x1080 to 240x135 is not an integer ratio, and an upscale
    /// helper that only survived tidy halves would fail on the first
    /// wall the operator builds.
    func testScaleFromDecodedFrame() throws {
        let output = try EncodeHarness.encode(codec: .h264, width: 1920, height: 1080,
                                              frames: 1)
        let description = try SDPParameterSets.formatDescription(
            codec: .h264, parameterSets: output.parameterSets)
        let decoder = try VideoDecoder(codec: .h264, formatDescription: description)
        let frame = try XCTUnwrap(try decoder.decode(output.samples[0]))
        let tile = try TileScaler.scale(frame, width: 240, height: 135)
        XCTAssertEqual([CVPixelBufferGetWidth(tile), CVPixelBufferGetHeight(tile)],
                       [240, 135])
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(tile),
                       VideoDecoder.outputPixelFormat)
    }

    func testScaleToIdenticalSizeSucceeds() throws {
        let source = try EncodeHarness.patternFrame(width: 96, height: 64, seed: 1)
        let same = try TileScaler.scale(source, width: 96, height: 64)
        XCTAssertEqual([CVPixelBufferGetWidth(same), CVPixelBufferGetHeight(same)],
                       [96, 64])
    }

    func testScaleRefusesZeroSizedTarget() throws {
        let source = try EncodeHarness.patternFrame(width: 64, height: 64, seed: 0)
        XCTAssertThrowsError(try TileScaler.scale(source, width: 0, height: 48)) { error in
            XCTAssertEqual(error as? DecodeError, .invalidScaleSize(width: 0, height: 48))
        }
    }

    func testScaleRefusesNonBGRASource() throws {
        var yuv: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 64, 64,
                                         kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                         nil, &yuv)
        XCTAssertEqual(status, kCVReturnSuccess)
        let pixel = try XCTUnwrap(yuv)
        XCTAssertThrowsError(try TileScaler.scale(pixel, width: 32, height: 32)) { error in
            XCTAssertEqual(error as? DecodeError,
                           .unsupportedSourceFormat(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        }
    }
}
