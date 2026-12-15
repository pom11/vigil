import Foundation

/// The app-side mirror of the hub's identity and sample shapes.
///
/// These are 1:1 field-for-field mirrors of `VigilStream.StreamKey` and
/// `VigilStream.Sample`, deliberately NOT imports: `Package.swift` (which
/// this card must not edit) exports no `VigilStream` product, so the app
/// cannot link it yet (the 2.4 upstream ask). When the product lands, the
/// production `TileStreaming` adapter forwards by mapping these two
/// structs — nothing above the seam changes, and the test sheets below the
/// seam already speak this vocabulary.
struct TileStreamKey: Hashable, Sendable, CustomStringConvertible {
    var deviceId: String
    var streamId: String

    var description: String { "\(deviceId)/\(streamId)" }
}

/// One forwarded video sample.
///
/// Mirrors `VigilStream.Sample`, and inherits its documented weakness
/// honestly: `data` is "the access unit's NAL units as one contiguous
/// buffer" with no framing claim. That is exactly why no consumer in this
/// app may hand these bytes to a decoder that needs framed input (see
/// `WaitingDecodeConsumer`); a consumer that drops or counts them is fine.
struct TileSample: Sendable {
    var codec: String
    var data: Data
    var timestamp: Double
    var isKeyframe: Bool
}
