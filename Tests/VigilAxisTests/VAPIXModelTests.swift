import Foundation
import XCTest
@testable import VigilAxis

final class VAPIXModelTests: XCTestCase {
    // Fixtures are plain files read by path (not Bundle resources): swift
    // test runs from a build directory, so anchor to this file's location.
    private var fixtureURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/VigilAxisTests
            .deletingLastPathComponent()   // Tests
            .appendingPathComponent("Fixtures/axis")
    }

    private func fixtureData(_ name: String) throws -> Data {
        try Data(contentsOf: fixtureURL.appendingPathComponent(name))
    }

    private func fixtureText(_ name: String) throws -> String {
        try String(contentsOf: fixtureURL.appendingPathComponent(name), encoding: .utf8)
    }

    // MARK: basicdeviceinfo.json

    func testBasicDeviceInfoFixture() throws {
        let info = try VAPIXParse.basicDeviceInfo(fixtureData("basicdeviceinfo.json"))
        XCTAssertEqual(info.prodShortName, "Vigil TestCam T200")
        XCTAssertEqual(info.prodNbr, "0000-001T")
        XCTAssertEqual(info.serialNumber, "TESTAXIS000001")
        XCTAssertEqual(info.version, "1.20.0")
    }

    func testBasicDeviceInfoMissingSerialThrows() {
        // No partly-filled AxisDeviceInfo may escape: SerialNumber absent.
        let json = Data(
            """
            {"BasicDeviceInfo": {"ProdShortName": "Vigil TestCam T200", \
            "ProdNbr": "0000-001T", "Version": "1.20.0"}}
            """.utf8
        )
        XCTAssertThrowsError(try VAPIXParse.basicDeviceInfo(json)) { error in
            XCTAssertEqual(
                error as? VAPIXError,
                .missingField(name: "SerialNumber")
            )
        }
    }

    // MARK: apidiscovery.json

    func testApiDiscoveryFixture() throws {
        let names = try VAPIXParse.apiDiscovery(fixtureData("apidiscovery.json"))
        XCTAssertEqual(
            names,
            ["basic_device_info", "media_control_2", "param_control", "stream_profile"]
        )
    }

    // MARK: streamprofile_list.json

    func testStreamProfilesFixture() throws {
        let profiles = try VAPIXParse.streamProfiles(fixtureData("streamprofile_list.json"))
        XCTAssertEqual(profiles.count, 3)
        XCTAssertEqual(profiles.map(\.name), ["profile_1", "profile_2", "profile_3"])
        let p2 = profiles[1]
        XCTAssertEqual(p2.parameters, "videocodec=h264&resolution=640x360&fps=10&rotation=00")
        XCTAssertEqual(p2.params["videocodec"], "h264")
        XCTAssertEqual(p2.params["fps"], "10")
    }

    // MARK: stream-profile parameter parsing

    func testStreamProfileParamsParsed() throws {
        // The plan's example: three keys, these exact values.
        let params = try VAPIXParse.streamProfileParams(
            "videocodec=h265&resolution=640x360&fps=10"
        )
        XCTAssertEqual(params, [
            "videocodec": "h265",
            "resolution": "640x360",
            "fps": "10",
        ])
    }

    func testStreamProfileParamsEmptyValue() throws {
        // An empty value parses to "", not a throw and not a missing key.
        let params = try VAPIXParse.streamProfileParams("videocodec=h265&label=")
        XCTAssertEqual(params, ["videocodec": "h265", "label": ""])
    }

    func testStreamProfileParamsEscapedValuesDecoded() throws {
        // Decode decision: values are percent-decoded once, after the
        // split on '&'. So an encoded '&', '=' or literal '%' survives as
        // data. 1.8 builds the RTSP URL from `params` already decoded.
        let params = try VAPIXParse.streamProfileParams(
            "videocodec=h265&roi=a%3Db%26c&label=100%25"
        )
        XCTAssertEqual(params["videocodec"], "h265")
        XCTAssertEqual(params["roi"], "a=b&c")
        XCTAssertEqual(params["label"], "100%")
    }

    func testStreamProfileParamsInvalidEscapeThrows() {
        // A bare '%' that is not a valid escape is malformed, not passed
        // through: an unescaped '&' would silently split into two keys.
        XCTAssertThrowsError(
            try VAPIXParse.streamProfileParams("videocodec=h265&label=50%off")
        ) { error in
            guard case .malformedParameter? = error as? VAPIXError else {
                return XCTFail("expected malformedParameter, got \(error)")
            }
        }
    }

    func testStreamProfileParamsNoEqualsThrows() {
        XCTAssertThrowsError(try VAPIXParse.streamProfileParams("videocodec")) { error in
            guard case .malformedParameter? = error as? VAPIXError else {
                return XCTFail("expected malformedParameter, got \(error)")
            }
        }
    }

    // MARK: param.cgi ImageSource text

    func testImageSourcesParamTextFixture() throws {
        let n = try VAPIXParse.imageSources(fixtureText("param_imagesource.txt"))
        XCTAssertEqual(n, 2)
    }

    func testImageSourcesToleratesUnknownLines() throws {
        // Unknown keys, comments and [section] headers never abort the parse.
        let text = """
        [root.ImageSource]
        # comment
        root.ImageSource.1.WhateverKey=42
        a line with no equals sign at all
        root.ImageSource.NSources=4
        """
        XCTAssertEqual(try VAPIXParse.imageSources(text), 4)
    }

    func testImageSourcesNonIntegerThrows() {
        // Named malformed input for the param-text path: NSources present
        // but not an integer is an error, never a guessed default.
        XCTAssertThrowsError(
            try VAPIXParse.imageSources("root.ImageSource.NSources=two")
        ) { error in
            guard case .malformedParameter? = error as? VAPIXError else {
                return XCTFail("expected malformedParameter, got \(error)")
            }
        }
    }

    func testImageSourcesMissingNSourcesThrows() {
        XCTAssertThrowsError(
            try VAPIXParse.imageSources("root.ImageSource.1.Name=Vigil Test Cam A")
        ) { error in
            XCTAssertEqual(error as? VAPIXError, .missingField(name: "NSources"))
        }
    }
}
