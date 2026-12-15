import Foundation
import Security
import XCTest
import VigilCore
@testable import VigilMac

/// The import flow, headless: absence is a designed state, a failed
/// write never enables watch, a read failure is never folded into
/// absence, and the app's service identity is pinned.
///
/// The REAL app-Keychain round-trip for this store is
/// `AppKeychainStoreGateTests` (gated, like 2.3's) — what passes here
/// proves the model's rules, not the OS's.
@MainActor
final class CredentialImportModelTests: XCTestCase {
    /// Never XCTAssertEqual on secret-shaped values (they echo both sides);
    /// compare behind a message that carries no values.
    private func assertSame(_ lhs: String?, _ rhs: String?, _ message: String) {
        XCTAssert(lhs == rhs, message)
    }

    func testAbsentItemIsTheDesignedNotImportedState() {
        let model = CredentialImportModel(deviceId: "cam-1", store: MemorySecretStore())
        model.refresh()
        XCTAssertEqual(model.state, .notImported)
        XCTAssertFalse(model.canWatch)
        // The state itself is a case, not an error string wearing a case.
        if case .unavailable = model.state {
            XCTFail("absence was reported as failure")
        }
    }

    func testImportSavesBeforeAnythingCanEnableWatch() throws {
        let store = MemorySecretStore()
        let model = CredentialImportModel(deviceId: "cam-1", store: store)
        model.refresh()
        XCTAssertEqual(model.state, .notImported)
        XCTAssertFalse(model.canWatch)

        // The dialog path: type into `pendingSecret`, save once.
        model.pendingSecret = "device-secret"
        XCTAssertFalse(model.canWatch,
                       "typing alone enabled watch — write-first law broken")

        model.savePendingSecret()
        XCTAssertEqual(model.state, .imported)
        XCTAssertTrue(model.canWatch)
        assertSame(try store.password(for: "cam-1"), "device-secret",
                   "saved item missing from the store")
        // The typed value is gone from the model at save time, not kept.
        XCTAssertEqual(model.pendingSecret, "")
    }

    func testFailedSaveNeverEnablesWatch() {
        struct FailingStore: SecretStore {
            func password(for deviceId: String) throws -> String? { nil }
            func setPassword(_ secret: String, for deviceId: String) throws {
                throw SecretStoreError.keychain(-60005)   // 2.0b's ad-hoc write
            }
            func deletePassword(for deviceId: String) throws {}
        }
        let model = CredentialImportModel(deviceId: "cam-1", store: FailingStore())
        model.pendingSecret = "device-secret"
        model.savePendingSecret()
        XCTAssertFalse(model.canWatch, "a refused save enabled watch")
        if case .unavailable(let why) = model.state {
            XCTAssertTrue(why.contains("-60005"), "OSStatus not surfaced: \(why)")
        } else {
            XCTFail("a refused save did not name itself: \(model.state)")
        }
    }

    func testReadFailureIsNeverFoldedIntoAbsence() {
        struct FailingReadStore: SecretStore {
            func password(for deviceId: String) throws -> String? {
                throw SecretStoreError.keychain(-25300)
            }
            func setPassword(_ secret: String, for deviceId: String) throws {}
            func deletePassword(for deviceId: String) throws {}
        }
        let model = CredentialImportModel(deviceId: "cam-1", store: FailingReadStore())
        model.refresh()
        // The exact code 2.0b measured for a silent cross-identity miss:
        // a throwing read is "the store did not answer", never "not imported".
        if case .unavailable = model.state {} else {
            XCTFail("a read failure was reported as absence: \(model.state)")
        }
        XCTAssertFalse(model.canWatch)
    }

    func testExistingItemRefreshesToImportedAndEmptySubmitIsNotASave() throws {
        let store = MemorySecretStore()
        try store.setPassword("already-there", for: "cam-1")
        let model = CredentialImportModel(deviceId: "cam-1", store: store)
        model.refresh()
        XCTAssertEqual(model.state, .imported)
        XCTAssertTrue(model.canWatch)

        model.pendingSecret = ""
        model.savePendingSecret()          // empty dialog submit
        XCTAssertEqual(model.state, .imported, "an empty submit destroyed an existing state")
    }

    func testAppServiceIsItsOwnNameAndNotTheCLIs() {
        XCTAssertEqual(AppKeychainSecretStore.service, "io.github.pom11.vigil.mac",
                       "the 2.4 write-first door depends on this exact service name")
        XCTAssertNotEqual(AppKeychainSecretStore.service, KeychainSecretStore.service,
                          "app store collapsed onto the CLI service")
    }
}

/// The real-OS gate for the import store (same marker file as 2.3's
/// gate; skip is honest, CI shows it skipped). Proves the app binary can
/// own, read back, and clean up an item UNDER THE REAL IMPORT SERVICE —
/// the 2.0b -60005 wall applies to this store exactly as it applied to
/// the selftest item.
final class AppKeychainStoreGateTests: XCTestCase {
    private var gateOn: Bool {
        ProcessInfo.processInfo.environment["VIGIL_APP_KEYCHAIN_TESTS"] == "1"
            || FileManager.default.fileExists(
                atPath: URL(fileURLWithPath: NSHomeDirectory())
                    .appendingPathComponent(".vigil-app-keychain-gate").path)
    }

    func testRoundTripUnderTheRealService() throws {
        try XCTSkipUnless(gateOn,
                          "gated: see AppKeychainGateTests header for the marker file")
        let store = AppKeychainSecretStore()
        let account = "gate-tile-\(UUID().uuidString)"
        let secret = "gate-\(UUID().uuidString)"

        do {
            XCTAssertNil(try store.password(for: account), "fresh account not empty")
            try store.setPassword(secret, for: account)
            assertSame(try store.password(for: account), secret,
                       "own item not read back under the real service")
            // Update path (SecItemUpdate branch) — import over an old value.
            let rotated = secret + "-rotated"
            try store.setPassword(rotated, for: account)
            assertSame(try store.password(for: account), rotated,
                       "update branch did not replace the item")
        }
        try store.deletePassword(for: account)
        XCTAssertNil(try store.password(for: account), "item survived its delete")
    }

    private func assertSame(_ lhs: String?, _ rhs: String?, _ message: String) {
        XCTAssert(lhs == rhs, message)
    }
}
