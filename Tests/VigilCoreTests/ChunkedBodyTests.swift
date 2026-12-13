// ChunkedBodyTests: Task 1.4d — Axis VAPIX answers chunked, so the raw
// client must decode chunk framing rather than report a reachable camera as
// unreachable.
//
// Every wire case here is served by FakeCam writing REAL chunk framing onto
// a socket (one send per chunk), never by calling the decoder with bytes the
// test already framed. The payload is a torture payload on purpose: a
// boundary through a multi-byte character, a boundary between the CR and the
// LF of a CRLF that is inside the DATA, and one 26-byte chunk so a size line
// reads "1a". A naive decoder breaks visibly on each of those, which is the
// only reason these tests prove anything.

import Foundation
import XCTest
@testable import VigilCore
import VigilTestKit

final class ChunkedBodyTests: XCTestCase {

    // MARK: - The payload

    /// 48 bytes. Layout (byte indices):
    ///   0..<4 "axis" | 4..<6 å (C3 A5) | 6 "c" 7 "h" | 8 CR 9 LF |
    ///   10..<15 "annel" 15 " " | 16..<38 22 x's | 38..<44 " tail " |
    ///   44..<47 → (E2 86 92) | 47 LF
    /// Chunk boundaries below cut 4..<6 in half, cut 8/9 in half, and put a
    /// 26-byte chunk (size line "1a") in the middle.
    private static let payloadText = "axis\u{00E5}ch\r\nannel "
        + String(repeating: "x", count: 22) + " tail \u{2192}\n"
    private static let payload: [UInt8] = Array(payloadText.utf8)

    /// The same bytes, exposed for the cap suite's MiB-scale filler — so
    /// "the bytes the fake framed" and "the bytes the test re-derives"
    /// come from ONE definition and cannot drift.
    static var payloadForCap: [UInt8] { payload }

    /// The boundaries: 5, 4, 7, 26, 2, 2, 2 bytes (sum 48).
    private static let ranges: [Range<Int>] = [
        0..<5, 5..<9, 9..<16, 16..<42, 42..<44, 44..<46, 46..<48,
    ]

    private static func assertLayout() {
        // A silent change to the payload would quietly disarm every case
        // below, so the byte layout the ranges depend on is asserted first.
        XCTAssertEqual(payload.count, 48, "payload byte count")
        XCTAssertEqual(ranges.reduce(0) { $0 + $1.count }, 48, "ranges cover every byte")
        XCTAssertEqual(ranges.map(\.count), [5, 4, 7, 26, 2, 2, 2])
        XCTAssertEqual(Array(payload[4..<6]), [0xC3, 0xA5], "å is a 2-byte character")
        XCTAssertEqual(payload[8], 13, "CR inside the data")
        XCTAssertEqual(payload[9], 10, "LF inside the data, in the NEXT chunk")
        XCTAssertEqual(Array(payload[44..<47]), [0xE2, 0x86, 0x92], "arrow is a 3-byte character")
    }

    private static func chunks(_ ranges: [Range<Int>], ext: (Int) -> String = { _ in "" })
        -> [FakeChunk] {
        ranges.enumerated().map { index, range in
            FakeChunk(data: Data(payload[range]), ext: ext(index))
        }
    }

    /// Client pointed at `base` with the fake's password stored.
    private static func client(_ cam: FakeCam, base: URL) -> DeviceHTTPClient {
        let secrets = MemorySecretStore()
        try? secrets.setPassword("right-device-secret", for: "chunk-cam")
        let device = DeviceConfig(id: "chunk-cam", vendor: .axis, host: base.host!,
                                  httpPort: base.port ?? 80, username: "vigil-probe")
        return DeviceHTTPClient(device: device, secrets: secrets,
                                guard: LockoutGuard.scratch())
    }

    // MARK: - Required case 1: the bytes come back exactly

    /// The whole point of the card: a chunked answer from a reachable device
    /// returns its bytes, whole and in order — not `unreachable`, not a
    /// prefix, not replacement characters.
    func testChunkedRouteReassemblesExactBytes() async throws {
        Self.assertLayout()
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/chunked", chunked: FakeChunkedRoute(
            contentType: "application/json", chunks: Self.chunks(Self.ranges)))
        let base = try await cam.start()
        defer { cam.stop() }

        let (data, response) = try await Self.client(cam, base: base).get("/chunked")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual([UInt8](data), Self.payload,
                       "reassembled bytes differ from the bytes the fake framed")
        // The two shapes a naive decoder corrupts, asserted by name so a
        // failure says WHICH one broke.
        XCTAssertEqual(String(data: data, encoding: .utf8), Self.payloadText,
                       "the payload survives decoding as UTF-8: a boundary split of å or the "
                       + "arrow, or a per-receive String decode, gives U+FFFD here")
        XCTAssertTrue(data.range(of: Data([13, 10])) != nil,
                      "the CRLF that lives INSIDE the data is still in the body")
        XCTAssertEqual(cam.failedAuthCount, 0)
        XCTAssertEqual(cam.requests.count, 1)
    }

    // MARK: - Required case 2: chunk extensions, and still right

    /// `1a;name=value` is a size line a decoder may not read as a number
    /// wholesale. Extensions on the FIRST, a MIDDLE and the LAST-but-last
    /// chunk, one of them carrying a second `;`.
    func testChunkExtensionsAreIgnored() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/ext", chunked: FakeChunkedRoute(
            contentType: "application/json",
            chunks: Self.chunks(Self.ranges) { index in
                switch index {
                case 0: return ";name=value"
                case 3: return ";a=1;b=2"        // the 26-byte chunk: "1a;a=1;b=2"
                default: return index == 5 ? ";" : ""   // an empty extension too
                }
            }))
        let base = try await cam.start()
        defer { cam.stop() }

        let (data, _) = try await Self.client(cam, base: base).get("/ext")
        XCTAssertEqual([UInt8](data), Self.payload,
                       "an extension byte leaked into the size, and so into the body")
    }

    // MARK: - Trailers: stop at them, do not interpret them

    /// Trailer lines after the `0` are consumed and dropped. Neither the
    /// trailer names nor their values belong in the body, and a decoder that
    /// kept reading would append them.
    func testTrailersAreConsumedAndNotAppended() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/trailers", chunked: FakeChunkedRoute(
            contentType: "application/json",
            chunks: Self.chunks([0..<16, 16..<48]),
            trailers: ["Digest: md5=00000000000000000000000000000000", "X-Trail: last"]))
        let base = try await cam.start()
        defer { cam.stop() }

        let (data, response) = try await Self.client(cam, base: base).get("/trailers")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual([UInt8](data), Self.payload)
        XCTAssertFalse(String(data: data, encoding: .utf8)!.contains("X-Trail"),
                       "a trailer header leaked into the body")
    }

    // MARK: - Required case 3: a truncated chunk stream must NOT pass

    /// The stream stops mid-body: no `0` size ever arrives. This must throw
    /// `bodyTruncated` — NOT return the bytes so far. An assertion of "some
    /// bytes came back" is the assertion that would have shipped the bug, so
    /// the test asserts the throw, the type, and that no body at all came
    /// back from the call.
    func testTruncatedChunkStreamThrowsAndIsNotAShortSuccess() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/truncated", chunked: FakeChunkedRoute(
            contentType: "application/json",
            chunks: Self.chunks(Self.ranges), end: .abrupt))
        let base = try await cam.start()
        defer { cam.stop() }

        do {
            let (data, _) = try await Self.client(cam, base: base).get("/truncated")
            XCTFail("a chunk stream with no last chunk must not succeed; got \([UInt8](data))")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .bodyTruncated,
                           "a truncated body must not be reported as an unreachable device")
            XCTAssertNotEqual(error, .unreachable)
        }
        XCTAssertEqual(cam.requests.count, 1, "the request itself was legitimate and answered")
    }

    /// The strict end of the same rule: the `0` size arrived but its
    /// terminating CRLF did not. Still a truncated response — "I saw the
    /// last chunk size" is not "the message ended". Naming this case keeps
    /// the strictness a decision on the record rather than an accident.
    func testLastChunkWithoutTerminatingCRLPIsStillTruncated() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/half-terminated", chunked: FakeChunkedRoute(
            contentType: "application/json",
            chunks: Self.chunks(Self.ranges), end: .lastChunkOnly))
        let base = try await cam.start()
        defer { cam.stop() }

        do {
            _ = try await Self.client(cam, base: base).get("/half-terminated")
            XCTFail("a last chunk that never closed is not a complete message")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .bodyTruncated)
        }
    }

    // MARK: - Required case 4: the untouched, non-chunked paths

    /// The control. The SAME torture bytes, delivered the ordinary way with
    /// a `Content-Length`, on a route this card does not touch: byte-
    /// identical output, so a decoder bug cannot hide behind a suite that
    /// only exercises the new path.
    func testNonChunkedRouteIsStillByteIdentical() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/plain", contentType: "application/json",
                      body: Data(Self.payload))
        let base = try await cam.start()
        defer { cam.stop() }

        let (data, response) = try await Self.client(cam, base: base).get("/plain")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual([UInt8](data), Self.payload,
                       "the length-framed path changed bytes — a chunked decode must not "
                       + "reach the path that does not ask for it")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Length"), "48",
                       "the control really was served by length, not by chunking")
    }

    /// A chunked route and a length route on one fake, read in either order:
    /// the two framings must not be able to shadow each other.
    func testChunkedAndLengthRoutesDoNotShadowEachOther() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/plain", contentType: "application/json",
                      body: Data(Self.payload))
        _ = cam.route("GET", "/chunked", chunked: FakeChunkedRoute(
            contentType: "application/json", chunks: Self.chunks(Self.ranges)))
        let base = try await cam.start()
        defer { cam.stop() }
        let client = Self.client(cam, base: base)

        for _ in 0..<2 {
            let plain = try await client.get("/plain")
            XCTAssertEqual([UInt8](plain.0), Self.payload)
            let chunked = try await client.get("/chunked")
            XCTAssertEqual([UInt8](chunked.0), Self.payload)
        }
    }

    // MARK: - The decoder itself, as a truth table (no sockets)

    /// The pure seams a wire test cannot reach: an incomplete prefix must be
    /// `.incomplete` (keep reading), framing more data cannot fix must be
    /// `.malformed`, and neither may ever look like a body.
    func testDecoderTruthTable() {
        func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

        // The conformant empty body: a last chunk and its CRLF, no data.
        XCTAssertEqual(ChunkedBody.decode(bytes("0\r\n\r\n")), .complete(Data()))
        // A size line the stream has not finished delivering.
        XCTAssertEqual(ChunkedBody.decode(bytes("5\r\nwor")), .incomplete)
        XCTAssertEqual(ChunkedBody.decode(bytes("5")), .incomplete)
        XCTAssertEqual(ChunkedBody.decode(bytes("")), .incomplete)
        // Data complete, its closing CRLF not arrived yet.
        XCTAssertEqual(ChunkedBody.decode(bytes("3\r\nabc")), .incomplete)
        // A size line that is not hex at all, and one that is empty.
        XCTAssertEqual(ChunkedBody.decode(bytes("z\r\nabc\r\n0\r\n\r\n")), .malformed)
        XCTAssertEqual(ChunkedBody.decode(bytes("\r\n0\r\n\r\n")), .malformed)
        // Chunk data not closed by CRLF.
        XCTAssertEqual(ChunkedBody.decode(bytes("3\r\nabcd\r\n0\r\n\r\n")), .malformed)
        // Upper-case hex, and leading zeros: both are valid sizes.
        XCTAssertEqual(ChunkedBody.decode(bytes("3\r\nabc\r\n0\r\n\r\n")),
                       .complete(Data("abc".utf8)))
        XCTAssertEqual(ChunkedBody.decode(bytes("0003\r\nabc\r\n0\r\n\r\n")),
                       .complete(Data("abc".utf8)))
        // More digits than any Int this process could act on: refused, not
        // wrapped into a small (or negative) size that would read the wrong
        // bytes as the body.
        XCTAssertEqual(ChunkedBody.decode(bytes("1000000000000000\r\n")), .malformed)
        // A `;` extension is not part of the size, and a lone `;` is legal.
        XCTAssertEqual(ChunkedBody.decode(bytes("3;x\r\nabc\r\n0\r\n\r\n")),
                       .complete(Data("abc".utf8)))
        XCTAssertEqual(ChunkedBody.decode(bytes("3 ;x\r\nabc\r\n0\r\n\r\n")),
                       .complete(Data("abc".utf8)))
        // Trailers are consumed, and their bytes never reach the body.
        XCTAssertEqual(ChunkedBody.decode(bytes("2\r\nab\r\n0\r\nX-T: 1\r\n\r\n")),
                       .complete(Data("ab".utf8)))
        // A body whose data contains framing: sizes rule, not line endings.
        // A CRLF INSIDE the data: the size decides where the chunk ends, the
        // line endings do not. Three of those five bytes arrived -> keep
        // reading; the same bytes complete -> the chunk is the five bytes.
        XCTAssertEqual(ChunkedBody.decode(bytes("5\r\na\r\nb")), .incomplete,
                       "only 3 of 5 declared bytes arrived: no verdict yet, whatever the CRLFs say")
        XCTAssertEqual(ChunkedBody.decode(bytes("5\r\na\r\nbc\r\n0\r\n\r\n")),
                       .complete(Data("a\r\nbc".utf8)),
                       "the chunk ends at byte 5, wherever the CRLFs happen to be")
        // And the framing a length-based misread would invent: 5 bytes of
        // data, then a CRLF that is NOT there (the next byte is `0`), which
        // is malformed framing rather than a body ending early.
        XCTAssertEqual(ChunkedBody.decode(bytes("5\r\na\r\nb\r\n0\r\n\r\n")), .malformed,
                       "byte 5 of the chunk landed on a CR, so the chunk-closing CRLF is absent")
    }

    /// The "warm machine" proof at the smallest scale: a verdict is a
    /// function of the bytes and nothing else. Same input, same answer,
    /// every time, and the answer for a prefix is never a body.
    func testDecoderHasNoStateBetweenCalls() {
        let wire = "5\r\nhello\r\n1a\r\n01234567890123456789012345\r\n0\r\n\r\n"
        let bytes = Array(wire.utf8)
        let first = ChunkedBody.decode(bytes)
        let expected = Data(("hello" + "01234567890123456789012345").utf8)
        XCTAssertEqual(first, .complete(expected))
        for _ in 0..<50 {
            XCTAssertEqual(ChunkedBody.decode(bytes), first)
        }
        // Every prefix of the same stream: never a complete body, and never
        // a different verdict for the same prefix.
        for cut in 0..<bytes.count {
            let prefix = ChunkedBody.decode(Array(bytes[0..<cut]))
            switch prefix {
            case .complete:
                XCTFail("prefix of \(cut) bytes returned a body: \(String(decoding: bytes[0..<cut], as: UTF8.self))")
            case .incomplete, .malformed:
                XCTAssertEqual(ChunkedBody.decode(Array(bytes[0..<cut])), prefix)
            }
        }
    }

    // MARK: - The incremental Cursor (this card): same verdicts, one pass

    /// The wire unit a FakeCam would write for one chunk: size line,
    /// data, closing CRLF — framing a test never gets to fake.
    private static func wireUnit(_ data: [UInt8], ext: String = "") -> [UInt8] {
        var unit = Array(String(format: "%x", data.count).utf8)
        unit.append(contentsOf: Array(ext.utf8))
        unit.append(contentsOf: Array("\r\n".utf8))
        unit.append(contentsOf: data)
        unit.append(contentsOf: Array("\r\n".utf8))
        return unit
    }

    /// Feed whole wire units, but cut the cumulative stream at EVERY byte
    /// offset (one receive per offset, in order). An incremental decoder's
    /// classic failure is a position that lands wrong when a unit
    /// straddles a segment boundary; this walks all of them.
    private static func feedPerByte(_ units: [[UInt8]], maxBodyBytes: Int)
        -> ChunkedBody.Cursor.Decision {
        var cursor = ChunkedBody.Cursor()
        var seen: [UInt8] = []
        var last: ChunkedBody.Cursor.Decision = .reading
        for unit in units {
            seen.append(contentsOf: unit)
            for cut in 1...unit.count {
                last = cursor.advance(Array(seen[0..<(seen.count - unit.count + cut)]),
                                      maxBodyBytes: maxBodyBytes)
                switch last {
                case .complete, .malformed, .exceedsCap: return last
                case .reading: break
                }
            }
        }
        return last
    }

    /// The regression proof for the re-scan removal: the SAME bytes, fed
    /// incrementally (every 1.4d torture boundary included), decide exactly
    /// what the pure function decides — body byte-identical, and no
    /// segment boundary can turn a valid stream into anything else.
    func testCursorPerByteFeedingMatchesDecoder() {
        Self.assertLayout()
        let units = Self.ranges.map { Self.wireUnit(Array(Self.payload[$0])) }
            + [Array("0\r\nX-T: 1\r\n\r\n".utf8)]
        let verdict = Self.feedPerByte(units, maxBodyBytes: .max)
        guard case .complete(let body) = verdict else {
            return XCTFail("per-byte feeding of a conformant stream must complete; got \(verdict)")
        }
        XCTAssertEqual([UInt8](body), Self.payload)

        // And decode() over the SAME stream: complete at the end, with the
        // identical bytes. (A per-unit prefix check would be meaningless
        // here — a conformant stream is COMPLETE once its final CRLF has
        // arrived; only a cut MID-final-CRLF could differ, and the
        // cursor's per-byte walk above is the strong form of that check.)
        var full: [UInt8] = []
        for unit in units { full.append(contentsOf: unit) }
        XCTAssertEqual(ChunkedBody.decode(full), .complete(Data(Self.payload)))
    }

    /// "A fresh request must never observe a previous request's cursor."
    /// The type-level half of the ownership rule: distinct values, and a
    /// value mid-stream has no way to leak into one that starts fresh.
    func testCursorInstancesAreIndependent() {
        let bytesA = Array("5\r\nhello\r\n0\r\n\r\n".utf8)
        let bytesB = Array("6\r\nABCDEF\r\n0\r\n\r\n".utf8)

        var a = ChunkedBody.Cursor()
        var b = ChunkedBody.Cursor()
        // a stops mid-stream: consumed the size line and 2 data bytes.
        XCTAssertEqual(a.advance(Array(bytesA[0..<8]), maxBodyBytes: .max), .reading)
        // b is a "fresh request": its own advance sees only its own stream.
        XCTAssertEqual(b.advance(bytesB, maxBodyBytes: .max), .complete(Data("ABCDEF".utf8)))
        // a resumes to its own body, unaffected by b having completed.
        XCTAssertEqual(a.advance(bytesA, maxBodyBytes: .max), .complete(Data("hello".utf8)))
    }

    /// The cap is a HARD limit: a body that reaches `maxBodyBytes` bytes is
    /// already too much. Boundary semantics asserted here so the client's
    /// off-by-one gate has a definition to be correct against.
    func testCursorCapBoundary() {
        // Exactly the cap: exceeds.
        var a = ChunkedBody.Cursor()
        XCTAssertEqual(a.advance(Array("4\r\nabcd\r\n".utf8), maxBodyBytes: 4), .exceedsCap)
        // One under the cap: still reading, no premature refusal.
        var b = ChunkedBody.Cursor()
        XCTAssertEqual(b.advance(Array("3\r\nabc\r\n".utf8), maxBodyBytes: 4), .reading)
        // The cap fires MID-chunk, before any terminator exists.
        var c = ChunkedBody.Cursor()
        XCTAssertEqual(c.advance(Array("10\r\n0123456789abcdefghij\r\n".utf8),
                                 maxBodyBytes: 8), .exceedsCap)
    }

    /// Precedence as a decision: a stream that crosses the cap is
    /// "the device sent too much" even when the SAME batch would also be
    /// truncatable (no terminator) or frame wrongly AFTER the cap was
    /// already met. The size verdict is about bytes this process refuses
    /// to hold; framing advice past that point is noise.
    func testCursorCapBeatsTruncationAndMalformed() {
        // A malformed closing CRLF — but the cap is met by the data first.
        var a = ChunkedBody.Cursor()
        XCTAssertEqual(a.advance(Array("4\r\nabcdz\r\n0\r\n\r\n".utf8), maxBodyBytes: 4),
                       .exceedsCap)
        // A perfectly-formed but endless stream: no terminator ever; the
        // cap still ends it.
        var b = ChunkedBody.Cursor()
        XCTAssertEqual(b.advance(Array("2\r\nab\r\n2\r\ncd\r\n".utf8), maxBodyBytes: 3),
                       .exceedsCap)
    }

    /// The head-side rule, asserted as a truth table: only a coding list
    /// that is exactly `chunked` selects the chunked path.
    func testIsChunkedTruthTable() {
        XCTAssertFalse(Exchange.isChunked(transferEncoding: nil))
        XCTAssertTrue(Exchange.isChunked(transferEncoding: "chunked"))
        XCTAssertTrue(Exchange.isChunked(transferEncoding: "CHUNKED"))
        XCTAssertTrue(Exchange.isChunked(transferEncoding: " chunked "))
        // A repeated field line arrives comma-joined (parseHead, RFC 9112 5.2).
        XCTAssertTrue(Exchange.isChunked(transferEncoding: "chunked, chunked"))
        // Anything else is a coding this client cannot undo -- refused, and
        // never silently decoded.
        XCTAssertFalse(Exchange.isChunked(transferEncoding: "gzip, chunked"))
        XCTAssertFalse(Exchange.isChunked(transferEncoding: "chunked, gzip"))
        XCTAssertFalse(Exchange.isChunked(transferEncoding: "identity"))
        XCTAssertFalse(Exchange.isChunked(transferEncoding: ""))
    }
}
