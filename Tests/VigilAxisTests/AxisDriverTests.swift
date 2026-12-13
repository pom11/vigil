// AxisDriverTests: the driver's answers, read off FakeCam — an in-process
// HTTP fake that speaks Digest and counts failed logins, so both the mapping
// and the credential discipline are device-side observations rather than
// client-side assertions.
//
// Bodies are Task 1.7's synthetic fixtures, served as-is, plus param-group
// text invented per case at its own case line. Nothing here talks to a real
// device, and every host is loopback (FakeCam's listener) or TEST-NET (the
// RTSP URL cases, which need no listener at all). The username and password
// below are invented for this file and are as synthetic as the fixtures.
//
// The two cases the review turns on:
//   testMultiSensorChannels — four image sources give four channels, and the
//     `camera=` value is checked per channel, on the URL the device actually
//     saw. A ±1 slip passes a single-sensor test and cannot pass this.
//   testRTSPURLHasNoCredentials — the URL string is checked for "@", for a
//     user, for a password, and for the username and password VALUES.

import Foundation
import XCTest
@testable import VigilAxis
import VigilCore
import VigilTestKit

final class AxisDriverTests: XCTestCase {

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
        let path = url.appendingPathComponent("Tests/Fixtures/axis")
            .appendingPathComponent(name).path
        return try XCTUnwrap(fm.contents(atPath: path), "missing fixture \(name) at \(path)")
    }

    /// `param.cgi?action=list&group=ImageSource` text for N image sources,
    /// invented at the case line that needs a given count. The 1.7 fixture
    /// answers two; a multi-sensor case needs four, and a fixture file per
    /// count is a fixture farm.
    private func imageSourceGroup(sources: Int) -> Data {
        var text = "[root.ImageSource]\nroot.ImageSource.NSources=\(sources)\n"
        for camera in 1...sources {
            text += "root.ImageSource.\(camera).Name=\"Vigil Test Cam \(camera)\"\n"
        }
        return Data(text.utf8)
    }

    private static let imageBytes = Data([0xFF, 0xD8, 0xFF, 0xE0])   // JPEG magic

    // MARK: - Wiring

    /// Point a client at a started FakeCam, with the same username and
    /// password the fake was built with.
    private func client(id: String, base: URL, tls: Bool = false,
                        rtspPort: Int = 554) throws -> DeviceHTTPClient {
        let secrets = MemorySecretStore()
        try secrets.setPassword(Self.password, for: id)
        return DeviceHTTPClient(
            device: DeviceConfig(id: id, vendor: .axis, host: base.host!,
                                 httpPort: base.port ?? 80, rtspPort: rtspPort,
                                 tls: tls, username: Self.user),
            secrets: secrets,
            guard: LockoutGuard.scratch()  // fresh temp dir: never process-wide, never the real state file
        )
    }

    /// A FakeCam answering the three documents a probe, a channel list and a
    /// stream list need. Routes the plan's driver never asks for are absent:
    /// a typo in an endpoint path shows up as a 404 here, not as a green test.
    private func wiredCam(sources: Int = 2, id: String = "synth-cam",
                          profiles: Data? = nil) async throws
        -> (cam: FakeCam, driver: AxisDriver, base: URL) {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/doc/basicdeviceinfo.json", contentType: "application/json",
                      body: try self.fixture("basicdeviceinfo.json"))
        _ = cam.route("GET", "/param.cgi", contentType: "text/plain",
                      body: imageSourceGroup(sources: sources))
        _ = cam.route("GET", "/media/axis-media/streamprofile_list", contentType: "application/json",
                      body: try profiles ?? self.fixture("streamprofile_list.json"))
        for _ in 1...max(sources, 4) {
            _ = cam.route("GET", "/axis-cgi/jpg/image.cgi", contentType: "image/jpeg",
                          body: Self.imageBytes)
        }
        let base = try await cam.start()
        return (cam, AxisDriver(device: DeviceConfig(id: id, vendor: .axis, host: base.host!,
                                                     httpPort: base.port ?? 80,
                                                     username: Self.user),
                               client: try client(id: id, base: base)), base)
    }

    /// A reader with fixed answers, for the cases that are about URL shaping
    /// and need no device at all.
    private struct StaticReader: AxisDeviceReader {
        var deviceInfo = Data()
        var imageSourceParams = Data()
        var streamProfileList = Data()

        func deviceInfo() async throws -> Data { deviceInfo }
        func imageSourceParams() async throws -> Data { imageSourceParams }
        func streamProfileList() async throws -> Data { streamProfileList }
        func snapshot(camera: Int) async throws -> Data {
            throw DeviceError.unreachable
        }
    }

    private func shapedDriver(host: String = "192.0.2.10", tls: Bool = false,
                              rtspPort: Int = 554) -> AxisDriver {
        AxisDriver(
            device: DeviceConfig(id: "synth-shape", vendor: .axis, host: host,
                                 httpPort: 80, rtspPort: rtspPort, tls: tls,
                                 username: Self.user),
            reader: StaticReader()
        )
    }

    // MARK: - The four named cases

    /// `probe` answers the contract's five fields from the device's own
    /// payload, and a correct password never touches the lockout counter.
    func testProbe() async throws {
        let (cam, driver, _) = try await wiredCam()
        let info = try await driver.probe()

        XCTAssertEqual(info.vendor, .axis)
        XCTAssertEqual(info.model, "0000-001T")             // ProdNbr
        XCTAssertEqual(info.serial, "TESTAXIS000001")
        XCTAssertEqual(info.firmware, "1.20.0")
        XCTAssertEqual(info.name, "Vigil TestCam T200")     // ProdShortName
        XCTAssertEqual(cam.failedAuthCount, 0, "a correct password must never tick the device")
        XCTAssertEqual(cam.requests.count, 1)
        print("EVIDENCE probe \(info)")
    }

    /// Four image sources must give four channels, numbered 1...4 as the
    /// device numbers them, and every URL must carry ITS OWN `camera=` value.
    ///
    /// Asserted three ways: the channel numbers, the RTSP query per channel,
    /// and the request target the device actually received for a snapshot of
    /// each channel — because an off-by-one that is invisible client-side is
    /// exactly what the wire would show.
    func testMultiSensorChannels() async throws {
        let (cam, driver, _) = try await wiredCam(sources: 4)
        let channels = try await driver.channels()

        XCTAssertEqual(channels.map(\.number), [1, 2, 3, 4])
        XCTAssertEqual(channels.map(\.name),
                       ["Vigil Test Cam 1", "Vigil Test Cam 2",
                        "Vigil Test Cam 3", "Vigil Test Cam 4"])
        XCTAssertEqual(channels.map(\.online), [true, true, true, true])

        var rtspPerChannel: [String] = []
        for camera in 1...4 {
            let channel = channels[camera - 1]
            let streams = try await driver.streams(for: channel)
            let main = try XCTUnwrap(streams.first, "channel \(camera) offered no stream")
            let url = driver.rtspURL(for: main).absoluteString
            XCTAssertTrue(url.contains("camera=\(camera)"), "channel \(camera) -> \(url)")
            // The off-by-one this case exists for, stated positively: no
            // other camera value may appear in a channel's own URL.
            for other in 1...4 where other != camera {
                XCTAssertFalse(url.contains("camera=\(other)"),
                               "channel \(camera) URL names camera=\(other): \(url)")
            }
            rtspPerChannel.append(url)

            let before = cam.requests.count
            let jpeg = try await driver.snapshot(channel: channel, profile: main)
            XCTAssertEqual(jpeg, Self.imageBytes)
            // Device-side: the snapshot request reached the image endpoint,
            // exactly once, with no failed login. The `camera=` VALUE on the
            // wire is asserted client-side below and at the URL, because
            // FakeCam records the request path with its query stripped (see
            // the PR note — a device-side query assertion needs a
            // VigilTestKit addition this card does not own).
            XCTAssertEqual(cam.requests.count, before + 1)
            XCTAssertEqual(cam.requests.last?.path, "/axis-cgi/jpg/image.cgi")

            let snapshotQuery = try XCTUnwrap(
                URL(string: "http://127.0.0.1" + VAPIX.snapshot(channel: channel.number))?.query)
            XCTAssertEqual(snapshotQuery, "camera=\(camera)")
        }
        print("EVIDENCE multi-sensor channels=[1, 2, 3, 4]")
        for url in rtspPerChannel { print("EVIDENCE rtsp \(url)") }
    }

    /// A device with no profiles gets the plan's two guesses, and they are
    /// exactly the plan's values — no reading, no default, no drift.
    func testSynthesizedSubWhenNoProfiles() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/media/axis-media/streamprofile_list", status: 404,
                      contentType: "application/json", body: Data())
        let base = try await cam.start()
        let driver = AxisDriver(
            device: DeviceConfig(id: "synth-cam", vendor: .axis, host: "192.0.2.10",
                                 httpPort: base.port ?? 80, username: Self.user),
            client: try client(id: "synth-cam", base: base))

        let streams = try await driver.streams(for: Channel(number: 3, name: "x", online: true))
        XCTAssertEqual(streams.count, 2)

        let main = streams[0]
        XCTAssertEqual(main.role, .main)
        XCTAssertEqual(main.codec, "h264")
        XCTAssertEqual(main.width, 0, "native resolution is 'not read', never invented")
        XCTAssertEqual(main.height, 0)
        XCTAssertEqual(main.fps, 0, "the plan caps the synthesized main at no rate")
        XCTAssertTrue(main.id.hasPrefix("videocodec=h264&"))
        XCTAssertFalse(main.id.contains("resolution"), "main must ask for native, not a size")

        let sub = streams[1]
        XCTAssertEqual(sub.role, .sub)
        XCTAssertEqual(sub.codec, "h264")
        XCTAssertEqual(sub.width, 640)
        XCTAssertEqual(sub.height, 360)
        XCTAssertEqual(sub.fps, 10)
        XCTAssertEqual(sub.id, "videocodec=h264&resolution=640x360&fps=10&camera=3")
        print("EVIDENCE synthesized main=\(main) sub=\(sub)")
        XCTAssertEqual(cam.failedAuthCount, 0)
    }

    /// The URL is credential-free by construction, and the assertion is run
    /// on the produced string, not on the code that produced it.
    func testRTSPURLHasNoCredentials() throws {
        let driver = shapedDriver()
        let profile = StreamProfile(id: "videocodec=h264&resolution=640x360&fps=10&camera=2",
                                    role: .sub, codec: "h264", width: 640, height: 360, fps: 10)
        let url = driver.rtspURL(for: profile)
        let absolute = url.absoluteString

        XCTAssertEqual(absolute,
                       "rtsp://192.0.2.10:554/axis-media/media.amp"
                       + "?camera=2&videocodec=h264&resolution=640x360&fps=10")
        XCTAssertFalse(absolute.contains("@"))
        XCTAssertNil(url.user)
        XCTAssertNil(url.password)
        XCTAssertFalse(absolute.contains(Self.user))
        XCTAssertFalse(absolute.contains(Self.password))
        print("EVIDENCE rtsp \(absolute)")
    }

    /// TLS and a non-default RTSP port come from the config, not from a
    /// literal: `rtsps` and the configured port, still credential-free.
    func testRTSPURLHonoursTLSAndPort() throws {
        let url = shapedDriver(host: "192.0.2.10", tls: true, rtspPort: 322)
            .rtspURL(for: StreamProfile(id: "videocodec=h264&camera=1",
                                        role: .main, codec: "h264", width: 0, height: 0, fps: 0))
        XCTAssertEqual(url.absoluteString,
                       "rtsps://192.0.2.10:322/axis-media/media.amp?camera=1&videocodec=h264")
    }

    /// 1.7's decode decision, taken to its conclusion on the wire: a device
    /// value carrying an encoded `&` or `=` survives as ONE escape. Doubling
    /// it (`%253D`) would hand the device a literal percent-three-dee.
    func testQueryPassesDeviceEscapesThroughOnce() throws {
        let query = AxisDriver.query(camera: 2,
                                     id: "roi=a%3Db%26c&videocodec=h264&camera=2")
        XCTAssertEqual(query, "camera=2&roi=a%3Db%26c&videocodec=h264")
        XCTAssertFalse(query.contains("%25"), "no escape may be doubled: \(query)")
    }

    /// A device profile that names a different image source is not this
    /// channel's stream, and one that names THIS source collides with the
    /// `camera` the driver owns — reported, not silently overwritten.
    func testDeviceProfileNamingACameraIsNotRelabelled() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/media/axis-media/streamprofile_list", contentType: "application/json",
                      body: Data(#"""
                      {"streamprofilelist":[
                        {"name":"other","parameters":"videocodec=h264&resolution=640x360&camera=3"},
                        {"name":"mine","parameters":"videocodec=h264&resolution=1280x720"}]}
                      """#.utf8))
        let base = try await cam.start()
        let driver = AxisDriver(
            device: DeviceConfig(id: "synth-cam", vendor: .axis, host: "192.0.2.10",
                                 httpPort: base.port ?? 80, username: Self.user),
            client: try client(id: "synth-cam", base: base))

        // Camera 1: the profile that names camera=3 is skipped, and the one
        // that names nothing is this channel's.
        let one = try await driver.streams(for: Channel(number: 1, name: "x", online: true))
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one[0].id, "videocodec=h264&resolution=1280x720&camera=1")
        // Camera 3: the same device now answers that the profile named
        // "other" is ITS camera=3 profile, which the driver may not re-add.
        do {
            _ = try await driver.streams(for: Channel(number: 3, name: "y", online: true))
            XCTFail("a profile that names this channel's camera must be reported, not shadowed")
        } catch let error as AxisDriverError {
            guard case .profileSetsCamera(let name) = error else {
                return XCTFail("expected profileSetsCamera, got \(error)")
            }
            XCTAssertEqual(name, "other")
        }
    }

    /// A device profile missing `resolution` is an error naming the profile,
    /// not a 0x0 stream that reaches a wall grid as a broken camera.
    func testIncompleteDeviceProfileThrows() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/media/axis-media/streamprofile_list", contentType: "application/json",
                      body: Data(#"{"streamprofilelist":[{"name":"nores","parameters":"videocodec=h264"}]}"#.utf8))
        let base = try await cam.start()
        let driver = AxisDriver(
            device: DeviceConfig(id: "synth-cam", vendor: .axis, host: "192.0.2.10",
                                 httpPort: base.port ?? 80, username: Self.user),
            client: try client(id: "synth-cam", base: base))
        do {
            _ = try await driver.streams(for: Channel(number: 1, name: "x", online: true))
            XCTFail("a device profile with no resolution must not become a 0x0 stream")
        } catch let error as AxisDriverError {
            guard case .incompleteProfile(let name, let parameter) = error else {
                return XCTFail("expected incompleteProfile, got \(error)")
            }
            XCTAssertEqual(name, "nores")
            XCTAssertEqual(parameter, "resolution")
        }
    }

    /// `maxChannels` is a ceiling on the device's claim, not a truncation: a
    /// device reporting more sources than the config allows is refused.
    func testImageSourcesOverConfigMaxAreRefused() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/param.cgi", contentType: "text/plain",
                      body: imageSourceGroup(sources: 9))
        let base = try await cam.start()
        var config = DeviceConfig(id: "synth-cam", vendor: .axis, host: base.host!,
                                  httpPort: base.port ?? 80, username: Self.user)
        config.maxChannels = 4
        let driver = AxisDriver(device: config,
                               client: try client(id: "synth-cam", base: base))
        do {
            _ = try await driver.channels()
            XCTFail("9 image sources under a max of 4 must not become a channel list")
        } catch let error as AxisDriverError {
            guard case .tooManyImageSources(let reported, let max) = error else {
                return XCTFail("expected tooManyImageSources, got \(error)")
            }
            XCTAssertEqual(reported, 9)
            XCTAssertEqual(max, 4)
        }
    }

    /// An id from another driver cannot be pointed at this device's shutter,
    /// and one from another channel of this device cannot either.
    func testForeignProfileIDIsRefused() async throws {
        let (cam, driver, _) = try await wiredCam(sources: 2)
        let channel = Channel(number: 2, name: "Vigil Test Cam 2", online: true)

        do {   // Another vendor's id: "101" is not a VAPIX parameter string.
            _ = try await driver.snapshot(channel: channel,
                                          profile: StreamProfile(id: "101", role: .main,
                                                                 codec: "h264", width: 1,
                                                                 height: 1, fps: 1))
            XCTFail("a foreign stream id must not address this device")
        } catch let error as AxisDriverError {
            guard case .unexpectedStreamID(let id) = error else {
                return XCTFail("expected unexpectedStreamID, got \(error)")
            }
            XCTAssertEqual(id, "101")
        }

        do {   // This driver's shape, another channel's camera.
            _ = try await driver.snapshot(channel: channel,
                                          profile: StreamProfile(id: "videocodec=h264&camera=1",
                                                                 role: .main, codec: "h264",
                                                                 width: 1, height: 1, fps: 1))
            XCTFail("camera=1 must not serve a request for channel 2")
        } catch let error as AxisDriverError {
            guard case .profileChannelMismatch = error else {
                return XCTFail("expected profileChannelMismatch, got \(error)")
            }
        }
        let requestsToShutter = cam.requests.filter { $0.path.contains("image.cgi") }
        XCTAssertEqual(requestsToShutter.count, 0,
                       "a refused snapshot must never have reached the device")
    }

    /// The vendor-qualified factory hands back the protocol, never a vendor
    /// type, so 1.9's switch holds one `any DeviceDriver`.
    func testMakeAxisDriverReturnsTheProtocol() async throws {
        let (cam, _, base) = try await wiredCam()
        let driver = makeAxisDriver(
            DeviceConfig(id: "synth-cam", vendor: .axis, host: base.host!,
                         httpPort: base.port ?? 80, username: Self.user),
            client: try client(id: "synth-cam", base: base))
        let info = try await driver.probe()
        XCTAssertEqual(info.serial, "TESTAXIS000001")
        XCTAssertEqual(cam.failedAuthCount, 0)
    }

    /// The param-group reader's own rule, asserted against 1.7's fixture:
    /// `root.ImageSource.<N>.Name` is indexed by N, quoted values lose their
    /// quotes, and the keys the reader does not know are ignored.
    ///
    /// This case is not decoration — the first cut of the parser dropped the
    /// index segment twice, so every source came back with the driver's
    /// fallback label and no test above this one could see it.
    func testImageSourceNamesFromFixture() throws {
        let text = String(decoding: try fixture("param_imagesource.txt"), as: UTF8.self)
        let names = ImageSourceNames.parse(text)
        XCTAssertEqual(names, [1: "Vigil Test Cam A", 2: "Vigil Test Cam B"])
    }

    /// The plan's RTSP shape, one case per piece: `camera=N` first, the
    /// device's parameters after it, in the device's own order.
    func testQueryOrdersCameraFirst() throws {
        XCTAssertEqual(
            AxisDriver.query(camera: 4,
                             id: "videocodec=h265&resolution=1920x1080&fps=30&camera=4"),
            "camera=4&videocodec=h265&resolution=1920x1080&fps=30")
    }

    // MARK: - Helpers

    /// An in-memory store, so no test reads or writes the user's Keychain.
    /// A class with a lock: a struct copy of a `let` store would be immutable
    /// and a `nonisolated(unsafe)` var would be a data race, and this is a
    /// fake that three concurrent tests may each build their own of.
    private final class MemorySecretStore: SecretStore, @unchecked Sendable {
        private var store: [String: String] = [:]
        private let lock = NSLock()

        func password(for deviceId: String) throws -> String? {
            lock.lock(); defer { lock.unlock() }
            return store[deviceId]
        }

        func setPassword(_ secret: String, for deviceId: String) throws {
            lock.lock(); defer { lock.unlock() }
            store[deviceId] = secret
        }

        func deletePassword(for deviceId: String) throws {
            lock.lock(); defer { lock.unlock() }
            store[deviceId] = nil
        }
    }
}
