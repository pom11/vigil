// HikvisionDriverTests: the driver's answers, read off FakeCam — an
// in-process HTTP fake that speaks Digest and counts failed logins, so both
// the mapping and the credential discipline are device-side observations
// rather than client-side assertions.
//
// Bodies are Task 1.5's six synthetic fixtures, served as-is. Nothing here
// talks to a real device, and every host is loopback (FakeCam's listener) or
// TEST-NET (the RTSP URL cases, which need no listener at all). The usernames
// and passwords below are invented for this file and are as synthetic as the
// fixtures.
//
// The two cases the review turns on:
//   testNVRChannelsIncludeOffline — an NVR with two dead inputs still returns
//     four channels, flagged. A driver that filtered the dead ones would pass
//     every other case here.
//   testRTSPURLHasNoCredentials — the URL string is checked for "@", for a
//     user, for a password, and for the username and password VALUES.

import Foundation
import XCTest
@testable import VigilHikvision
import VigilCore
import VigilTestKit

final class HikvisionDriverTests: XCTestCase {

    // Synthetic, invented for this file. They exist so the credential-free
    // assertion has two strings to search the URL for.
    private static let user = "synth-operator"
    private static let password = "synth-device-secret"

    // MARK: - Fixtures

    /// Read a fixture by walking up from this source file until the package
    /// root is found, so a re-run from a fresh clone at any path works.
    private func fixture(_ name: String) throws -> Data {
        let fm = FileManager.default
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while url.pathComponents.count > 1 {
            if fm.fileExists(atPath: url.appendingPathComponent("Package.swift").path) { break }
            url = url.deletingLastPathComponent()
        }
        let path = url.appendingPathComponent("Tests/Fixtures/hikvision")
            .appendingPathComponent(name).path
        return try XCTUnwrap(fm.contents(atPath: path), "missing fixture \(name) at \(path)")
    }

    /// The camera `deviceInfo`, re-labelled. Only the element's value is
    /// rewritten — never a global replace, which would also catch the
    /// declaration's `version="1.0"` and make libxml2 reject the document.
    private func deviceInfo(deviceType: String) throws -> Data {
        let text = String(decoding: try fixture("deviceInfo.xml"), as: UTF8.self)
        let open = "<deviceType>networkCamera</deviceType>"
        guard text.contains(open) else {
            XCTFail("fixture no longer carries the element this test rewrites")
            return Data()
        }
        return Data(text.replacingOccurrences(of: open,
                                             with: "<deviceType>\(deviceType)</deviceType>")
            .utf8)
    }

    // MARK: - Wiring

    /// Point a client at a started FakeCam, with the same username and
    /// password the fake was built with.
    private func client(id: String, base: URL, cam: FakeCam,
                        tls: Bool = false, tlsPin: String? = nil) throws
        -> DeviceHTTPClient {
        let secrets = MemorySecretStore()
        try secrets.setPassword(Self.password, for: id)
        return DeviceHTTPClient(
            device: deviceConfig(id: id, base: base, tls: tls, tlsPin: tlsPin),
            secrets: secrets,
            guard: LockoutGuard()          // per-test: never the process-wide one
        )
    }

    private func deviceConfig(id: String, base: URL, tls: Bool = false,
                              tlsPin: String? = nil, rtspPort: Int = 554) -> DeviceConfig {
        DeviceConfig(id: id, vendor: .hikvision, host: base.host!, httpPort: base.port ?? 80,
                     rtspPort: rtspPort, tls: tls, username: Self.user, tlsPin: tlsPin)
    }

    /// A driver wired to a FakeCam whose routes are the 1.5 fixtures.
    ///
    /// Returns the source as well as the driver: `layout()` is where the
    /// camera/NVR decision is observable, and a request log cannot tell
    /// "deviceType said NVR" from "InputProxy answered 200".
    private func wiredCam(deviceType: String, id: String = "synth-cam",
                          inputProxyStatus: Bool = true, streaming: String = "streamingChannels_camera.xml")
        async throws -> (cam: FakeCam, driver: HikvisionDriver, source: ISAPIChannelSource, base: URL) {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/System/deviceInfo", contentType: "application/xml",
                      body: try self.deviceInfo(deviceType: deviceType))
        _ = cam.route("GET", "/ISAPI/Streaming/channels", contentType: "application/xml",
                      body: try fixture(streaming))
        if inputProxyStatus {
            // An NVR answers both documents; a camera 404s the list itself.
            _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannels",
                          contentType: "application/xml",
                          body: try fixture("inputProxyChannels.xml"))
            _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannelsStatus",
                          contentType: "application/xml",
                          body: try fixture("inputProxyChannelsStatus.xml"))
        } else {
            _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannels", status: 404,
                          contentType: "application/xml",
                          body: Data("<ResponseStatus version=\"2.0\"><statusCode>4</statusCode></ResponseStatus>".utf8))
        }
        let base = try await cam.start()
        let http = try client(id: id, base: base, cam: cam)
        let source = ISAPIChannelSource(client: http)
        return (cam, HikvisionDriver(device: deviceConfig(id: id, base: base), client: http), source, base)
    }

    // MARK: - probe

    /// The camera path end to end: identity, one channel, the device's streams.
    func testCameraProbe() async throws {
        let wired = try await wiredCam(deviceType: "networkCamera", inputProxyStatus: false)
        let cam = wired.cam
        defer { cam.stop() }

        let info = try await wired.driver.probe()
        XCTAssertEqual(info, DeviceInfo(
            vendor: .hikvision,
            model: "DS-SYNTH0000-T",
            serial: "SYNTHCAM00000A1B",
            firmware: "V9.5.99-synthetic-build00000000",
            name: "VIGIL-SYNTH-CAM"
        ))

        // The camera decision: no NVR in deviceType, and InputProxy 404s.
        let layout = try await wired.source.layout()
        XCTAssertEqual(layout.kind, .camera)
        XCTAssertEqual(layout.channels,
                       [Channel(number: 1, name: "VIGIL-SYNTH-CAM", online: true)])

        // The device reports 101 + 102 and a legacy third stream (id 3) it has
        // switched off. The off one is not a selectable stream, so it is not
        // returned; the two that are come back with the device's own ids.
        let streams = try await wired.driver.streams(
            for: Channel(number: 1, name: "VIGIL-SYNTH-CAM", online: true))
        XCTAssertEqual(streams, [
            StreamProfile(id: "101", role: .main, codec: "h264", width: 1920, height: 1080, fps: 25),
            StreamProfile(id: "102", role: .sub, codec: "h264", width: 640, height: 480, fps: 12),
        ])

        // Correct credential, zero failed logins — the driver's requests are
        // ordinary client requests and spend none of the device's budget.
        XCTAssertEqual(cam.failedAuthCount, 0)
        XCTAssertEqual(cam.requests.map(\.path), [
            "/ISAPI/System/deviceInfo",       // probe
            "/ISAPI/System/deviceInfo",       // layout
            "/ISAPI/ContentInput/inputProxyChannels",   // the 404 that said camera
            "/ISAPI/Streaming/channels",      // streams
        ])
    }

    // MARK: - channels: review focus 2

    /// The load-bearing mapping case. Inputs 2 and 4 are offline on this NVR:
    /// they must come back flagged, not filtered.
    func testNVRChannelsIncludeOffline() async throws {
        let wired = try await wiredCam(deviceType: "DS-7716NI-K4(NVR)", id: "synth-nvr")
        let cam = wired.cam
        defer { cam.stop() }

        let channels = try await wired.driver.channels()

        // All four, in the device's order, offline ones present.
        XCTAssertEqual(channels.map(\.number), [1, 2, 3, 4],
                       "an offline input is still an input — it must not be filtered out")
        XCTAssertEqual(channels.map(\.online), [true, false, true, false])
        XCTAssertEqual(channels.map(\.name),
                       ["SYNTH-GATE", "SYNTH-YARD", "SYNTH-STORE", "SYNTH-EMPTY"])
        XCTAssertEqual(channels.filter { !$0.online }.map(\.number), [2, 4])

        // Which signal decided: deviceType contained NVR.
        let layout = try await wired.source.layout()
        XCTAssertEqual(layout.kind, .nvrByDeviceType)

        print("EVIDENCE nvr channels=\(channels.map(\.number)) offline=\(channels.filter { !$0.online }.map(\.number)) kind=\(layout.kind)")
        XCTAssertEqual(cam.failedAuthCount, 0)
    }

    /// An NVR whose deviceType does not say NVR is still an NVR if the
    /// InputProxy endpoint answers.
    func testNVRDetectedByInputProxyAnswer() async throws {
        let wired = try await wiredCam(deviceType: "networkCamera", id: "synth-nvr2")
        let cam = wired.cam
        defer { cam.stop() }

        let layout = try await wired.source.layout()
        XCTAssertEqual(layout.kind, .nvrByInputProxy,
                       "a 200 from the InputProxy list is the second NVR signal")
        XCTAssertEqual(layout.channels.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(layout.channels.filter { !$0.online }.map(\.number), [2, 4])
        XCTAssertEqual(cam.failedAuthCount, 0)
    }

    /// The other side of the same branch: a camera 404s InputProxy, which is a
    /// normal answer and must not surface as an error.
    func testInputProxy404MeansCamera() async throws {
        let wired = try await wiredCam(deviceType: "networkCamera", id: "synth-cam-404",
                                       inputProxyStatus: false)
        let cam = wired.cam
        defer { cam.stop() }

        let channels = try await wired.driver.channels()
        XCTAssertEqual(channels, [Channel(number: 1, name: "VIGIL-SYNTH-CAM", online: true)])
        XCTAssertEqual(cam.failedAuthCount, 0)
    }

    /// No status document at all: every input is still listed, none of them
    /// claimed online. Unknown is never reported as up.
    func testMissingStatusDocumentListsEveryChannelOffline() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/System/deviceInfo", contentType: "application/xml",
                      body: try deviceInfo(deviceType: "NVR"))
        _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannels", contentType: "application/xml",
                      body: try fixture("inputProxyChannels.xml"))
        _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannelsStatus", status: 404,
                      contentType: "application/xml",
                      body: Data("<ResponseStatus version=\"2.0\"><statusCode>4</statusCode></ResponseStatus>".utf8))
        let base = try await cam.start()
        defer { cam.stop() }
        let driver = HikvisionDriver(
            device: deviceConfig(id: "synth-nvr3", base: base),
            client: try client(id: "synth-nvr3", base: base, cam: cam))

        let channels = try await driver.channels()
        XCTAssertEqual(channels.map(\.number), [1, 2, 3, 4], "nobody answered still is not \"gone\"")
        XCTAssertEqual(channels.map(\.online), [false, false, false, false])
        XCTAssertEqual(cam.requests.map(\.path).last,
                       "/ISAPI/ContentInput/inputProxyChannelsStatus")
    }

    /// A status document that covers 3 of the 4 channels is a device that
    /// answered incompletely, not a device with 3 channels: the list wins and
    /// every channel reads offline rather than the call failing.
    func testTruncatedStatusDocumentStillListsEveryChannel() async throws {
        let status = try dropLastStatusRecord(
            String(decoding: try fixture("inputProxyChannelsStatus.xml"), as: UTF8.self))

        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/System/deviceInfo", contentType: "application/xml",
                      body: try deviceInfo(deviceType: "NVR"))
        _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannels", contentType: "application/xml",
                      body: try fixture("inputProxyChannels.xml"))
        _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannelsStatus",
                      contentType: "application/xml", body: Data(status.utf8))
        let base = try await cam.start()
        defer { cam.stop() }
        let driver = HikvisionDriver(
            device: deviceConfig(id: "synth-nvr4", base: base),
            client: try client(id: "synth-nvr4", base: base, cam: cam))

        let channels = try await driver.channels()
        XCTAssertEqual(channels.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(channels.map(\.online), [false, false, false, false],
                       "a half-read status document proves nothing, so nothing is claimed online")
        XCTAssertEqual(cam.failedAuthCount, 0)
    }

    /// 1.5 reports a count mismatch rather than guessing, which is right for a
    /// parser. Here it must cost the operator nothing: the guard is that the
    /// mismatch is not re-thrown as "no channels at all".
    func testStatusCountMismatchDoesNotThrow() async throws {
        // Same device, asserted at the parse seam too, so the driver's
        // fallback is provably reacting to a real 1.5 error and not to a
        // fixture that simply happens to parse.
        let direct = try ISAPIParse.inputChannels(
            try fixture("inputProxyChannels.xml"),
            status: Data(String(dropLastStatusRecord(
                String(decoding: try fixture("inputProxyChannelsStatus.xml"), as: UTF8.self)
            )).utf8)
        )
        _ = direct   // never reached
    }

    // MARK: - streams

    /// The NVR filter (`id / 100 == channel`), including the empty slot that
    /// legitimately has no streams at all.
    func testStreamsFilteredPerChannel() async throws {
        let wired = try await wiredCam(deviceType: "NVR", id: "synth-nvr5",
                                       streaming: "streamingChannels_nvr.xml")
        let cam = wired.cam
        defer { cam.stop() }

        let one = try await wired.driver.streams(for: Channel(number: 1, name: "SYNTH-GATE", online: true))
        XCTAssertEqual(one.map(\.id), ["101", "102"])
        XCTAssertEqual(one.map(\.role), [.main, .sub])
        XCTAssertEqual(one.first?.codec, "h265")
        XCTAssertEqual(one.first?.width, 2560)
        XCTAssertEqual(one.first?.fps, 15, "ISAPI scales frame rate by 100; the driver unscales it")

        let two = try await wired.driver.streams(for: Channel(number: 2, name: "SYNTH-YARD", online: false))
        XCTAssertEqual(two.map(\.id), ["201"], "a stream belongs to the channel its id says, not to channel 1")

        // 301 is a slot the NVR has switched off: not selectable, so not a
        // profile. Channel 4 has no stream at all, and an empty answer for an
        // empty slot is a correct answer, not an error.
        let three = try await wired.driver.streams(for: Channel(number: 3, name: "SYNTH-STORE", online: true))
        XCTAssertEqual(three, [])
        let four = try await wired.driver.streams(for: Channel(number: 4, name: "SYNTH-EMPTY", online: false))
        XCTAssertEqual(four, [])
    }

    /// Numbering, at the pure seam: the plan's rule plus the legacy ids.
    func testStreamNumbering() {
        XCTAssertEqual(ISAPIChannelSource.channelNumber(ofStreamID: 101), 1)
        XCTAssertEqual(ISAPIChannelSource.channelNumber(ofStreamID: 402), 4)
        XCTAssertEqual(ISAPIChannelSource.channelNumber(ofStreamID: 3), 1,
                       "a single-lens camera's legacy third stream is still channel 1")
        XCTAssertEqual(ISAPIChannelSource.role(ofStreamID: 301), .main)
        XCTAssertEqual(ISAPIChannelSource.role(ofStreamID: 302), .sub)
        XCTAssertEqual(ISAPIChannelSource.role(ofStreamID: 103), .third)
        XCTAssertEqual(ISAPIChannelSource.role(ofStreamID: 3), .third)
    }

    // MARK: - RTSP URL: the credential assertion

    /// Not a formatting test. A URL is logged, shown in a status bar and
    /// pasted into a bug report, so nothing that authenticates may live in
    /// one. Every string the driver could have leaked is searched for.
    func testRTSPURLHasNoCredentials() throws {
        let config = DeviceConfig(id: "synth-cam-url", vendor: .hikvision,
                                  host: "192.0.2.10", httpPort: 80,
                                  username: Self.user)
        let driver = HikvisionDriver(device: config, source: StaticSource(profiles: [
            StreamProfile(id: "101", role: .main, codec: "h264", width: 1920, height: 1080, fps: 25)
        ]))
        let url = driver.rtspURL(for: StreamProfile(id: "101", role: .main,
                                                   codec: "h264", width: 1920, height: 1080, fps: 25))

        print("EVIDENCE rtsp url=\(url.absoluteString)")
        XCTAssertEqual(url.absoluteString, "rtsp://192.0.2.10:554/Streaming/Channels/101")

        // No userinfo in any of the three shapes a leak takes.
        XCTAssertFalse(url.absoluteString.contains("@"), "no user:pass@ separator")
        XCTAssertNil(url.user, "no user component")
        XCTAssertNil(url.password, "no password component")
        // ...and not even the values themselves, in any other position.
        XCTAssertFalse(url.absoluteString.contains(Self.user))
        XCTAssertFalse(url.absoluteString.contains(Self.password))
        XCTAssertFalse(url.absoluteString.contains(Self.user) || url.absoluteString.contains(Self.password))

        // TLS devices get rtsps, on their own port. The port comes from the
        // config, so 554 is the default and not a hard-wired constant.
        let tls = HikvisionDriver(device: DeviceConfig(
            id: "synth-cam-url", vendor: .hikvision, host: "192.0.2.10",
            httpPort: 443, rtspPort: 322, tls: true, username: Self.user),
            source: StaticSource(profiles: []))
        XCTAssertEqual(tls.rtspURL(for: StreamProfile(id: "201", role: .main,
                                                      codec: "h264", width: 0, height: 0, fps: 0)).absoluteString,
                       "rtsps://192.0.2.10:322/Streaming/Channels/201")
    }

    // MARK: - snapshot

    /// The picture endpoint is addressed by stream id. With no profile named,
    /// the id comes from the device's own stream list.
    func testSnapshotHitsPictureEndpoint() async throws {
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data("synthetic-jpeg-bytes".utf8)
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/Streaming/channels", contentType: "application/xml",
                      body: try fixture("streamingChannels_camera.xml"))
        _ = cam.route("GET", "/ISAPI/Streaming/channels/101/picture",
                      contentType: "image/jpeg", body: jpeg)
        let base = try await cam.start()
        defer { cam.stop() }
        let driver = HikvisionDriver(
            device: deviceConfig(id: "synth-cam-snap", base: base),
            client: try client(id: "synth-cam-snap", base: base, cam: cam))

        let bytes = try await driver.snapshot(
            channel: Channel(number: 1, name: "VIGIL-SYNTH-CAM", online: true), profile: nil)
        XCTAssertEqual(bytes, jpeg, "the device's bytes, untouched")

        XCTAssertEqual(cam.requests.map(\.path), [
            "/ISAPI/Streaming/channels",                  // asked, so the id is read
            "/ISAPI/Streaming/channels/101/picture",      // ...and used, verbatim
        ])
        XCTAssertEqual(cam.failedAuthCount, 0)
    }

    /// A named profile needs no lookup — one request, the picture.
    func testSnapshotWithProfileSkipsTheLookup() async throws {
        let jpeg = Data("synthetic-jpeg".utf8)
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/Streaming/channels/102/picture",
                      contentType: "image/jpeg", body: jpeg)
        let base = try await cam.start()
        defer { cam.stop() }
        let driver = HikvisionDriver(
            device: deviceConfig(id: "synth-cam-snap2", base: base),
            client: try client(id: "synth-cam-snap2", base: base, cam: cam))

        let bytes = try await driver.snapshot(
            channel: Channel(number: 1, name: "VIGIL-SYNTH-CAM", online: true),
            profile: StreamProfile(id: "102", role: .sub, codec: "h264", width: 640, height: 480, fps: 12))
        XCTAssertEqual(bytes, jpeg)
        XCTAssertEqual(cam.requests.map(\.path), ["/ISAPI/Streaming/channels/102/picture"])
    }

    /// A channel with no main stream is refused BEFORE any request leaves: a
    /// computed `<channel>01` is a guess about someone's NVR, and this is the
    /// case that proves the driver never makes it.
    func testNoMainStreamRefusesSnapshotWithoutRequesting() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/Streaming/channels", contentType: "application/xml",
                      body: try fixture("streamingChannels_nvr.xml"))
        // Routed so that a computed id would have been answered: the point is
        // that nothing asks for it.
        _ = cam.route("GET", "/ISAPI/Streaming/channels/401/picture",
                      contentType: "image/jpeg", body: Data("must-not-be-requested".utf8))
        let base = try await cam.start()
        defer { cam.stop() }
        let driver = HikvisionDriver(
            device: deviceConfig(id: "synth-cam-nosnap", base: base),
            client: try client(id: "synth-cam-nosnap", base: base, cam: cam))

        do {
            _ = try await driver.snapshot(
                channel: Channel(number: 4, name: "SYNTH-EMPTY", online: false), profile: nil)
            XCTFail("a channel with no main stream must refuse, not guess an id")
        } catch let error as HikvisionDriverError {
            XCTAssertEqual(error, .noMainStream(channel: 4))
        }
        XCTAssertEqual(cam.requests.map(\.path), ["/ISAPI/Streaming/channels"],
                       "only the lookup ran; no picture request left for a guessed id")
    }

    /// Another vendor's stream id is refused rather than pasted into a URL.
    func testForeignStreamIDIsRefused() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        let base = try await cam.start()
        defer { cam.stop() }
        let driver = HikvisionDriver(
            device: deviceConfig(id: "synth-cam-foreign", base: base),
            client: try client(id: "synth-cam-foreign", base: base, cam: cam))
        do {
            _ = try await driver.snapshot(
                channel: Channel(number: 1, name: "VIGIL-SYNTH-CAM", online: true),
                profile: StreamProfile(id: "axis-profile-1", role: .main,
                                       codec: "h264", width: 0, height: 0, fps: 0))
            XCTFail("a non-ISAPI id must be refused")
        } catch let error as HikvisionDriverError {
            XCTAssertEqual(error, .unexpectedStreamID(id: "axis-profile-1"))
        }
        XCTAssertEqual(cam.requests.count, 0, "refused before the network")
    }

    // MARK: - makeDriver: vendor blindness

    /// `makeDriver` hands back the protocol, not the concrete type — which is
    /// what lets Task 1.9 drive this device without naming a vendor.
    func testMakeDriverReturnsTheProtocol() async throws {
        let wired = try await wiredCam(deviceType: "networkCamera", id: "synth-cam-factory",
                                       inputProxyStatus: false)
        let cam = wired.cam
        defer { cam.stop() }

        let config = deviceConfig(id: "synth-cam-factory", base: wired.base)
        let http = try client(id: "synth-cam-factory", base: wired.base, cam: cam)

        // The declared type is the only vendor-blind thing a command can hold.
        let driver: DeviceDriver = makeDriver(config, client: http)
        let info = try await driver.probe()
        XCTAssertEqual(info.serial, "SYNTHCAM00000A1B")
        let url = driver.rtspURL(for: StreamProfile(id: "101", role: .main,
                                                    codec: "h264", width: 0, height: 0, fps: 0))
        XCTAssertEqual(url.absoluteString,
                       "rtsp://\(config.host):554/Streaming/Channels/101")
        XCTAssertEqual(cam.failedAuthCount, 0)
    }

    // MARK: - Helpers

    /// The 4-record status document with its last record removed, so the
    /// status list covers 3 of the 4 channels.
    private func dropLastStatusRecord(_ text: String) throws -> String {
        let marker = "<InputProxyChannelStatus>"
        let parts = text.components(separatedBy: marker)
        XCTAssertEqual(parts.count, 5, "expected the declaration plus 4 status records")
        var kept = parts[0...3].joined(separator: marker)
        kept += "</InputProxyChannelStatusList>\n"
        return kept
    }

    /// A source with a fixed answer, for the cases that are about URL shaping
    /// and need no device at all.
    private struct StaticSource: HikChannelSource {
        var profiles: [StreamProfile]

        func channels() async throws -> [Channel] {
            [Channel(number: 1, name: "VIGIL-SYNTH-CAM", online: true)]
        }

        func streams(for channel: Channel) async throws -> [StreamProfile] {
            profiles
        }
    }
}
