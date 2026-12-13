import Foundation

/// Decoder for a `Transfer-Encoding: chunked` response body (RFC 9112 §7.1),
/// used by the raw device HTTP path — the coding Axis VAPIX answers with.
///
/// ## Two entry points, one set of framing rules
///
/// `decode(_:)` is a pure function of every body byte seen so far and
/// restarts from the first chunk header. Its verdict is a function of the
/// bytes, never of how the stream happened to be cut into TCP segments —
/// it is the truth-table seam the tests call directly, and it stays that
/// way forever.
///
/// The live path uses `Cursor` instead, because re-scanning the whole
/// buffer after every receive costs work quadratic in (body size ×
/// segment count) for a device that streams a large body in many pieces.
/// `Cursor` carries a position over the bytes appended so far — bytes
/// already consumed are never re-parsed — while `sizeLine(_:at:)` and the
/// CRLF/data rules below stay the ONE definition of framing, shared by
/// both entry points, so the two can never drift on what `.incomplete`
/// or `.malformed` means at a segment boundary.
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
            guard let line = sizeLine(bytes, at: i) else { return .incomplete }
            guard case let .ok(size, next) = line else { return .malformed }
            i = next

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

    /// The size-line rule of RFC 9112 7.1, in one place for both entry
    /// points: hex digits up to CRLF, everything from the first `;` on is a
    /// chunk extension, trailing blanks belong to the extension, not the
    /// size. `nil` means the line has not fully arrived (the caller keeps
    /// reading, then calls again with more bytes — re-parsing a partial
    /// size line is harmless and rare).
    static func sizeLine(_ bytes: [UInt8], at start: Int) -> SizeLine? {
        guard let lineEnd = findCRLF(bytes, from: start) else { return nil }
        var digits = start
        while digits < lineEnd, bytes[digits] != UInt8(ascii: ";") { digits += 1 }
        // Optional whitespace belongs to the extension, not the size.
        var digitEnd = digits
        while digitEnd > start, bytes[digitEnd - 1] == UInt8(ascii: " ")
            || bytes[digitEnd - 1] == UInt8(ascii: "\t") { digitEnd -= 1 }
        guard let size = parseHex(bytes[start..<digitEnd]) else { return .malformed }
        return .ok(size: size, dataStart: lineEnd + 2)
    }

    enum SizeLine {
        case ok(size: Int, dataStart: Int)
        case malformed
    }

    /// The index of the next CRLF at or after `from`, or nil if the stream
    /// has not delivered a complete line yet.
    static func findCRLF(_ bytes: [UInt8], from: Int) -> Int? {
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

extension ChunkedBody {
    /// Incremental chunked decoder for the live receive loop: carries its
    /// position, its remaining-byte count and its phase ACROSS receives, so
    /// bytes already consumed are never re-parsed. That removes the
    /// quadratic re-scan (every body byte was re-walked after every
    /// receive) while `decode(_:)`'s verdicts stay exactly what they were.
    ///
    /// The three fields are ONE contract, never derived from each other:
    /// every `.reading` return leaves `phase`, `position` and `remaining`
    /// saying exactly where to continue. The bug this guards against is a
    /// resumption that lands mid-chunk and re-reads chunk DATA as a size
    /// line (a chunk that straddles a segment boundary — the 1.4d torture
    /// payload exists precisely to catch that class).
    ///
    /// Ownership keeps the statefulness honest: a value held by exactly one
    /// `Exchange`, and an `Exchange` is one connection and one response —
    /// a fresh request therefore constructs a fresh Cursor and can never
    /// observe a previous request's position.
    struct Cursor {
        /// What one `advance` decided. `exceedsCap` is reported by the
        /// CALLER as "the device sent too much" — it is a transfer-budget
        /// decision, not a framing outcome, so it is not an `Outcome`.
        enum Decision: Equatable, Sendable {
            /// Still valid framing, more bytes needed: keep receiving.
            case reading
            /// The decoded body has reached `maxBodyBytes` bytes. Reported
            /// the INSTANT the count is met — a stream that would later
            /// frame wrongly, or never terminate, is a detail of a body
            /// this process has already refused to hold.
            case exceedsCap
            /// The last chunk and its terminating CRLF were consumed.
            /// Same meaning (and same bytes) as `decode`'s `.complete`.
            case complete(Data)
            /// Same meaning as `decode`'s `.malformed`.
            case malformed
        }

        /// Bytes already consumed (never re-parsed).
        private(set) var position = 0
        /// Chunk data consumed so far, framing removed.
        private(set) var body = Data()

        /// Bytes of the CURRENT chunk's data not yet consumed. Meaningful
        /// only while `phase == .data`.
        private var remaining = 0

        /// Where the cursor waits — the DURABLE phase, never re-derived
        /// from the other fields:
        /// * `.size`     — a size line is next, at `position`;
        /// * `.data`     — the chunk at `position` still owes `remaining`
        ///   data bytes;
        /// * `.close`    — the chunk's data is DONE at `position`; its
        ///   closing CRLF is being awaited/checked;
        /// * `.trailers` — the last chunk's `0` line is consumed; trailer
        ///   lines run until the terminating empty CRLF.
        private enum Phase { case size, data, close, trailers }
        private var phase: Phase = .size

        init() {}

        /// Consume as much valid framing as `bytes` allows and return the
        /// verdict. `bytes` is the whole body-so-far buffer — it only ever
        /// grows by appends, so `position` stays a valid offset into it.
        mutating func advance(_ bytes: [UInt8], maxBodyBytes: Int) -> Decision {
            var i = position
            while true {
                // The cap at entry: a stream that met it earlier (or meets
                // it right here) fails even if its framing then goes wrong
                // or it never terminates.
                if body.count >= maxBodyBytes {
                    position = i
                    return .exceedsCap
                }

                switch phase {
                case .size:
                    guard let line = ChunkedBody.sizeLine(bytes, at: i) else {
                        position = i
                        return .reading          // the line has not arrived yet
                    }
                    guard case let .ok(size, dataStart) = line else {
                        position = i
                        return .malformed
                    }
                    i = dataStart
                    if size == 0 {
                        phase = .trailers
                        continue
                    }
                    remaining = size
                    phase = .data
                    continue

                case .data:
                    let take = min(remaining, bytes.count - i)
                    body.append(contentsOf: bytes[i..<(i + take)])
                    i += take
                    remaining -= take
                    if remaining > 0 {
                        // The chunk still owes data: no framing decision is
                        // possible until it arrives. Stay mid-chunk.
                        position = i
                        if body.count >= maxBodyBytes { return .exceedsCap }
                        return .reading
                    }
                    phase = .close
                    continue

                case .close:
                    // "CRLF not arrived" is exactly two cases: zero bytes,
                    // or the lone CR of one — position stays AT the data
                    // end in those (a re-read of a CR/LF pair is harmless).
                    // One byte PAST a verified LF is a real chunk boundary.
                    if bytes.count == i {
                        position = i
                        return .reading
                    }
                    if bytes[i] != 13 {
                        position = i
                        return .malformed        // chunk data not closed by a CR
                    }
                    if bytes.count == i + 1 {
                        position = i
                        return .reading          // a CR with its LF not arrived
                    }
                    guard bytes[i + 1] == 10 else {
                        position = i
                        return .malformed
                    }
                    i += 2
                    position = i                 // consumed: the next line follows
                    phase = .size
                    continue

                case .trailers:
                    // Trailer lines until the terminating empty CRLF.
                    guard let lineEnd = ChunkedBody.findCRLF(bytes, from: i) else {
                        position = i
                        return .reading
                    }
                    if lineEnd == i {
                        position = i + 2
                        return .complete(body)
                    }
                    i = lineEnd + 2
                }
            }
        }
    }
}
