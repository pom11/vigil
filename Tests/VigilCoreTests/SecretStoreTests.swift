import XCTest

@testable import VigilCore

/// All values below are synthetic test fixtures. Credential comparisons use
/// `assertSecretEqual` so a failure message never prints a value.
final class SecretStoreTests: XCTestCase {

    /// Compare secret values without letting XCTest print either one.
    private func assertSecretEqual(
        _ lhs: String?,
        _ rhs: String?,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssert(lhs == rhs, message, file: file, line: line)
    }

    // MARK: Environment override

    func testEnvOverridesWrapped() throws {
        let deviceId = "gate-cam-7"
        let envValue = "from-env-fixture-A"
        let wrapped = MemorySecretStore()
        try wrapped.setPassword("from-wrapped-fixture-B", for: deviceId)

        let key = EnvSecretStore.envKey(for: deviceId)
        let store = EnvSecretStore(wrapping: wrapped)

        // Without the variable, the wrapped store answers.
        unsetenv(key)
        assertSecretEqual(
            try store.password(for: deviceId),
            "from-wrapped-fixture-B",
            "wrapped store should answer when the env var is unset"
        )

        // With the variable, it wins over the wrapped store.
        setenv(key, envValue, 1)
        defer { unsetenv(key) }
        assertSecretEqual(
            try store.password(for: deviceId),
            envValue,
            "env value should override the wrapped store"
        )

        // Writes still go to the wrapped store.
        try store.setPassword("from-wrapped-fixture-C", for: deviceId)
        unsetenv(key)
        assertSecretEqual(
            try store.password(for: deviceId),
            "from-wrapped-fixture-C",
            "setPassword should reach the wrapped store"
        )
    }

    func testEnvKeyMapping() {
        XCTAssertEqual(
            EnvSecretStore.envKey(for: "nvr-1"),
            "VIGIL_PASSWORD_NVR_1"
        )
        XCTAssertEqual(
            EnvSecretStore.envKey(for: "front-door-cam"),
            "VIGIL_PASSWORD_FRONT_DOOR_CAM"
        )
        XCTAssertEqual(
            EnvSecretStore.envKey(for: "dev2"),
            "VIGIL_PASSWORD_DEV2"
        )
    }

    // MARK: Keychain (local-only, gated)

    /// Runs only when `VIGIL_KEYCHAIN_TESTS=1` (needs a GUI Keychain session;
    /// CI has none, so there it reports as skipped). Uses a throwaway device
    /// id and deletes the item afterwards, confirming removal.
    func testKeychainRoundTrip() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["VIGIL_KEYCHAIN_TESTS"] == "1",
            "skipped unless VIGIL_KEYCHAIN_TESTS=1 (requires a GUI Keychain session)"
        )
        let store = KeychainSecretStore()
        // Fixed synthetic id so cleanup is independently checkable:
        //   security find-generic-password -s io.github.pom11.vigil -a vigil-selftest
        let deviceId = "vigil-selftest"
        let fixture = "local-only-fixture-\(UUID().uuidString)"
        defer {
            // Belt and braces: the item must not outlive this test.
            try? store.deletePassword(for: deviceId)
        }

        XCTAssertNil(try store.password(for: deviceId), "no item expected before set")

        try store.setPassword(fixture, for: deviceId)
        assertSecretEqual(
            try store.password(for: deviceId),
            fixture,
            "round-trip through the Keychain should return the same value"
        )

        // Replace path (SecItemUpdate, not SecItemAdd).
        let replacement = "local-only-replacement-\(UUID().uuidString)"
        try store.setPassword(replacement, for: deviceId)
        assertSecretEqual(
            try store.password(for: deviceId),
            replacement,
            "setPassword should replace an existing item"
        )

        // Cleanup inside the test: delete, then prove it is gone.
        try store.deletePassword(for: deviceId)
        XCTAssertNil(try store.password(for: deviceId), "no item expected after delete")
    }
}
