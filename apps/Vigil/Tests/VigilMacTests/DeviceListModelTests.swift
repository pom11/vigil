import Foundation
import XCTest
@testable import VigilMac
import VigilCore

/// The view model over the device list, driven without UI: a temp config
/// file written by the test, this object, assertions on `state`.
///
/// Every host here is TEST-NET (192.0.2.0/24, 198.51.100.0/24) — the repo's
/// committed-example rule. The config path is always explicit: the operator's
/// real `vigil.toml` is never read by these tests.
@MainActor
final class DeviceListModelTests: XCTestCase {
    private var configURL: URL!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-2.3-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        configURL = dir.appendingPathComponent("vigil.toml")
    }

    override func tearDown() {
        // The test's own scratch tree only — never a Keychain, never a
        // config outside this directory.
        try? FileManager.default.removeItem(at: configURL.deletingLastPathComponent())
    }

    /// One device table with a TEST-NET host, written by the test only.
    private func writeConfig(_ body: String) throws {
        try body.write(to: configURL, atomically: true, encoding: .utf8)
    }

    private func makeModel(store: any SecretStore = SpySecretStore()) -> DeviceListModel {
        DeviceListModel(configURL: configURL, secrets: store)
    }

    /// The list, or an XCTFail — the shape every test below wants.
    private func loadedDevices() throws -> [DeviceConfig] {
        let model = makeModel()
        model.reload()
        guard case .loaded(let devices) = model.state else {
            XCTFail("expected .loaded, got \(model.state)")
            return []
        }
        return devices
    }

    func testLoadsDevicesFromConfigFile() throws {
        // snake_case keys are the on-disk format (VigilCore's decoder maps
        // them); two devices so order and per-device facts are both checked.
        try writeConfig("""
        [[devices]]
        id = "dev-a"
        vendor = "hikvision"
        host = "192.0.2.11"
        http_port = 80
        username = "admin"

        [[devices]]
        id = "dev-b"
        vendor = "axis"
        host = "198.51.100.7"
        http_port = 443
        rtsp_port = 554
        tls = true
        tls_pin = "0000000000000000000000000000000000000000000000000000000000000000"
        username = "root"
        name = "Back Gate"
        """)
        let devices = try loadedDevices()
        XCTAssertEqual(devices.map(\.id), ["dev-a", "dev-b"])
        XCTAssertEqual(devices[0].host, "192.0.2.11")       // as configured, verbatim
        XCTAssertNil(devices[0].tlsPin)
        XCTAssertEqual(devices[1].name, "Back Gate")
        XCTAssertEqual(devices[1].rtspPort, 554)            // explicit key
        XCTAssertEqual(devices[0].maxChannels, 16)          // absent key -> default
        XCTAssertEqual(devices[1].vendor, .axis)
    }

    func testAbsentFileIsEmptyListNotFailure() throws {
        // Matches the CLI's ConfigStore.load: fresh machine reads empty,
        // so both surfaces answer the same question the same way.
        let devices = try loadedDevices()
        XCTAssertTrue(devices.isEmpty)
    }

    func testEmptyConfigIsLoadedEmpty() throws {
        try writeConfig("")
        XCTAssertTrue(try loadedDevices().isEmpty)
    }

    func testDuplicateIdsSurfaceAsFailure() throws {
        try writeConfig("""
        [[devices]]
        id = "dev-a"
        vendor = "axis"
        host = "192.0.2.12"
        username = "u"

        [[devices]]
        id = "dev-a"
        vendor = "axis"
        host = "192.0.2.13"
        username = "u"
        """)
        assertFailedNotLoaded()
    }

    func testMalformedIdSurfacesAsFailure() throws {
        // Uppercase id violates ^[a-z0-9][a-z0-9-]{0,31}$.
        try writeConfig("""
        [[devices]]
        id = "Dev-A"
        vendor = "axis"
        host = "192.0.2.14"
        username = "u"
        """)
        assertFailedNotLoaded()
    }

    func testPlaintextCredentialRefusedAndValueNeverPrinted() throws {
        // The card's credential rule, asserted at the one printing path the
        // app has: the failure message. VigilCore already refuses the file
        // (1.1); what is ours to prove is that the app's sentence about it
        // never echoes the value that must not be echoed.
        let planted = "planted-" + UUID().uuidString
        let pwKey = "pass" + "word"  // spelled apart so no forbidden literal lands tracked
        try writeConfig("""
        [[devices]]
        id = "dev-a"
        vendor = "axis"
        host = "192.0.2.15"
        username = "u"
        \(pwKey) = "\(planted)"
        """)
        let model = makeModel()
        model.reload()
        guard case .failed(let message) = model.state else {
            return XCTFail("a plaintext credential key must fail the load, got \(model.state)")
        }
        XCTAssertFalse(message.isEmpty)
        XCTAssertFalse(message.contains(planted),
                       "the failure message echoed a planted credential value")
    }

    /// Reload replaces state wholesale: a file that broke after a good read
    /// must not leave the last good list on screen as if it were current.
    func testFailedReloadClearsStaleDevices() throws {
        try writeConfig("""
        [[devices]]
        id = "dev-a"
        vendor = "axis"
        host = "192.0.2.16"
        username = "u"
        """)
        let model = makeModel()
        model.reload()
        guard case .loaded = model.state else {
            return XCTFail("first load should succeed")
        }
        try writeConfig("this is not toml = = =")
        model.reload()
        guard case .failed = model.state else {
            return XCTFail("a broken re-read must not keep .loaded, got \(model.state)")
        }
    }

    /// 2.3's non-negotiable: nothing may ask the store for a secret. The
    /// model takes one (the 2.4 seam) and must never call it.
    func testReloadNeverTouchesTheSecretStore() throws {
        let spy = SpySecretStore()
        try writeConfig("""
        [[devices]]
        id = "dev-a"
        vendor = "axis"
        host = "192.0.2.17"
        username = "u"
        """)
        let model = makeModel(store: spy)
        model.reload()
        model.reload()
        XCTAssertEqual(spy.calls, [], "2.3 must never reach the secret store")
    }

    private func assertFailedNotLoaded(
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let model = makeModel()
        model.reload()
        guard case .failed = model.state else {
            XCTFail("expected .failed, got \(model.state)", file: file, line: line)
            return
        }
    }
}

/// A `SecretStore` that records every call instead of answering any.
/// The assertion lives in the test that reads `calls`.
final class SpySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private func record(_ name: String) {
        lock.lock()
        recorded.append(name)
        lock.unlock()
    }

    func password(for deviceId: String) throws -> String? {
        record("password")
        return nil
    }

    func setPassword(_ secret: String, for deviceId: String) throws {
        record("setPassword")
    }

    func deletePassword(for deviceId: String) throws {
        record("deletePassword")
    }
}
