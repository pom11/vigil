import Foundation
import VigilCore

/// The seam's start-failure vocabulary — the app-side spelling of the
/// hub's `StreamError`/`DeviceError.credentialRejected`, defined here
/// because `VigilStream` is not linkable from this target yet
/// (upstream ask #1). The production adapter's job is a lossless map
/// FROM the hub's errors ONTO these cases; nothing above the seam ever
/// names a hub type.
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
}

/// Wiring-level refusal: the tile is correctly assembled but a piece it
/// needs is not linkable in THIS build. Carries the visible sentence —
/// this is the card's own boundary made honest (the 2.4 upstream asks are
/// listed at the bottom of this file) instead of a button that pretends.
struct TileWiringError: Error, Equatable, Sendable {
    var sentence: String
}

/// The production `TileStreaming` of THIS build: refuses with the named
/// gap, throws before doing anything (no password read, no socket), and
/// is the only implementation that ships until `Package.swift` grows the
/// `VigilStream` product (the 2.4 upstream ask, #1).
///
/// Replacing it is a pure-forwarder adapter over `StreamHub`
/// (start/stats/stopAll), already shaped by the `TileStreaming` protocol —
/// see the protocol's header: production will add no logic, only the two
/// struct maps from `TileTypes.swift`.
struct UnwiredTileStreaming: TileStreaming {
    let sentence: String

    init(reason: String = UnwiredTileStreaming.defaultReason) {
        sentence = reason
    }

    static let defaultReason =
        "no live sessions yet: the app cannot link VigilStream until Package.swift exports it (2.4 upstream ask)"

    func start(device: DeviceConfig, profile: StreamProfile) async throws -> any TileFeed {
        throw TileWiringError(sentence: sentence)
    }

    func sampleCount(key: TileStreamKey) async -> Int? { nil }

    func stopAll() async {}
}

/// The production `FrameConsumer` of THIS build, and the second 2.4
/// blocker written down as a state (upstream ask #2/#3, bottom of file).
///
/// Why this cannot honestly decode anything from a real hub session today,
/// with file:line evidence from main:
///   * `IPCamKitStreamSource` concatenates a frame's NAL units BARE into
///     `Sample.data` (VigilStream/IPCamKitStreamSource.swift:119-123) —
///     no start codes, no length prefixes — so NAL boundaries are
///     unrecoverable, and `VigilDecode.EncodedSample` requires `.annexB`
///     or `.avcc` framing (VigilDecode/Sample.swift:10-13).
///   * `VideoDecoder.init(codec:formatDescription:)` (VigilDecode/
///     VideoDecoder.swift:43) demands a format description, and no public
///     VigilStream surface delivers the SDP parameter sets
///     `SDPParameterSets` needs — `ProbedChannel` (RTSPProbe.swift:36-55)
///     carries `StreamProfile`s only.
/// A consumer that mis-framed the bytes anyway would get a CoreMedia
/// error at best and a wrong picture at worst; the designed visible state
/// is this one sentence instead.
struct WaitingDecodeConsumer: FrameConsumer {
    let sentence: String

    init(reason: String = WaitingDecodeConsumer.defaultReason) {
        sentence = reason
    }

    static let defaultReason =
        "decode not wired: hub samples carry no NAL framing and no public API delivers SDP parameter sets (2.4 upstream asks #2/#3)"

    func consume(_ sample: TileSample) -> FrameOutcome {
        .blocked(sentence)
    }

    func close() {}
}

// MARK: - The 2.4 upstream asks (exact signatures, per this card's boundary)
//
// 1. Package.swift: `.library(name: "VigilStream", targets: ["VigilStream"])`
//    and `.library(name: "VigilDecode", targets: ["VigilDecode"])`.
//    Without them apps/Vigil cannot link 2.1 or 2.2 at all.
// 2. VigilStream: the production source must emit DELIMITED access units.
//    Smallest honest change: `IPCamKitStreamSource` writes
//    4-byte-big-endian-length-prefixed NALs (AVCC) into `Sample.data` and
//    `Sample`'s header documents that framing; the app then maps to
//    `EncodedSample(bytes:framing: .avcc, …)` losslessly. (Alternative:
//    `Sample.nalus: [Data]` — bigger blast radius; the length-prefix
//    spelling matches what 2.2's `EncodedSample.joiningAVCC` already is.)
// 3. VigilStream: a public path from DESCRIBE to parameter sets, e.g.
//    `RTSPProbe.probeChannels` surfacing per-slot
//    `VideoStream.sps/pps/vps` (base64 sprop strings) so
//    `SDPParameterSets.h265ParameterSets(vps:sps:pps:)` / `.parse` can
//    build the format description `VideoDecoder.init` demands.
