import Foundation

/// Decoder for a `Transfer-Encoding: chunked` response body (RFC 9112 §7.1),
/// used by the raw device HTTP path — the coding Axis VAPIX answers with.
///
/// ## Why a pure function of the whole body, not an incremental reader
///
/// `decode(_:)` takes every body byte seen so far and restarts from the
/// first chunk header. So there is NO decoder state between receives: a
/// verdict is a function of the bytes, never of how the stream happened to
/// be cut into TCP segments. Re-scanning costs one memcpy per chunk per
/// receive — device JSON is a few kilobytes, and the buffer was already
/// fully retained by the non-chunked path, so nothing new is held. The
/// statefulness this buys back is exactly the class of bug that hides in a
/// chunked reader: correct on a clean run, wrong when a chunk straddles a
/// segment boundary.
///
/// ## Framing rules implemented (and only these)
///
/// 1. size line  = hex digits up to CRLF; anything from the first `;` on is
///    a chunk extension and is NOT part of the size (RFC 9112 7.1.1);
/// 2. then exactly that many data bytes, then a mandatory CRLF;
/// 3. repeat until the size is `0`; then read trailer lines up to the
///    terminating empty CRLF and stop — trailers are SKIPPED, never
///    interpreted (a client that needs a trailer value needs a design
///    decision, not a decoder);
/// 4. a stream that has not reached that terminating CRLF is NOT a success.
///    `.incomplete` means "ask again when more bytes arrive"; at end of
///    stream the caller turns it into `DeviceError.bodyTruncated`, never
///    into the short body it has so far.
///
/// Strict on purpose: no leading whitespace on a size line, no missing
/// CRLF anywhere, a non-hex or absurdly long size is `.malformed` rather
/// than a guess. Every leniency here would re-frame the body silently and
/// hand back bytes from a position the device never intended.
enum ChunkedBody {
    enum Outcome: Equatable, Sendable {
        /// The last chunk and its terminating CRLF were consumed. The body
        /// is the concatenation of the chunk data, framing removed.
        case complete(Data)
        /// A valid prefix of framing with the stream still open: keep
        /// reading. Never a partial success — the caller sees no body here.
        /// At END of stream this same verdict is what the caller turns into
        /// `DeviceError.bodyTruncated`: a body that never reached its last
        /// chunk is not a short success.
        case incomplete
        /// Framing more data cannot fix: a size line that is not hex, empty,
        /// or longer than `maxSizeDigits`; chunk data not closed by CRLF.
        case malformed
    }

    /// RFC 9112 7.1: a sender must not generate a chunk-size longer than it
    /// can represent, and 15 hex digits already exceeds any address space
    /// this process could fill. Refusing a longer line is the overflow
    /// guard — an overflowing `Int` size would otherwise become a negative
    /// or a small number and read the WRONG bytes as the body.
    private static let maxSizeDigits = 15

    static func decode(_ bytes: [UInt8]) -> Outcome {
        var body = Data()
        var i = 0

        while true {
            // --- 1. size line ------------------------------------------------
            guard let lineEnd = findCRLF(bytes, from: i) else { return .incomplete }
            var digits = i
            while digits < lineEnd, bytes[digits] != UInt8(ascii: ";") { digits += 1 }
            // Optional whitespace belongs to the extension, not the size.
            var digitEnd = digits
            while digitEnd > i, bytes[digitEnd - 1] == UInt8(ascii: " ")
                || bytes[digitEnd - 1] == UInt8(ascii: "\t") { digitEnd -= 1 }
            let size = parseHex(bytes[i..<digitEnd])
            guard let size else { return .malformed }   // empty / non-hex / too long
            i = lineEnd + 2

            // --- 3. last chunk: skip trailers, stop at the terminating CRLF --
            if size == 0 {
                while true {
                    guard let trailerEnd = findCRLF(bytes, from: i) else { return .incomplete }
                    if trailerEnd == i { return .complete(body) }   // the empty line ends it
                    i = trailerEnd + 2                               // a trailer line: skipped
                }
            }

            // --- 2. exactly `size` data bytes, then a mandatory CRLF --------
            let dataEnd = i + size
            guard dataEnd <= bytes.count else { return .incomplete }
            body.append(contentsOf: bytes[i..<dataEnd])
            i = dataEnd
            guard i + 2 <= bytes.count else { return .incomplete }
            guard bytes[i] == 13, bytes[i + 1] == 10 else { return .malformed }
            i += 2
        }
        // Unreachable: every path returns. Kept out of the loop by that fact.
    }

    /// The index of the next CRLF at or after `from`, or nil if the stream
    /// has not delivered a complete line yet.
    private static func findCRLF(_ bytes: [UInt8], from: Int) -> Int? {
        var i = from
        while i + 1 < bytes.count {
            if bytes[i] == 13, bytes[i + 1] == 10 { return i }
            i += 1
        }
        return nil
    }

    /// Hex digits to an Int, or nil for an empty run, a non-hex byte, or
    /// more than `maxSizeDigits` digits.
    private static func parseHex(_ slice: ArraySlice<UInt8>) -> Int? {
        guard !slice.isEmpty, slice.count <= maxSizeDigits else { return nil }
        var value = 0
        for byte in slice {
            let digit: Int
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = Int(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = Int(byte - UInt8(ascii: "a")) + 10
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = Int(byte - UInt8(ascii: "A")) + 10
            default: return nil
            }
            value = value &* 16 + digit
        }
        return value
    }
}
