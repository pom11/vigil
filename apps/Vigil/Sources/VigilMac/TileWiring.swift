import Foundation
import VigilCore

// The seam's start-failure vocabulary — the app-side spelling of the
// hub's `StreamError`/`DeviceError.credentialRejected`, kept because the
// app's contract is this enum, not the hub's: `HubTileStreaming` maps
// ONTO these cases and nothing above the seam ever names a hub type.
// (They were introduced as a stand-in while `VigilStream` was not a
// linkable product; the 2.4c wiring keeps the seam and retires the
// excuse — the vocabulary is now load-bearing, not provisional.)
enum TileStartError: Error, Equatable, Sendable {
    /// A fresh challenge refused the credential, or the guard refused
    /// earlier. Terminal for the tile, mirroring the guard's own reach.
    case credentialRejected(deviceId: String)
    /// No password in the injected store — nothing was sent, nothing is
    /// marked rejected; the fix is a Keychain write, not a retry.
    case missingCredential(deviceId: String)
    /// The config cannot name a stream URL. Carries the fix sentence.
    case invalidConfig(deviceId: String, detail: String)
    /// Anything worth a re-dial later (a dead source, an unreachable
    /// route): the hub's non-refusal class.
    case transient(reason: String)
    /// 2.5 (1.16): the app-wide session budget is already spent — the
    /// hub itself has no cap (verified at a861368), so this is the
    /// app-side ceiling's word, thrown by `BudgetedTileStreaming`
    /// BEFORE any hub hop. Not `transient` on purpose: an auto-retry of
    /// a full wall is a retry storm against a fixed condition; the fix
    /// is an operator stopping a session, so the tile surfaces `.blocked`.
    case tooManySessions(deviceId: String, maxLive: Int)
}

/// Wiring-level refusal: the tile is correctly assembled but a piece it
/// needs cannot run in THIS situation. Carries the visible sentence —
/// the same honesty rule that first justified it (a designed gap shown
/// as a sentence, never a button that pretends), now exercised by the
/// decode setup refusals in `VigilTileDecoder.swift`, which surface as
/// `.blocked` chip words through `BlockedDecodeConsumer`.
struct TileWiringError: Error, Equatable, Sendable {
    var sentence: String
}

// 2.4c retired, with their excuses, from this file:
//   * `UnwiredTileStreaming` — replaced by `HubTileStreaming.swift`,
//     the real 2.1 `StreamHub` forwarded (the PR #40 product made that
//     link possible; the seam protocol was shaped for it and did not move).
//   * `WaitingDecodeConsumer` — replaced by `VigilTileDecoder.swift`,
//     the real 2.2 `VideoDecoder` fed by framed `Sample.data` and probe
//     parameter sets (both public since PR #40).
//   * `TilePlaceholderProfile` (`VigilAppWiring.swift`) — the profile
//     now comes from the probe, via `TilePlan.swift`. Tests keep their
//     own fixtures and may still name the old shapes if a stale-path
//     test needs them; production may not.
