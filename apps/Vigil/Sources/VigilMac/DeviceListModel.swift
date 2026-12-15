import Foundation
import Observation
import VigilCore

/// The device sidebar's state, with no SwiftUI in it.
///
/// Everything 2.3 shows is decided here, so the app's tests drive it directly —
/// a temp config file path, this object, no window. The view layer below adds
/// nothing to those decisions; it renders `state` and nothing else.
///
/// Two rules from the card bound this type:
///
///   * Devices come from `VigilConfig.load(from:)` — the one config reader
///     the CLI's `device ls` uses. The app never parses TOML itself, so the
///     app and the CLI cannot disagree about what a config says, and every
///     1.1 refusal (plaintext credential key, bad id, duplicate id) applies
///     to the app exactly as it does to the CLI.
///   * 2.3 is read-only and imports nothing: this type never calls
///     `secrets` (see below), never starts a stream, never writes a config.
@MainActor
@Observable
public final class DeviceListModel {
    /// What a load attempt produced. `.failed` carries an operator-facing
    /// sentence naming the file and the fix, never a secret value:
    /// `ConfigError` cases carry identifiers only (1.1's contract), and any
    /// other error is reduced to its type, not its payload.
    public enum State: Equatable {
        /// Nothing has been read yet — the view shows a placeholder, not "no devices".
        case unloaded
        /// Read successfully. Empty means the file lists no devices (or is absent).
        case loaded([DeviceConfig])
        /// The read failed; the string says why and what to do.
        case failed(String)
    }

    /// The last load outcome. `reload()` replaces it wholesale — a failed
    /// reload never leaves stale devices on screen claiming to be current.
    public private(set) var state: State = .unloaded

    /// The file this list was read from, always explicit — never an ambient
    /// `VIGIL_CONFIG` read at some distance from here. The app's entry point
    /// passes `VigilConfig.defaultURL`; a test passes a path it just wrote.
    public let configURL: URL

    /// The store 2.4's import flow will write device passwords through.
    ///
    /// Held, not used: in 2.3 nothing may request, display, or store a
    /// password (the 2.0b spike's import-flow decision — the app owns its
    /// own Keychain items, fed by an explicit import, never by reading the
    /// CLI's). Taking it in `init` now is what keeps that seam out of the
    /// view layer later; no code path in 2.3 calls it.
    public let secrets: any SecretStore

    public init(configURL: URL, secrets: any SecretStore) {
        self.configURL = configURL
        self.secrets = secrets
    }

    /// Reads `configURL` and replaces `state`.
    ///
    /// An absent file is not a failure — it is the fresh-machine state, and
    /// the CLI's `ConfigStore.load` reads it as an empty list; the app
    /// mirrors that so both surfaces say "no devices configured" rather
    /// than one erroring where the other is empty.
    public func reload() {
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            state = .loaded([])
            return
        }
        do {
            state = .loaded(try VigilConfig.load(from: configURL).devices)
        } catch {
            state = .failed(Self.message(for: error, configURL: configURL))
        }
    }

    /// The one error → sentence mapping. Never echoes a config value.
    static func message(for error: Error, configURL: URL) -> String {
        if let configError = error as? ConfigError,
           let described = (configError as LocalizedError).errorDescription {
            return described
        }
        // `decodeFailed` carries only the file name and a Foundation reason;
        // anything else is named by type. Neither branch can print a secret:
        // no ConfigError case carries a value, and this fallback prints no
        // payload at all.
        return "\(configURL.lastPathComponent) could not be read (\(type(of: error))). Check it with `vigil device ls`."
    }
}
