import Foundation

/// The app-side mirror of the hub's identity and sample shapes.
///
/// 1:1 field-for-field mirrors of `VigilStream.StreamKey` and
/// `VigilStream.Sample`. They survived the 2.4c wiring on purpose:
/// the whole point of the seam is that nothing above it names a hub
/// type, so the sheets script this vocabulary and production
/// (`HubTileStreaming`) is the only code allowed to cross between the
/// two spellings — by field-for-field map, lossless both ways.
struct TileStreamKey: Hashable, Sendable, CustomStringConvertible {
    var deviceId: String
    var streamId: String

    var description: String { "\(deviceId)/\(streamId)" }
}

/// One forwarded video sample.
///
/// Mirrors `VigilStream.Sample` and inherits its framing claim: `data`
/// is the access unit AVCC-framed (4-byte big-endian lengths), the
/// 2.4-upstream contract. `VigilTileDecoder` consumes it as
/// `EncodedSample(framing: .avcc)` — a byte copy, no second parser.
struct TileSample: Sendable {
    var codec: String
    var data: Data
    var timestamp: Double
    var isKeyframe: Bool
}
