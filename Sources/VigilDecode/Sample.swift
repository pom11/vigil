import Foundation

/// How the bytes of an access unit delimit their NAL units.
///
/// Both spellings arrive in this project's world: Annex-B from a container
/// or a file, and the 4-byte length-prefixed AVCC form an RTSP depacketizer
/// writes — IPCamKit's `PublicVideoFrame` hands raw NALs and says to build
/// samples exactly this way. A decoder session takes either, per sample;
/// re-framing is the splitter's and joiner's job, not the caller's.
public enum SampleNALFraming: Sendable, Equatable {
    case annexB
    case avcc
}

/// One access unit, framed, with what the decoder needs to place it.
///
/// This is VigilDecode's input contract until 2.1's `VigilStream.Sample`
/// lands beside the StreamHub that produces it; a sample of that type will
/// carry the same three facts (bytes, keyframe, presentation time) and map
/// onto this struct at the call site. VigilDecode names no transport type,
/// so nothing here blocks or is blocked by the stream side.
public struct EncodedSample: Sendable {
    /// The access unit: parameter sets may ride in band (an IDR frame from
    /// an RTSP source usually carries its SPS/PPS); the decoder strips them.
    public var bytes: Data

    public var framing: SampleNALFraming

    /// Whether decoding may start at this frame (IDR for H.264, IRAP for
    /// H.265) — the same definition the transport's frames carry.
    public var isKeyframe: Bool

    /// Presentation time in seconds, stamped onto the sample handed to
    /// VideoToolbox and echoed back on the output.
    public var presentationTime: Double

    public init(bytes: Data, framing: SampleNALFraming,
                isKeyframe: Bool, presentationTime: Double) {
        self.bytes = bytes
        self.framing = framing
        self.isKeyframe = isKeyframe
        self.presentationTime = presentationTime
    }

    /// Joins raw NAL units — one per element, header first, no start code
    /// and no length prefix, exactly as IPCamKit's `PublicVideoFrame.nalus`
    /// delivers them — into one AVCC-framed sample.
    public static func joiningAVCC(nalus: [Data], isKeyframe: Bool,
                                   presentationTime: Double) -> EncodedSample {
        var bytes = Data()
        for nal in nalus {
            bytes.appendAVCCLength(nal.count)
            bytes.append(nal)
        }
        return EncodedSample(bytes: bytes, framing: .avcc,
                             isKeyframe: isKeyframe,
                             presentationTime: presentationTime)
    }

    /// The same access unit re-delimited. Splitting first and re-joining
    /// means the output is well-formed by construction even when the input
    /// carries zero-length padding between start codes.
    public func reframed(to target: SampleNALFraming) throws -> EncodedSample {
        guard target != framing else { return self }
        let nalus = try NALUnits.split(bytes, framing: framing)
        var bytes = Data()
        switch target {
        case .annexB:
            for nal in nalus {
                bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x01])
                bytes.append(nal)
            }
        case .avcc:
            for nal in nalus {
                bytes.appendAVCCLength(nal.count)
                bytes.append(nal)
            }
        }
        return EncodedSample(bytes: bytes, framing: target,
                             isKeyframe: isKeyframe,
                             presentationTime: presentationTime)
    }
}

/// Access-unit framing: the split both framings, and nothing else.
public enum NALUnits {

    /// Splits one access unit into its NAL units, header byte first.
    ///
    /// Annex-B: NALs run start code to start code (`00 00 01` or
    /// `00 00 00 01`), trailing zero bytes — the emulation-prevention
    /// padding an encoder leaves at an access-unit end — trimmed. AVCC: a
    /// 4-byte big-endian length before every NAL; a length that does not
    /// fit the remaining bytes is corruption and says so.
    public static func split(_ bytes: Data, framing: SampleNALFraming) throws -> [Data] {
        switch framing {
        case .annexB: return try splitAnnexB(bytes)
        case .avcc: return try splitAVCC(bytes)
        }
    }

    private static func splitAnnexB(_ bytes: Data) throws -> [Data] {
        // Two passes over one contiguous read: first find every start code,
        // then slice between them. A start code is 00 00 01 at its shortest;
        // the extra zero of the 4-byte form belongs to the previous NAL's
        // trailing padding, which is trimmed anyway.
        var starts: [Int] = []
        var nalus: [Data] = []
        let n = bytes.count
        var i = 0
        while i + 2 < n {
            if bytes[bytes.startIndex + i] == 0,
               bytes[bytes.startIndex + i + 1] == 0,
               bytes[bytes.startIndex + i + 2] == 1 {
                starts.append(i + 3)
                i += 3
            } else {
                i += 1
            }
        }
        guard starts.isEmpty == false, starts[0] < n else {
            throw DecodeError.malformedAnnexB
        }
        for (position, start) in starts.enumerated() {
            // Run to the next start code; the zeros directly before a
            // start code, and the zeros at the very end, are
            // emulation-prevention padding an encoder leaves behind —
            // trimmed, never trusted.
            let rawEnd = position + 1 < starts.count ? starts[position + 1] - 3 : n
            let end = rawEnd - trailingZeroCount(bytes, upTo: rawEnd)
            guard end > start else { throw DecodeError.malformedAnnexB }
            let nal = bytes[bytes.startIndex + start ..< bytes.startIndex + end]
            guard nal.count >= 1 else { throw DecodeError.malformedAnnexB }
            nalus.append(Data(nal))
        }
        return nalus
    }

    /// Zeros directly before `upTo` that belong to the *previous* NAL as
    /// padding. Stop at the first non-zero; the run sitting against a
    /// start code is padding by definition, and at most 3 zeros can be
    /// padding (a 4-byte start code's own zeros were accounted for above).
    private static func trailingZeroCount(_ bytes: Data, upTo: Int) -> Int {
        var count = 0
        var i = upTo - 1
        while i >= 0, bytes[bytes.startIndex + i] == 0, count < 3 {
            count += 1
            i -= 1
        }
        return count
    }

    private static func splitAVCC(_ bytes: Data) throws -> [Data] {
        var nalus: [Data] = []
        var i = 0
        let n = bytes.count
        while i < n {
            guard i + 4 <= n else { throw DecodeError.malformedAVCC }
            let base = bytes.startIndex
            let length = (Int(bytes[base + i]) << 24) | (Int(bytes[base + i + 1]) << 16)
                | (Int(bytes[base + i + 2]) << 8) | Int(bytes[base + i + 3])
            guard length > 0, i + 4 + length <= n else { throw DecodeError.malformedAVCC }
            nalus.append(Data(bytes[base + i + 4 ..< base + i + 4 + length]))
            i += 4 + length
        }
        guard nalus.isEmpty == false else { throw DecodeError.malformedAVCC }
        return nalus
    }
}

extension Data {
    /// 4-byte big-endian length prefix, the AVCC delimiter.
    mutating func appendAVCCLength(_ count: Int) {
        precondition(count >= 0 && count < Int(UInt32.max))
        append(UInt8((count >> 24) & 0xFF))
        append(UInt8((count >> 16) & 0xFF))
        append(UInt8((count >> 8) & 0xFF))
        append(UInt8(count & 0xFF))
    }
}
