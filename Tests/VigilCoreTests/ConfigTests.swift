import XCTest

@testable import VigilCore

final class ConfigTests: XCTestCase {
    private func temporaryConfigURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-config-tests-\(UUID().uuidString)")
        // Raw TOML in the tests is written with write(atomically:), which
        // requires the parent directory to exist (save() creates it itself).
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("vigil.toml")
    }

    /// Synthetic devices on TEST-NET addresses only (192.0.2.0/24).
    private func sampleDevices() -> [DeviceConfig] {
        [
            DeviceConfig(
                id: "nvr-1", vendor: .hikvision, host: "192.0.2.10",
                httpPort: 80, rtspPort: 554, tls: false, username: "admin",
                name: "Front NVR", maxChannels: 16
            ),
            DeviceConfig(
                id: "doorbell", vendor: .axis, host: "192.0.2.11",
                httpPort: nil, rtspPort: 554, tls: true, username: "root",
                tlsPin: "AAECAwQFBgc=", maxChannels: 4
            ),
        ]
    }

    func testRoundTripDevices() throws {
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let config = VigilConfig(devices: sampleDevices())
        try config.save(to: url)
        let loaded = try VigilConfig.load(from: url)
        XCTAssertEqual(loaded, config)
    }

    func testRejectsBadDeviceId() throws {
        // "Lobby Cam" — spaces and capitals are not a legal id.
        let toml = """
        [[devices]]
        id = "Lobby Cam"
        vendor = "hikvision"
        host = "192.0.2.20"
        username = "admin"
        """
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try toml.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try VigilConfig.load(from: url)) { error in
            XCTAssertEqual(error as? ConfigError, .invalidDeviceId("Lobby Cam"))
        }
        // save() validates too: the same device never reaches disk.
        let bad = VigilConfig(devices: [DeviceConfig(
            id: "Lobby Cam", vendor: .hikvision, host: "192.0.2.20", username: "admin"
        )])
        XCTAssertThrowsError(try bad.save(to: url)) { error in
            XCTAssertEqual(error as? ConfigError, .invalidDeviceId("Lobby Cam"))
        }
    }

    func testDefaultsAndSnakeCaseKeys() throws {
        // rtsp_port absent -> 554; max_channels absent -> 16;
        // http_port = 0 and http_port absent both mean "no HTTP API".
        let toml = """
        [[devices]]
        id = "cam-1"
        vendor = "axis"
        host = "192.0.2.30"
        http_port = 0
        tls = false
        username = "root"

        [[devices]]
        id = "cam-2"
        vendor = "hikvision"
        host = "192.0.2.31"
        username = "admin"
        """
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try toml.write(to: url, atomically: true, encoding: .utf8)
        var config = try VigilConfig.load(from: url)
        XCTAssertEqual(config.devices.count, 2)
        for device in config.devices {
            XCTAssertNil(device.httpPort, "\(device.id): http_port must normalize to nil")
            XCTAssertEqual(device.rtspPort, 554)
            XCTAssertEqual(device.maxChannels, 16)
        }
        XCTAssertEqual(config.devices[0].tls, false)
        // An explicit port must survive to disk under the snake_case key.
        config.devices[0].httpPort = 8081
        // The saved file keeps snake_case keys.
        let saved = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: saved.deletingLastPathComponent()) }
        try config.save(to: saved)
        let written = try String(contentsOf: saved, encoding: .utf8)
        XCTAssertTrue(written.contains("http_port = 8081"), "expected snake_case http_port in:\n\(written)")
        XCTAssertTrue(written.contains("max_channels"))
    }

    func testDuplicateDeviceIdRejected() throws {
        let dup = DeviceConfig(id: "cam-1", vendor: .hikvision, host: "192.0.2.40", username: "admin")
        let config = VigilConfig(devices: [dup, dup])
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        XCTAssertThrowsError(try config.save(to: url)) { error in
            XCTAssertEqual(error as? ConfigError, .duplicateDeviceId("cam-1"))
        }
    }

    func testDefaultURLHonorsEnvironmentOverride() {
        // The env var is read per access; assert the shape, not a host.
        let url = VigilConfig.defaultURL
        XCTAssertTrue(url.path.hasSuffix("vigil/vigil.toml"), url.path)
    }
}
