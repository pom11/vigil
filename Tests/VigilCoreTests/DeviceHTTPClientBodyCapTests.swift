// DeviceHTTPClientBodyCapTests: the body budget (DeviceError.bodyTooLarge)
// and the incremental chunked Cursor, on the WIRE.
//
// Two regimes, deliberately:
//   * the real 8 MiB constant, proven at its boundary with a real
//     8 MiB chunked body (one request refused AT the cap, one succeeds
//     7 bytes under it) — the off-by-one here is the bug this card is
//     about, and only the production constant can catch it;
//   * a small injected budget, via Exchange.testingBodyBudget, for the
//     mid-chunk and malformed-precedence cases, which are byte-layout
//     questions and not size questions.
// Every guard here is LockoutGuard.scratch(): no case may resolve the
// operator's real state path, not even one that cannot reach it.

import Foundation
import Network
import XCTest
@testable import VigilCore
import VigilTestKit

final class DeviceHTTPClientBodyCapTests: XCTestCase {

    // MARK: - Fixtures

    /// 1 KiB of the 1.4d torture payload's shape — repeated to the MiB
    /// scale from the class's own payload so the bytes are never copied.
    private static func filler(_ count: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        while out.count < count {
            out.append(contentsOf: ChunkedBodyTests.payloadForCap)
            out.append(0x20)
        }
        return Array(out[0..<count])
    }

    /// FakeChunks carving a body of exactly `decodedBytes` bytes into
    /// `chunkSize` pieces. FakeCam frames each as its own wire unit, so
    /// 8 MiB arrives as a real ~1024-segment chunk stream, not one send.
    private static func chunkedList(decodedBytes: Int, chunkSize: Int = 8192) -> [FakeChunk] {
        let filler = filler(decodedBytes)
        var chunks: [FakeChunk] = []
        var start = 0
        while start < decodedBytes {
            let end = min(start + chunkSize, decodedBytes)
            chunks.append(FakeChunk(data: Data(filler[start..<end])))
            start = end
        }
        return chunks
    }

    /// The head line of a scripted response.
    private static func head(_ headers: [String]) -> Data {
        Data(("HTTP/1.1 200 OK\r\n" + headers.joined(separator: "\r\n")
              + "\r\n\r\n").utf8)
    }

    // MARK: - The REAL cap: 8 MiB, at its boundary

    /// A conformant chunked stream of exactly 8 MiB of decoded bytes is
    /// refused AT the cap — mid-stream, before the terminator matters.
    func testRealCap_chunkedExactlyAtCapThrowsBodyTooLarge() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/exactly-cap", chunked: FakeChunkedRoute(
            contentType: "application/octet-stream",
            chunks: Self.chunkedList(decodedBytes: DeviceHTTPClient.maxBodyBytes)))
        let base = try await cam.start()
        defer { cam.stop() }

        do {
            let (data, _) = try await Self.client(base: base).get("/exactly-cap")
            XCTFail("a body of exactly the cap is the cap met, and the met cap is exceeded; got \(data.count) bytes")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .bodyTooLarge,
                           "the size verdict is its own — never .bodyTruncated for a stream that simply got big")
        }
    }

    /// The off-by-one gate: the SAME stream 7 bytes under the cap
    /// succeeds, whole. If the boundary check ever shifts left, this is
    /// the case that goes red with a still-green suite everywhere else.
    func testRealCap_chunkedJustUnderCapStillSucceeds() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        let size = DeviceHTTPClient.maxBodyBytes - 7
        _ = cam.route("GET", "/under-cap", chunked: FakeChunkedRoute(
            contentType: "application/octet-stream",
            chunks: Self.chunkedList(decodedBytes: size)))
        let base = try await cam.start()
        defer { cam.stop() }

        let (data, response) = try await Self.client(base: base).get("/under-cap")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(data.count, size, "the body just under the cap must arrive COMPLETE, not short")
        XCTAssertEqual([UInt8](data), Self.filler(size))
    }

    // MARK: - The small-budget seam: mid-chunk and precedence

    /// The chunked budget fires MID-CHUNK, at the first decoded byte that
    /// meets it — no terminator is awaited, none is needed.
    func testBudget_crossingMidChunkFailsBeforeTerminator() async throws {
        let raw = RawHTTPListener()
        // Two 4-byte chunks under a 6-byte budget: the SECOND chunk
        // crosses (4 -> 8 >= 6); the stream would be perfectly conformant
        // if it were ever allowed to finish.
        raw.script("GET /mid", [
            Self.head(["Transfer-Encoding: chunked"]),
            Data("4\r\nabcd\r\n".utf8),
            Data("4\r\nefgh\r\n".utf8),
            Data("0\r\n\r\n".utf8),
        ])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let error = try await Self.runExchange(port: port, target: "/mid", budget: 6)
        XCTAssertEqual(error, .bodyTooLarge)
    }

    /// A budget met BEFORE bad framing beats the framing verdict: the
    /// second chunk here is malformed (data not closed by CRLF), but the
    /// first chunk's 4 bytes + the second's 4 already meet the 6-byte
    /// budget — size is decided first, and stays decided.
    func testBudget_meetingBudgetBeatsLaterMalformedFraming() async throws {
        let raw = RawHTTPListener()
        raw.script("GET /size-first", [
            Self.head(["Transfer-Encoding: chunked"]),
            Data("4\r\nabcd\r\n".utf8),
            Data("4\r\nefghZZ\r\n".utf8),        // malformed close, after the cap is met
        ])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let error = try await Self.runExchange(port: port, target: "/size-first", budget: 6)
        XCTAssertEqual(error, .bodyTooLarge,
                       "a stream that met the budget never gets to report framing")
    }

    /// The length framing, small-budget regime, in both directions:
    /// a promise AT the budget is refused UNREAD (the scripted answer
    /// contains no body bytes at all), and delivered bytes meeting it
    /// fail at once.
    func testBudget_lengthPromiseAtBudgetRefusedUnread() async throws {
        let raw = RawHTTPListener()
        raw.script("GET /promise", [
            Self.head(["Content-Length: 6"]),   // promises the budget; NO body scripted
        ])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let error = try await Self.runExchange(port: port, target: "/promise", budget: 6)
        XCTAssertEqual(error, .bodyTooLarge,
                       "a Content-Length that promises the budget is the decision already made")
    }

    /// The same framing one byte under: succeeds complete. (The promise
    /// check is `>=`; a 5-byte promise under a 6-byte budget is business
    /// as usual — proving the check is a ceiling, not a hair trigger.)
    func testBudget_lengthJustUnderSucceeds() async throws {
        let raw = RawHTTPListener()
        raw.script("GET /fit", [
            Self.head(["Content-Length: 5"]),
            Data("hello".utf8),
        ])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let error = try await Self.runExchange(port: port, target: "/fit", budget: 6)
        XCTAssertNil(error)
    }

    /// "A fresh request must never observe a previous request's cursor":
    /// two Exchanges against ONE listener, the first refused mid-chunk by
    /// its own budget, the second — its own fresh Exchange, fresh budget,
    /// fresh cursor — must be a clean success, not a continuation.
    func testFreshExchangeNeverSeesThePreviousCursor() async throws {
        let raw = RawHTTPListener()
        raw.script("GET /gone-big", [
            Self.head(["Transfer-Encoding: chunked"]),
            Data("6\r\nabcdef\r\n".utf8),       // 6 bytes: meets budget 4, refused
            Data("0\r\n\r\n".utf8),
        ])
        raw.script("GET /still-small", [
            Self.head(["Transfer-Encoding: chunked"]),
            Data("3\r\nxyz\r\n0\r\n\r\n".utf8),  // its own short, clean answer
        ])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let big = try await Self.runExchange(port: port, target: "/gone-big", budget: 4)
        XCTAssertEqual(big, .bodyTooLarge)

        let (data, status) = try await Self.runExchangeOK(port: port, target: "/still-small", budget: 4)
        XCTAssertEqual(status.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), "xyz",
                       "the second request decoded bytes the FIRST request had consumed")
    }

    // MARK: - Driving an Exchange directly (internal seam, not a mock)

    /// Runs one real Exchange — a real NWConnection to the scripted
    /// listener — with the given small budget. Returns the DeviceError it
    /// failed with, or nil on success (body then unchecked).
    private static func runExchange(port: Int, target: String, budget: Int)
        async throws -> DeviceError? {
        do {
            _ = try await runExchangeOK(port: port, target: target, budget: budget)
            return nil
        } catch let error as DeviceError {
            return error
        }
    }

    private static func runExchangeOK(port: Int, target: String, budget: Int)
        async throws -> (Data, HTTPURLResponse) {
        let url = URL(string: "http://127.0.0.1:\(port)\(target)")!
        let exchange = Exchange(url: url, expectedPin: nil)
        exchange.testingBodyBudget(budget)
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
            let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!,
                                          using: .tcp)
            exchange.queue.async {
                exchange.attach(cont)
                exchange.begin(connection, url: url, target: target,
                               authorization: nil)
            }
        }
    }

    /// The production client, as every other suite shapes it.
    private static func client(base: URL) -> DeviceHTTPClient {
        let secrets = MemorySecretStore()
        try? secrets.setPassword("right-device-secret", for: "cap-cam")
        let device = DeviceConfig(id: "cap-cam", vendor: .axis, host: base.host!,
                                  httpPort: base.port ?? 80, username: "vigil-probe")
        return DeviceHTTPClient(device: device, secrets: secrets,
                                guard: LockoutGuard.scratch())
    }
}
