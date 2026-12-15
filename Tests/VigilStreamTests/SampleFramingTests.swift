import Foundation
import XCTest
@testable import VigilStream

/// `Sample.data` is a DELIMITED access unit — 4-byte big-endian length per
/// NAL, the AVCC spelling 2.2's `EncodedSample` takes as `.avcc`. The
/// production adapter (`IPCamKitStreamSource`) frames every frame through
/// `avccDelimit`, so pinning this function pins the emitted bytes.
///
/// These are boundary tests, not layout taste: bare concatenation (what
/// this replaced) leaves NAL boundaries unrecoverable, and every failure
/// mode of that bug shows up as a split that cannot find a NAL it should.
final class SampleFramingTests: XCTestCase {

    func testOneNALIsLengthThenBytes() {
        let framed = avccDelimit([Data([0x65, 0xAA, 0xBB])])
        XCTAssertEqual(framed, Data([0x00, 0x00, 0x00, 0x03, 0x65, 0xAA, 0xBB]))
    }

    func testBoundariesSurviveBetweenNALs() {
        // The regression's exact shape: NAL 1's tail bytes are NAL 2's head
        // bytes' lookalikes. Concatenation would make the split point gone;
        // lengths keep it a fact, not a parse.
        let framed = avccDelimit([Data([0x67, 0x00, 0x00]), Data([0x01, 0x68, 0x00])])
        XCTAssertEqual(framed, Data([
            0x00, 0x00, 0x00, 0x03, 0x67, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x03, 0x01, 0x68, 0x00,
        ]))
    }

    func testLengthIsBigEndianAcrossWidths() {
        // 0x1234 bytes: the two mid-length bytes of the prefix must carry
        // the value, high byte first — a swapped pair decodes as 0x3412.
        let payload = Data(count: 0x1234)
        let framed = avccDelimit([payload])
        XCTAssertEqual(framed.count, 4 + 0x1234)
        XCTAssertEqual(framed.prefix(4), Data([0x00, 0x00, 0x12, 0x34]))
    }

    func testWideLengthSpansAllFourBytes() {
        // 65536 bytes needs the third length byte — the frame a 1080p
        // keyframe actually sits in. Three-byte truncation would zero it.
        let payload = Data(count: 65_536)
        let framed = avccDelimit([payload])
        XCTAssertEqual(framed.count, 4 + 65_536)
        XCTAssertEqual(framed.prefix(4), Data([0x00, 0x01, 0x00, 0x00]))
    }

    func testEmptyFrameIsEmptyBytes() {
        XCTAssertEqual(avccDelimit([]), Data())
    }
}
