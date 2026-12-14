import CoreMedia
import Foundation
import XCTest
@testable import VigilDecode

/// The sprop surface: parse rules, ordering rules, and a format
/// description that actually carries the encoder's dimensions.
final class SpropTests: XCTestCase {

    /// Two bare NALs, comma-joined and base64'd — the exact spelling an
    /// SDP's `sprop-parameter-sets` uses.
    private func spropString(_ sets: [Data]) -> String {
        sets.map { $0.base64EncodedString() }.joined(separator: ",")
    }

    private func harnessedSets(codec: VigilCodec = .h264) throws -> [Data] {
        try EncodeHarness.encode(codec: codec, width: 128, height: 96, frames: 1).parameterSets
    }

    func testParseAcceptsTheSDPSpelling() throws {
        let sets = try harnessedSets()
        let parsed = try SDPParameterSets.parse(spropString(sets))
        XCTAssertEqual(parsed, sets, "parse is byte-exact — the NALs are what the SDP meant")
    }

    func testParseToleratesFieldWhitespace() throws {
        let sets = try harnessedSets()
        let spaced = spropString(sets).replacingOccurrences(of: ",", with: " , ")
        XCTAssertEqual(try SDPParameterSets.parse(spaced), sets)
    }

    func testParseRefusesAnEmptyField() throws {
        XCTAssertThrowsErrorSpecific(try SDPParameterSets.parse("AAAA,")) { error in
            XCTAssertEqual(error as? DecodeError, .spropEmptyParameterSet(field: 1))
        }
    }

    func testParseRefusesNonBase64() throws {
        XCTAssertThrowsError(try SDPParameterSets.parse("not!base64")) { error in
            XCTAssertEqual(error as? DecodeError, .spropNotBase64(field: 0))
        }
    }

    func testParseRefusesAStartCodedSequence() throws {
        let smuggling = Data([0x00, 0x00, 0x00, 0x01, 0x67, 0x01, 0x02])
            .base64EncodedString()
        XCTAssertThrowsError(try SDPParameterSets.parse(smuggling)) { error in
            XCTAssertEqual(error as? DecodeError, .spropCarriesStartCodes(field: 0))
        }
    }

    func testParseRefusesAnEmptyValue() throws {
        XCTAssertThrowsError(try SDPParameterSets.parse("   ")) { error in
            XCTAssertEqual(error as? DecodeError, .spropEmpty)
        }
    }

    func testH265AssemblyOrdersVPSFirst() throws {
        let vps = Data([0x40, 0x01, 0x01])
        let sps = Data([0x42, 0x01, 0x01])
        let pps = Data([0x44, 0x01, 0x01])
        let sets = try SDPParameterSets.h265ParameterSets(
            vps: vps.base64EncodedString(),
            sps: sps.base64EncodedString(),
            pps: pps.base64EncodedString())
        XCTAssertEqual(sets, [vps, sps, pps])
    }

    func testH265AssemblyDropsAnAbsentVPS() throws {
        let sps = Data([0x42, 0x01, 0x01])
        let pps = Data([0x44, 0x01, 0x01])
        let sets = try SDPParameterSets.h265ParameterSets(
            vps: nil,
            sps: sps.base64EncodedString(),
            pps: pps.base64EncodedString())
        XCTAssertEqual(sets, [sps, pps])
    }

    func testFormatDescriptionCarriesTheEncodersDimensions() throws {
        let sets = try harnessedSets()
        let description = try SDPParameterSets.formatDescription(codec: .h264,
                                                                 parameterSets: sets)
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        XCTAssertEqual([dimensions.width, dimensions.height], [128, 96],
                       "the SPS says 128x96 and the description agrees")
    }

    func testFormatDescriptionRefusesAPPSLeadingH264() throws {
        let sets = try harnessedSets()
        XCTAssertThrowsError(try SDPParameterSets.formatDescription(
            codec: .h264, parameterSets: [sets[1], sets[0]])) { error in
            guard case .unexpectedParameterSetNAL(field: 0, let header)? =
                error as? DecodeError else {
                return XCTFail("expected unexpectedParameterSetNAL, got \(error)")
            }
            XCTAssertEqual(Int(header & 0x1F), 8, "named the PPS it refused")
        }
    }

    func testFormatDescriptionRefusesAnEmptyList() throws {
        XCTAssertThrowsError(try SDPParameterSets.formatDescription(codec: .h264,
                                                                    parameterSets: [])) { error in
            XCTAssertEqual(error as? DecodeError, .noParameterSets)
        }
    }
}

/// `XCTAssertThrowsError` + a typed inspection, without the nested-closure
/// noise at every callsite. A throwing inspection that itself throws is
/// reported as an inspection failure, never swallowed.
func XCTAssertThrowsErrorSpecific<T>(_ expression: @autoclosure () throws -> T,
                                     _ inspect: (any Error) throws -> Void) {
    XCTAssertThrowsError(try expression()) { error in
        do {
            try inspect(error)
        } catch {
            XCTFail("inspection failed: \(error)")
        }
    }
}
