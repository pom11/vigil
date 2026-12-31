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
                tlsPin: String(repeating: "a1", count: 32), maxChannels: 4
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

    /// One legal device table plus one extra `key = value` line. Both
    /// pieces arrive interpolated, so no credential-shaped literal is
    /// ever written into this file.
    private func deviceTable(extraKey: String, extraValue: String) -> String {
        """
        [[devices]]
        id = "cam-1"
        vendor = "hikvision"
        host = "192.0.2.50"
        username = "admin"
        \(extraKey) = "\(extraValue)"
        """
    }

    /// A device table carrying a credential key is REFUSED, by key name.
    /// Left alone it would decode successfully and be silently ignored —
    /// an operator would believe the file holds a working credential while
    /// that credential sits plaintext on disk. The value never appears in
    /// the error, only the key does (canary asserted absent).
    func testPlaintextCredentialKeysAreRejectedByNameNeverValue() throws {
        let canary = "canary-" + "must-not-surface"
        for key in ["password", "passwd", "secret"] {
            let url = try temporaryConfigURL()
            defer { try? FileManager.default.removeItem(at: url) }
            try deviceTable(extraKey: key, extraValue: canary)
                .write(to: url, atomically: true, encoding: .utf8)

            XCTAssertThrowsError(try VigilConfig.load(from: url), "key \(key)") { error in
                guard let configError = error as? ConfigError,
                      case .plaintextCredentialKey(let deviceId, let named) = configError else {
                    return XCTFail("key \(key): expected plaintextCredentialKey, got \(error)")
                }
                XCTAssertEqual(named, key, "the error must carry the key that was written")
                XCTAssertEqual(deviceId, "cam-1", "and name the device it was written for")

                let message = configError.localizedDescription
                XCTAssertTrue(message.contains(key),
                              "message must name the key \(key): \(message)")
                XCTAssertTrue(message.contains("cam-1"), "and the device id")
                XCTAssertTrue(message.localizedCaseInsensitiveContains("keychain"),
                              "and point at the fix: \(message)")
                XCTAssertFalse(message.contains(canary),
                               "the stored value must never reach the message")
            }
        }
    }

    /// A legal table is unaffected: the guard rejects three names, not
    /// every extra key.
    func testAllowedKeysStillDecodeNextToTheGuard() throws {
        let toml = """
        [[devices]]
        id = "cam-2"
        vendor = "axis"
        host = "192.0.2.51"
        username = "root"
        http_port = 80
        tls = false
        tls_pin = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"
        name = "Porch"
        """
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try toml.write(to: url, atomically: true, encoding: .utf8)
        let config = try VigilConfig.load(from: url)
        XCTAssertEqual(config.devices.count, 1)
        XCTAssertEqual(config.devices[0].tlsPin, "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1")
    }

    /// 2.3: a file-edited `tls_pin` used to decode as a plain String, fail
    /// the blind compare at request time, and the remediation named the
    /// SERVED value — so a one-character typo told the operator to
    /// overwrite a correct pin with an impostor's. The load-time guard
    /// refuses any pin that cannot be a SHA-256 fingerprint, in the same
    /// 64-hex form the `add` path already checks.
    func testRejectsMalformedTlsPinAtLoad() throws {
        let hex64 = String(repeating: "ab", count: 32)
        for pin in [String(hex64.dropLast()), "aabbcc", "z" + String(hex64.dropFirst())] {
            let toml = """
            [[devices]]
            id = "cam-1"
            vendor = "axis"
            host = "192.0.2.60"
            http_port = 443
            tls = true
            username = "root"
            tls_pin = "\(pin)"
            """
            let url = try temporaryConfigURL()
            defer { try? FileManager.default.removeItem(at: url) }
            try toml.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try VigilConfig.load(from: url), "pin \(pin.count) chars") { error in
                XCTAssertEqual(error as? ConfigError, .invalidTlsPin(deviceId: "cam-1"))
                // Never the pin's value, always the field an operator can fix.
                XCTAssertTrue(error.localizedDescription.contains("tls_pin"))
            }
        }
        // The tolerated spellings survive: uppercase, colon-separated, same pin.
        let coloned = stride(from: 0, to: hex64.count, by: 2)
            .map { hex64[hex64.index(hex64.startIndex, offsetBy: $0)..<hex64.index(hex64.startIndex, offsetBy: $0 + 2)].uppercased() }
            .joined(separator: ":")
        let okToml = """
        [[devices]]
        id = "cam-1"
        vendor = "axis"
        host = "192.0.2.60"
        tls = true
        username = "root"
        tls_pin = "\(coloned)"
        """
        let okURL = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: okURL) }
        try okToml.write(to: okURL, atomically: true, encoding: .utf8)
        let config = try VigilConfig.load(from: okURL)
        XCTAssertEqual(config.devices.first?.tlsPin, coloned)
    }

    /// 2.5: a keyed container reads only declared keys, so a misspelled
    /// one — `rtsp_prot` for `rtsp_port` — was silently skipped and the
    /// default applied: vigil dials the wrong port forever with no output
    /// saying a key was skipped. The load now rejects any key it does not
    /// know, per device table and at the top level.
    func testRejectsUnknownKeysAtLoad() throws {
        // The classic typo: the file says 8554, the device gets 554.
        let typo = """
        [[devices]]
        id = "cam-1"
        vendor = "axis"
        host = "192.0.2.70"
        rtsp_prot = 8554
        username = "root"
        """
        let url = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try typo.write(to: url, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try VigilConfig.load(from: url)) { error in
            XCTAssertEqual(error as? ConfigError, .unknownConfigKey(key: "rtsp_prot", deviceId: "cam-1"))
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("rtsp_prot"), "message must name the key: \(message)")
            XCTAssertTrue(message.contains("cam-1"), "and the device it was written under: \(message)")
        }

        // A top-level stray table is a stray key too.
        let strayTop = """
        [watch]
        interval = 5

        [[devices]]
        id = "cam-1"
        vendor = "axis"
        host = "192.0.2.70"
        username = "root"
        """
        let topURL = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: topURL) }
        try strayTop.write(to: topURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try VigilConfig.load(from: topURL)) { error in
            XCTAssertEqual(error as? ConfigError, .unknownConfigKey(key: "watch", deviceId: nil))
        }

        // Both current spellings of every declared key still load: the
        // snake_case file form and the camelCase form that
        // .convertFromSnakeCase passes through unchanged.
        let both = """
        [[devices]]
        id = "cam-1"
        vendor = "axis"
        host = "192.0.2.70"
        http_port = 80
        rtspPort = 554
        tls = true
        tls_pin = "a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1"
        username = "root"
        name = "Porch"
        maxChannels = 8
        """
        let okURL = try temporaryConfigURL()
        defer { try? FileManager.default.removeItem(at: okURL) }
        try both.write(to: okURL, atomically: true, encoding: .utf8)
        let config = try VigilConfig.load(from: okURL)
        XCTAssertEqual(config.devices.first?.rtspPort, 554)
        XCTAssertEqual(config.devices.first?.maxChannels, 8)
    }

    /// 2.4: `max_channels = 0` used to decode clean and read as "this
    /// recorder has no channels" at exit 0 — a false empty recorder that
    /// invites a delete-and-re-add, which additionally wipes the device's
    /// lockout budget. One channel now has to be at least one; the top
    /// bound is a typed mistake, not a working NVR.
    func testRejectsMaxChannelsOutsideOneToTwoHundredFiftySix() throws {
        for bad in [0, -1, 257, 100000] {
            let toml = """
            [[devices]]
            id = "nvr-1"
            vendor = "hikvision"
            host = "192.0.2.80"
            username = "admin"
            max_channels = \(bad)
            """
            let url = try temporaryConfigURL()
            defer { try? FileManager.default.removeItem(at: url) }
            try toml.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try VigilConfig.load(from: url), "max_channels = \(bad)") { error in
                XCTAssertEqual(error as? ConfigError, .maxChannelsOutOfRange(deviceId: "nvr-1"))
                XCTAssertTrue(error.localizedDescription.contains("max_channels"))
            }
        }
        // The ends of the accepted range still load.
        for good in [1, 256] {
            let toml = """
            [[devices]]
            id = "nvr-1"
            vendor = "hikvision"
            host = "192.0.2.80"
            username = "admin"
            max_channels = \(good)
            """
            let url = try temporaryConfigURL()
            defer { try? FileManager.default.removeItem(at: url) }
            try toml.write(to: url, atomically: true, encoding: .utf8)
            let config = try VigilConfig.load(from: url)
            XCTAssertEqual(config.devices.first?.maxChannels, good)
        }
    }

    /// 2.2: a file-edited port outside 1...65535 used to decode clean and
    /// first fail at request time as the device-fault exit 3, naming host
    /// and port — operators debugged healthy cameras instead of their own
    /// typo. The decoder now applies the range the `add` path already
    /// checks, at load, naming the field.
    func testRejectsPortsOutOfRangeAtLoad() throws {
        for (key, bad) in [("rtsp_port", "70000"), ("rtsp_port", "-1"),
                           ("http_port", "65536"), ("http_port", "-80")] {
            let toml = """
            [[devices]]
            id = "cam-1"
            vendor = "axis"
            host = "192.0.2.90"
            \(key) = \(bad)
            username = "root"
            """
            let url = try temporaryConfigURL()
            defer { try? FileManager.default.removeItem(at: url) }
            try toml.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertThrowsError(try VigilConfig.load(from: url), "\(key) = \(bad)") { error in
                XCTAssertEqual(error as? ConfigError, .portOutOfRange(deviceId: "cam-1", field: key))
                XCTAssertTrue(error.localizedDescription.contains(key))
            }
        }
        // The special spellings of the HTTP port stay legal: absent, and
        // the 0 that means "no HTTP API".
        for httpLine in ["", "http_port = 0", "http_port = 443"] {
            let toml = """
            [[devices]]
            id = "cam-1"
            vendor = "axis"
            host = "192.0.2.90"
            \(httpLine)
            rtsp_port = 554
            username = "root"
            """
            let url = try temporaryConfigURL()
            defer { try? FileManager.default.removeItem(at: url) }
            try toml.write(to: url, atomically: true, encoding: .utf8)
            let config = try VigilConfig.load(from: url)
            XCTAssertEqual(config.devices.first?.httpPort,
                           httpLine.isEmpty || httpLine == "http_port = 0" ? nil : 443)
        }
    }

    func testDefaultURLHonorsEnvironmentOverride() {
        // The environment IS the subject, so this test owns it outright:
        // setenv/unsetenv around, never an ambient value. An inherited
        // VIGIL_CONFIG — which scripts/check.sh now exports to a sandbox
        // for the whole run — made the old "assert the shape" version
        // fail on another run's path shape. A test may not read state it
        // does not control, env included.
        let saved = getenv("VIGIL_CONFIG").map { String(cString: $0) }
        defer {
            if let saved { setenv("VIGIL_CONFIG", saved, 1) } else { unsetenv("VIGIL_CONFIG") }
        }
        setenv("VIGIL_CONFIG", "/tmp/vigil-override/vigil.toml", 1)
        XCTAssertEqual(VigilConfig.defaultURL.path, "/tmp/vigil-override/vigil.toml",
                       "VIGIL_CONFIG overrides the default location")
        unsetenv("VIGIL_CONFIG")
        // No override: the default lands in Application Support, shape
        // asserted off the process's own home — never a host-specific
        // literal.
        let home = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        XCTAssertEqual(VigilConfig.defaultURL.path,
                       home.appendingPathComponent("vigil/vigil.toml").path)
    }
}
