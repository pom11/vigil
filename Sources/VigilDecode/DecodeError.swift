import Foundation

/// The codec a decoder session is built for.
///
/// The two cases are the two codecs the fleet's devices actually serve
/// (`h264`/`h265`, spelled as ISAPI and the SDP spell them). The raw-value
/// strings match `RTSPProbe`'s `codecName` tokens so a probed
/// `StreamProfile.codec` maps onto a decoder without a translation table
/// drifting from the probe's own vocabulary.
public enum VigilCodec: String, Sendable, Equatable {
    case h264
    case h265
}

/// Every failure VigilDecode can report, carrying the code that produced it.
///
/// OSStatus/vImage codes ride along verbatim: an operator reading a
/// decompression failure off a wall tile needs the number VideoToolbox
/// actually returned, not a prose guess about it.
public enum DecodeError: Error, Equatable, Sendable {
    // sprop parsing
    case spropEmpty
    case spropNotBase64(field: Int)
    case spropEmptyParameterSet(field: Int)
    /// A "parameter set" that is really an Annex-B stream: sprop fields carry
    /// one bare NAL each, never a start-coded sequence. Accepting one here
    /// would silently double-frame the set when the format description is
    /// built, so it is refused at the parse.
    case spropCarriesStartCodes(field: Int)
    /// Parameter sets in an order VideoToolbox will not take: H.264 leads
    /// with the SPS, H.265 with the VPS, and nothing else is this decoder's
    /// input.
    case unexpectedParameterSetNAL(field: Int, header: UInt8)
    /// H.265 with fewer than the three parameter sets: CoreMedia names VPS,
    /// SPS and PPS as its own floor, and an SDP missing `sprop-vps` is a
    /// stream this decoder cannot describe.
    case h265NeedsVpsSPSPPS(count: Int)
    case noParameterSets

    // session/sample plumbing (OSStatus unless named otherwise)
    case formatDescription(OSStatus)
    case sessionCreation(OSStatus)
    case blockBuffer(OSStatus)
    case sampleBuffer(OSStatus)
    case decode(OSStatus)
    /// Frames before the first keyframe are refused, not attempted: a
    /// decoder asked to start mid-GOP answers with a data error, and the
    /// honest reading of "not yet" is not a decode failure.
    case awaitingKeyframe
    /// `decode` on a session past `close()` — named, not an OSStatus
    /// costume.
    case closed
    case malformedAnnexB
    case malformedAVCC
    /// An access unit with no picture in it once the parameter sets are
    /// stripped — nothing to decode, said out loud rather than returned as
    /// a frame that never arrives.
    case noPictureNAL

    // scaler
    case unsupportedSourceFormat(OSType)
    case emptyPixelBuffer
    case invalidScaleSize(width: Int, height: Int)
    /// A vImage error code, decimal as vImage returns it.
    case scaling(Int)
}
