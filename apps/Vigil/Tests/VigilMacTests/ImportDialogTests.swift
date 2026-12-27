import Foundation
import XCTest
import VigilCore
@testable import VigilMac

/// The 2.4c defect, pinned from both sides. Reviewer finding, verbatim:
/// "the Save button closes the dialog even when the Keychain write fails,
/// so the error sentence is never seen."
///
/// The rule under test lives on `CredentialImportModel` — a failing
/// `store.setPassword` keeps `importDialogShown` true and flips `state` to
/// `.unavailable`, which is exactly the condition `LiveTileView` renders
/// the error row under; a successful write closes the dialog and leaves
/// the item committed. Both cases are load-bearing: a planted
/// always-close must turn THIS file red.
///
/// Sheets: a mock store only. No SecItem call is in this file — the
/// marker-gated `AppKeychainStoreGateTests` keep the real-Keychain story
/// and stay gated as they are (reviewer standing order).
@MainActor
final class ImportDialogTests: XCTestCase {
    /// A store whose writes always refuse — 2.0b's ad-hoc-build -60005,
    /// the failure the error sentence was designed for.
    private struct AlwaysFailingStore: SecretStore {
        func password(for deviceId: String) throws -> String? { nil }
        func setPassword(_ secret: String, for deviceId: String) throws {
            throw SecretStoreError.keychain(-60005)
        }
        func deletePassword(for deviceId: String) throws {}
    }

    /// A store that refuses the first write and accepts later ones — the
    /// retry loop the defect stole from the operator.
    private final class FailOnceStore: SecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var attempts = 0
        private let memory = MemorySecretStore()
        var attemptCount: Int { lock.lock(); defer { lock.unlock() }; return attempts }

        func password(for deviceId: String) throws -> String? {
            try memory.password(for: deviceId)
        }
        func setPassword(_ secret: String, for deviceId: String) throws {
            lock.lock(); attempts += 1; let first = attempts == 1; lock.unlock()
            if first { throw SecretStoreError.keychain(-60005) }
            try memory.setPassword(secret, for: deviceId)
        }
        func deletePassword(for deviceId: String) throws {
            try memory.deletePassword(for: deviceId)
        }
    }

    func testFailedSaveKeepsDialogOpenWithErrorVisible() {
        let model = CredentialImportModel(deviceId: "cam-1", store: AlwaysFailingStore())
        model.openDialog()
        XCTAssertTrue(model.importDialogShown)
        model.pendingSecret = "device-secret"

        model.saveFromDialog()

        // The defect: a closed dialog HID this state. Staying open is what
        // makes the `.unavailable` row — the one condition LiveTileView
        // renders the warning under — something the operator can see.
        XCTAssertTrue(model.importDialogShown,
                      "a failed Keychain write closed the dialog — the defect is back")
        if case .unavailable(let sentence) = model.state {
            XCTAssertTrue(sentence.contains("-60005"), "OSStatus not surfaced: \(sentence)")
        } else {
            XCTFail("a refused save did not reach .unavailable: \(model.state)")
        }
        XCTAssertFalse(model.canWatch, "a refused save enabled Watch")
    }

    func testSuccessfulSaveClosesDialogAndCommitsItem() throws {
        let store = MemorySecretStore()
        let model = CredentialImportModel(deviceId: "cam-1", store: store)
        model.openDialog()
        model.pendingSecret = "device-secret"

        model.saveFromDialog()

        XCTAssertFalse(model.importDialogShown, "a good save left the dialog open")
        XCTAssertEqual(model.state, .imported)
        XCTAssertTrue(model.canWatch)
        // Committed, not just claimed. Compared behind a message so a
        // failure never echoes the value itself.
        let stored = try store.password(for: "cam-1")
        XCTAssert(stored == "device-secret", "committed item missing from the store")
    }

    func testEmptySubmissionKeepsDialogOpen() {
        let model = CredentialImportModel(deviceId: "cam-1", store: MemorySecretStore())
        model.openDialog()
        model.saveFromDialog()   // nothing typed: not a save attempt
        XCTAssertTrue(model.importDialogShown,
                      "an empty submission dismissed a dialog that saved nothing")
    }

    func testCancelClosesAndDiscardsTypedValue() {
        let model = CredentialImportModel(deviceId: "cam-1", store: MemorySecretStore())
        model.openDialog()
        model.pendingSecret = "typed-then-abandoned"
        model.cancelDialog()
        XCTAssertFalse(model.importDialogShown)
        XCTAssertEqual(model.pendingSecret, "")
    }

    func testOperatorCanRetryAfterAFailedSaveAndSucceed() throws {
        let store = FailOnceStore()
        let model = CredentialImportModel(deviceId: "cam-1", store: store)
        model.openDialog()
        model.pendingSecret = "device-secret"

        model.saveFromDialog()   // first write refuses
        XCTAssertTrue(model.importDialogShown, "the retry path started closed")

        // The operator sees the sentence, hits Save again. Note the dialog
        // kept its field: retrying is re-typing INTO THE OPEN DIALOG.
        model.pendingSecret = "device-secret"
        model.saveFromDialog()   // second write lands

        XCTAssertFalse(model.importDialogShown, "the successful retry did not close")
        XCTAssertEqual(model.state, .imported)
        XCTAssertEqual(store.attemptCount, 2, "the retry did not reach the store twice")
    }
}
