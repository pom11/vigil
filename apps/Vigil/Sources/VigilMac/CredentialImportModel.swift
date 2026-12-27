import Foundation
import Observation
import VigilCore

/// One device's credential situation, as the app can honestly know it.
///
/// `.notImported` is the designed state the import flow exists to show —
/// visible on the tile, NOT an error string. Its precision is the 2.0b
/// lesson: a sandboxed app CAN read its own items, so a `nil` here is
/// genuinely "no app item exists", while a throwing read is "the Keychain
/// itself did not answer" — a different sentence, never folded into absence.
enum CredentialState: Equatable {
    /// Nothing has been read yet — the view shows nothing, not "not imported".
    case unloaded
    /// No item in the app's own service for this device. The import button's state.
    case notImported
    /// An item exists in the app's own service. Watch may be enabled.
    case imported
    /// The store itself failed; the string is a `SecretStoreError`
    /// description — OSStatus numbers, never a credential value.
    case unavailable(String)
}

/// The import flow for ONE device: enter the device secret once, saved
/// FIRST, and only then is watch enabled.
///
/// Write-first law (1.1): this model is the only place a typed string
/// exists, and its one exit is `store.setPassword`. There is deliberately
/// no method that hands a secret to a stream, a hub, or a URL — connect
/// starts only after the hub's own injected store (the same service)
/// returns an item, so "typed but never saved" cannot reach the wire even
/// by a future caller's mistake.
///
/// Import validates by attempting a WRITE, and only a write: a save that
/// the app's own Keychain refuses (e.g. an unsigned build, 2.0b's -60005)
/// surfaces as `.unavailable`; nothing is read cross-identity, nothing is
/// prompted (2.0b: cross-identity reads are the SecurityAgent hang).
@MainActor
@Observable
final class CredentialImportModel {
    let deviceId: String

    private(set) var state: CredentialState = .unloaded

    /// The typed-but-not-yet-saved value, owned by the dialog's `SecureField`
    /// binding only. Cleared on every transition out of the dialog; never
    /// interpolated into an error, a log, or `state`.
    var pendingSecret: String = ""

    /// Whether the import dialog is open. Lives HERE, not as view `@State`,
    /// because the rule that closes it — only a save that WORKED may dismiss
    /// the dialog — is model law, not a view decision (2.4c review: a view
    /// that closed on failure hid the error sentence it existed to show).
    var importDialogShown = false

    private let store: any SecretStore

    init(deviceId: String, store: any SecretStore) {
        self.deviceId = deviceId
        self.store = store
    }

    /// The one gate the tile checks before any connect path.
    var canWatch: Bool { state == .imported }

    /// Asks the app's own store whether an item exists. Never reads the
    /// CLI's service — that read is the silently-wrong one (2.0b).
    func refresh() {
        do {
            state = try store.password(for: deviceId) == nil ? .notImported : .imported
        } catch {
            state = .unavailable(Self.message(for: error))
        }
    }

    /// Save, then — and only then — report success. Success is decided by
    /// the store returning without throwing; no read-back, no re-parse, no
    /// second opinion. On failure the old state stands corrected to
    /// `.unavailable`, so `canWatch` flips false exactly when the write
    /// that enables it failed.
    ///
    /// The return value is the dialog's close condition: `true` ONLY for a
    /// non-empty write the store accepted. An empty submission is not a
    /// save attempt and answers `false` — the dialog has nothing to show
    /// but the field the operator still has to fill.
    @discardableResult
    func savePendingSecret() -> Bool {
        let secret = pendingSecret
        pendingSecret = ""   // the typed value leaves this object HERE, now
        guard !secret.isEmpty else {
            refresh()   // an empty submission is not a save attempt
            return false
        }
        do {
            try store.setPassword(secret, for: deviceId)
            state = .imported
            return true
        } catch {
            state = .unavailable(Self.message(for: error))
            return false
        }
    }

    /// Forget the typed value without saving — dialog cancelled.
    func cancelPendingSecret() {
        pendingSecret = ""
    }

    // MARK: - Dialog law (2.4c): a failed save keeps the dialog open

    /// Open the import dialog. Stale typing never survives a re-open.
    func openDialog() {
        cancelPendingSecret()
        importDialogShown = true
    }

    /// Cancel: discard the typed value and close. Closing on cancel is not
    /// the save law — nothing was claimed, nothing has to be visible.
    func cancelDialog() {
        cancelPendingSecret()
        importDialogShown = false
    }

    /// The Save button's one action. THE rule, in code: the dialog closes
    /// only when the write actually landed, so a refused Keychain keeps
    /// its sentence on screen — the operator sees the failure, retries,
    /// or gives up, instead of staring at a silently-dismissed dialog.
    func saveFromDialog() {
        if savePendingSecret() {
            importDialogShown = false
        }
    }

    /// The one error → sentence mapping for this surface. `SecretStoreError`
    /// carries only OSStatus codes and fixed text (1.2 contract); anything
    /// unexpected is named by type, payload withheld.
    private static func message(for error: Error) -> String {
        if let storeError = error as? SecretStoreError {
            return storeError.localizedDescription
        }
        return "The Keychain did not answer (\(type(of: error)))."
    }
}
