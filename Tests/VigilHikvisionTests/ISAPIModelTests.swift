import Foundation
import XCTest

@testable import VigilHikvision

/// Exercises the ISAPI parse surface against the six synthetic fixtures in
/// `Tests/Fixtures/hikvision/`. Every fixture is asserted on specific values,
/// not just "it parsed".
final class ISAPIModelTests: XCTestCase {

    // MARK: - Fixture loading

    /// Read a fixture by walking up from this source file until the package
    /// root (the directory holding `Package.swift`) is found — no dependence
    /// on the checkout directory's name or where the test binary runs.
    private func fixture(_ name: String) throws -> Data {
        let fm = FileManager.default
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while url.pathComponents.count > 1 {
            if fm.fileExists(
                atPath: url.appendingPathComponent("Package.swift").path
            ) {
                break
            }
            url = url.deletingLastPathComponent()
        }
        let path = url
            .appendingPathComponent("Tests/Fixtures/hikvision")
            .appendingPathComponent(name)
            .path
        return try XCTUnwrap(
            fm.contents(atPath: path),
            "missing fixture \(name) at \(path)"
        )
    }

    // MARK: - deviceInfo

    func testDeviceInfoCamera() throws {
        let info = try ISAPIParse.deviceInfo(try fixture("deviceInfo.xml"))
        XCTAssertEqual(info.deviceName, "VIGIL-SYNTH-CAM")
        XCTAssertEqual(info.model, "DS-SYNTH0000-T")
        XCTAssertEqual(info.serialNumber, "SYNTHCAM00000A1B")
        XCTAssertEqual(info.firmwareVersion, "V9.5.99-synthetic-build00000000")
        XCTAssertEqual(info.deviceType, "networkCamera")
    }

    func testDeviceInfoNoXmlns() throws {
        let info = try ISAPIParse.deviceInfo(try fixture("deviceInfo_noxmlns.xml"))
        XCTAssertEqual(info.deviceName, "VIGIL-SYNTH-CAM")
        XCTAssertEqual(info.model, "DS-SYNTH0000-T")
        XCTAssertEqual(info.serialNumber, "SYNTHCAM00000A1B")
        XCTAssertEqual(info.firmwareVersion, "V9.5.99-synthetic-build00000000")
        XCTAssertEqual(info.deviceType, "networkCamera")
    }

    func testNamespaceVariantsEqual() throws {
        // The load-bearing case: the ONLY difference between the two fixtures
        // is the default-namespace declaration on the root element, so a
        // parser that hard-coded either shape would still pass the two tests
        // above. Equality of the full structs is the assertion — all five
        // fields are compared, none is skipped.
        let namespaced = try ISAPIParse.deviceInfo(try fixture("deviceInfo.xml"))
        let bare = try ISAPIParse.deviceInfo(try fixture("deviceInfo_noxmlns.xml"))
        XCTAssertEqual(namespaced, bare)
    }

    func testVersionAttributeDoesNotAffectParse() throws {
        // Review focus 4 also names version="1.0" vs "2.0": same bytes, only
        // the ROOT ELEMENT's attribute swapped. The XML declaration keeps its
        // own version="1.0" — a naive global replace rewrites that too, and
        // libxml2 then rejects the document (proven during this task).
        let v1 = try fixture("deviceInfo.xml")
        let text1 = try XCTUnwrap(String(data: v1, encoding: .utf8))
        let tagStart = try XCTUnwrap(text1.range(of: "<DeviceInfo ")).lowerBound
        let tagEnd = try XCTUnwrap(
            text1.range(of: ">", range: tagStart..<text1.endIndex)
        ).upperBound
        let openTag = tagStart..<tagEnd
        let openTagText = String(text1[openTag])
        XCTAssertTrue(openTagText.contains(#"version="1.0""#))
        let text2 = text1.replacingCharacters(
            in: openTag,
            with: openTagText.replacingOccurrences(of: #"version="1.0""#, with: #"version="2.0""#)
        )
        XCTAssertTrue(text2.hasPrefix(text1.prefix(while: { $0 != "<" }))) // declaration intact
        let fromV1 = try ISAPIParse.deviceInfo(v1)
        let fromV2 = try ISAPIParse.deviceInfo(Data(text2.utf8))
        XCTAssertEqual(fromV1, fromV2)
    }

    // MARK: - Streaming/channels

    func testStreamingChannelsCamera() throws {
        let channels = try ISAPIParse.streamingChannels(try fixture("streamingChannels_camera.xml"))
        XCTAssertEqual(channels.count, 3)

        let main = channels[0]
        XCTAssertEqual(main.id, 101)
        XCTAssertEqual(main.channelName, "SYNTH-FRONT")
        XCTAssertTrue(main.enabled)
        XCTAssertEqual(main.codec, "h264")
        XCTAssertEqual(main.width, 1920)
        XCTAssertEqual(main.height, 1080)

        let sub = channels[1]
        XCTAssertEqual(sub.id, 102)
        XCTAssertEqual(sub.width, 640)   // not the 1920 of the main stream
        XCTAssertEqual(sub.height, 480)

        let third = channels[2]
        XCTAssertEqual(third.id, 3)
        XCTAssertFalse(third.enabled)    // empty slot: no Video block
    }

    func testStreamingChannelsNVR() throws {
        let channels = try ISAPIParse.streamingChannels(try fixture("streamingChannels_nvr.xml"))
        XCTAssertEqual(channels.map(\.id), [101, 102, 201, 301])

        // The NVR fixture puts Audio BEFORE Video in channel 101. The
        // channel-level <enabled>true</enabled> must survive the nested
        // <Audio><enabled>false</enabled></Audio>; a parser that treated
        // "enabled" as one flat field would report the channel disabled.
        let gate = channels[0]
        XCTAssertEqual(gate.id, 101)
        XCTAssertTrue(gate.enabled)
        XCTAssertEqual(gate.channelName, "SYNTH-GATE")
        XCTAssertEqual(gate.codec, "h265")
        XCTAssertEqual(gate.width, 2560)
        XCTAssertEqual(gate.height, 1440)

        // An empty slot parses without inventing stream parameters.
        let empty = channels[3]
        XCTAssertEqual(empty.id, 301)
        XCTAssertEqual(empty.channelName, "SYNTH-EMPTY")
        XCTAssertFalse(empty.enabled)
        XCTAssertEqual(empty.width, 0)
        XCTAssertEqual(empty.height, 0)
        XCTAssertEqual(empty.codec, "")
        XCTAssertEqual(empty.maxFrameRate, 0)
    }

    func testFrameRateHundredths() throws {
        // ISAPI reports fps in hundredths: the raw fixture values are 2500,
        // 1250, 1500, 750 → 25, 12 (truncating), 15, 7.
        let camera = try ISAPIParse.streamingChannels(try fixture("streamingChannels_camera.xml"))
        XCTAssertEqual(camera[0].maxFrameRate, 25) // raw <maxFrameRate>2500</maxFrameRate>
        XCTAssertEqual(camera[1].maxFrameRate, 12) // raw 1250 → 12, truncated

        let nvr = try ISAPIParse.streamingChannels(try fixture("streamingChannels_nvr.xml"))
        XCTAssertEqual(nvr[0].maxFrameRate, 15)    // raw 1500
        XCTAssertEqual(nvr[1].maxFrameRate, 7)     // raw 750
        XCTAssertEqual(nvr[2].maxFrameRate, 25)    // raw 2500
    }

    // MARK: - ContentInput

    func testInputProxyChannels() throws {
        // Channels only, no status document: every channel is reported
        // offline rather than guessed online.
        let channels = try ISAPIParse.inputChannels(
            try fixture("inputProxyChannels.xml"), status: nil
        )
        XCTAssertEqual(channels.count, 4)
        XCTAssertEqual(channels.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(channels.map(\.name), ["SYNTH-GATE", "SYNTH-YARD", "SYNTH-STORE", "SYNTH-EMPTY"])
        XCTAssertEqual(channels.map(\.online), [false, false, false, false])
    }

    func testInputProxyChannelsStatus() throws {
        // The join rule under test: one <status> per record, position-aligned
        // with the channel list.
        let channels = try ISAPIParse.inputChannels(
            try fixture("inputProxyChannels.xml"),
            status: try fixture("inputProxyChannelsStatus.xml")
        )
        XCTAssertEqual(channels.map(\.online), [true, false, true, false])
        XCTAssertEqual(channels[2].name, "SYNTH-STORE")
    }

    func testOfflineChannelFlagged() throws {
        let channels = try ISAPIParse.inputChannels(
            try fixture("inputProxyChannels.xml"),
            status: try fixture("inputProxyChannelsStatus.xml")
        )
        let yard = try XCTUnwrap(channels.first { $0.id == 2 })
        XCTAssertFalse(yard.online)   // <status>offline</status>
        let gate = try XCTUnwrap(channels.first { $0.id == 1 })
        XCTAssertTrue(gate.online)    // <status>online</status>
    }

    // MARK: - Negative cases

    func testMalformedXMLThrows() throws {
        // deviceInfo.xml with the </DeviceInfo> end tag stripped: an
        // unterminated document must surface as an error — never a
        // partly-filled HikDeviceInfo.
        var text = try XCTUnwrap(String(data: try fixture("deviceInfo.xml"), encoding: .utf8))
        XCTAssertTrue(text.contains("</DeviceInfo>"))
        text = text.replacingOccurrences(of: "</DeviceInfo>", with: "")
        XCTAssertThrowsError(try ISAPIParse.deviceInfo(Data(text.utf8))) { error in
            guard case ISAPIParseError.malformedXML = error else {
                return XCTFail("expected .malformedXML, got \(error)")
            }
        }
    }

    func testMissingRequiredFieldThrows() throws {
        // deviceInfo.xml with <serialNumber> stripped: a field the model must
        // carry is missing, so the parse throws instead of returning "".
        var text = try XCTUnwrap(String(data: try fixture("deviceInfo.xml"), encoding: .utf8))
        XCTAssertTrue(text.contains("<serialNumber>"))
        text = text
            .replacingOccurrences(of: "<serialNumber>SYNTHCAM00000A1B</serialNumber>", with: "")
        XCTAssertThrowsError(try ISAPIParse.deviceInfo(Data(text.utf8))) { error in
            XCTAssertEqual(
                error as? ISAPIParseError,
                .missingElement("serialNumber"),
                "expected .missingElement(\"serialNumber\"), got \(error)"
            )
        }
    }

    func testInputProxyStatusCountMismatchThrows() throws {
        // The two documents must cover the same channels; a status document
        // listing three for four channels is an error, not a silent padding.
        let statusText = try XCTUnwrap(
            String(data: try fixture("inputProxyChannelsStatus.xml"), encoding: .utf8)
        )
        // Cut the last <InputProxyChannelStatus> record: from its opening
        // tag up to the list's closing tag.
        let head = try XCTUnwrap(
            statusText.range(of: "<InputProxyChannelStatus>\n<id>4</id>")
        ).lowerBound
        let tail = try XCTUnwrap(
            statusText.range(of: "</InputProxyChannelStatusList>")
        ).lowerBound
        let threeRecords = statusText[..<head] + statusText[tail...]
        XCTAssertThrowsError(
            try ISAPIParse.inputChannels(
                try fixture("inputProxyChannels.xml"), status: Data(threeRecords.utf8)
            )
        ) { error in
            XCTAssertEqual(
                error as? ISAPIParseError,
                .countMismatch(expected: 4, actual: 3),
                "expected .countMismatch(4, 3), got \(error)"
            )
        }
    }
}
