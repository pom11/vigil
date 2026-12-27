import CoreVideo
import Foundation
import VigilDecode
import VigilStream

/// The production `FrameConsumer`: the real 2.2 `VideoDecoder`, and one
/// `DecodedFrameRelay` downstream of it.
///
/// Confinement, not sharing (the `ErasedSampleIterator` rule, the one
/// this repo already signs for non-Sendable pump state): the pump task
/// builds a consumer, calls `consume` on it in order, and closes it —
/// never two callers, ever. `@unchecked Sendable` claims exactly that,
/// the same sentence `StreamSubscription`'s declaration signs.
///
/// The map in is the 2.4-upstream contract: `TileSample.data` is
/// AVCC-framed, so it crosses as `EncodedSample(framing: .avcc)` — a
/// byte copy in, VideoToolbox out, 32BGRA (`VideoDecoder
/// .outputPixelFormat`) into the relay.
///
/// Outcomes, straight off 2.2's semantics:
///   * a buffer out of `decode`  → `.decoded`, and the relay's write
///     point (this is the ONLY path to the `live` chip — 2.4's law,
///     now with a real pixel on the other side of it);
///   * a nil buffer (a pure parameter-set/SEI unit after the strip) →
///     `.skipped`, exactly as 2.2 documents it;
///   * `.awaitingKeyframe` (samples before the first IDR) →
///     `.skipped` — a skip-worthy consumer signal, not a failure;
///   * any other decode failure → `.blocked` with the OSStatus in the
///     sentence (2.2's law: operators deserve the number VideoToolbox
///     actually returned).
final class VigilTileDecoder: FrameConsumer, @unchecked Sendable {
    private var decoder: VideoDecoder?   // nil ⇒ close() already ran
    private let frames: DecodedFrameRelay

    /// - Throws: whatever `makeVigilConsumer` maps onto a visible
    ///   sentence — a codec with no decoder, or a plan with no
    ///   parameter sets, never a half-built session.
    init(plan: TilePlan, frames: DecodedFrameRelay) throws {
        self.frames = frames
        self.decoder = try Self.buildDecoder(for: plan)
    }

    private static func buildDecoder(for plan: TilePlan) throws -> VideoDecoder {
        guard let codec = VigilCodec(rawValue: plan.profile.codec) else {
            throw TileDecodeSetupError(
                sentence: "codec '\(plan.profile.codec)' has no decoder — this build decodes h264 and h265")
        }
        guard let sets = plan.parameterSets else {
            throw TileDecodeSetupError(
                sentence: "the probe carried no SDP parameter sets for stream "
                    + "'\(plan.profile.id)' — a decoder cannot be described from nothing")
        }
        let format = try SDPParameterSets.formatDescription(codec: codec,
                                                            parameterSets: sets.ordered)
        return try VideoDecoder(codec: codec, formatDescription: format)
    }

    func consume(_ sample: TileSample) -> FrameOutcome {
        guard let decoder else { return .skipped }   // closed mid-drain: nothing claims `live`
        let encoded = EncodedSample(bytes: sample.data, framing: .avcc,
                                    isKeyframe: sample.isKeyframe,
                                    presentationTime: sample.timestamp)
        do {
            guard let buffer = try decoder.decode(encoded) else {
                return .skipped
            }
            frames.deliver(buffer)
            return .decoded
        } catch DecodeError.awaitingKeyframe {
            return .skipped     // pre-IDR: the designed warm-up, 2.2's own reading
        } catch let error as DecodeError {
            return .blocked("decode failed (\(error)) — stream '\(sample.codec)'")
        } catch {
            return .blocked("decode failed (\(type(of: error))) — stream '\(sample.codec)'")
        }
    }

    func close() {
        decoder?.close()
        decoder = nil
    }
}

/// A decode setup refusal: the sentence a tile shows when a decoder
/// cannot exist for this plan at all. Payload-free by construction —
/// codec names and stream ids only.
struct TileDecodeSetupError: Error, Equatable, Sendable {
    var sentence: String
}

/// The consumer for a plan whose decoder could never be built. Reports
/// the refusal on the first sample and stops the feed — the designed
/// visible state, the way 2.4 shipped it for the link-time gap, now
/// carrying the plan's own reason.
struct BlockedDecodeConsumer: FrameConsumer {
    let sentence: String

    func consume(_ sample: TileSample) -> FrameOutcome { .blocked(sentence) }
    func close() {}
}

/// The production `makeConsumer` factory: build the real decoder for
/// this plan, or name why there isn't one. Never a consumer that
/// prettily drops frames it could not decode.
func makeVigilConsumer(plan: TilePlan, frames: DecodedFrameRelay) -> any FrameConsumer {
    do {
        return try VigilTileDecoder(plan: plan, frames: frames)
    } catch let error as TileDecodeSetupError {
        return BlockedDecodeConsumer(sentence: error.sentence)
    } catch let error as DecodeError {
        // Format-description refusals land here (order, h265-without-
        // VPS, …): 2.2 carries the code, the chip shows it verbatim.
        return BlockedDecodeConsumer(sentence: "cannot build a decoder: \(error)")
    } catch {
        return BlockedDecodeConsumer(sentence: "cannot build a decoder (\(type(of: error)))")
    }
}
