// FakeCam acceptance tests (plan Task 0.3). Deliberately raw: a bare BSD
// socket in, raw HTTP/1.1 out, parsed by hand. That keeps the test honest --
// URLSession would rewrite or hide the very headers (401 +
// WWW-Authenticate) these tests assert on.

import Foundation
import XCTest
@testable import VigilTestKit

final class FakeCamTests: XCTestCase {

    func testUnauthenticatedGets401WithChallenge() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        let url = try await cam.start()
        defer { cam.stop() }

        let response = try rawExchange(port: url.port!, requestLine: "GET /hello HTTP/1.1")
        let lines = response.components(separatedBy: "\r\n")
        XCTAssertEqual(lines.first, "HTTP/1.1 401 Unauthorized")

        let challenge = try challengeOf(response)
        XCTAssertTrue(challenge.hasPrefix("Digest "), challenge)
        XCTAssertTrue(challenge.contains("realm="), challenge)
        XCTAssertTrue(challenge.contains("nonce="), challenge)
        XCTAssertTrue(challenge.contains("qop=\"auth\""), challenge)
        XCTAssertTrue(challenge.contains("algorithm=MD5"), challenge)
        // The bare handshake is not a wrong-credential attempt.
        XCTAssertEqual(cam.failedAuthCount, 0)
        XCTAssertEqual(cam.requests.count, 0)
    }

    func testCorrectDigestGets200() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        cam.route("GET", "/hello", contentType: "application/json",
                  body: Data(#"{"ok":true}"#.utf8))
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)

        // 1) Unauthenticated GET to collect the server's realm + nonce.
        let challenge = try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))

        // 2) Hand-build the Authorization header from the challenge.
        let header = try authorizationHeader(challenge: challenge, method: "GET",
                                             uri: "/hello", username: "admin", pw: "s3cret")
        let response = try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                                       extraHeaders: ["Authorization": header])
        let lines = response.components(separatedBy: "\r\n")
        XCTAssertEqual(lines.first, "HTTP/1.1 200 OK")
        let contentLength = try XCTUnwrap(
            Int((headerValue(lines, "content-length") ?? "").trimmingCharacters(in: .whitespaces)))
        let separator = Data("\r\n\r\n".utf8)
        let bodyStart = try XCTUnwrap(firstRange(of: separator, in: Data(response.utf8))).upperBound
        let bodyBytes = Array(Data(response.utf8)[bodyStart...]).prefix(contentLength)
        let body = String(decoding: Data(bodyBytes), as: UTF8.self)
        XCTAssertEqual(body, #"{"ok":true}"#)

        // A correct Digest client (challenge + one retry) leaves the
        // lockout counter untouched -- the invariant the guard leans on.
        XCTAssertEqual(cam.failedAuthCount, 0)
        XCTAssertEqual(cam.requests.count, 1)
        let recorded = try XCTUnwrap(cam.requests.first)
        XCTAssertEqual(recorded.method, "GET")
        XCTAssertEqual(recorded.path, "/hello")
    }

    func testWrongPasswordIncrementsFailedAuthCount() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)
        XCTAssertEqual(cam.failedAuthCount, 0)

        let challenge = try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))
        let header = try authorizationHeader(challenge: challenge, method: "GET",
                                             uri: "/hello", username: "admin",
                                             pw: "not-the-secret")
        let response = try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                                       extraHeaders: ["Authorization": header])
        XCTAssertEqual(response.components(separatedBy: "\r\n").first,
                       "HTTP/1.1 401 Unauthorized")
        XCTAssertEqual(cam.failedAuthCount, 1)
    }

    // MARK: - Strictness (Task 0.3c): the fake rejects what a real device rejects

    /// A header signed for `/hello` but sent on a request for `/other` is
    /// self-consistent -- only a server that compares `uri=` against the
    /// actual request target catches it. A real device rejects; so must
    /// the oracle.
    func testWrongUriIsAFailedAuthAttempt() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        cam.route("GET", "/hello", contentType: "application/json",
                  body: Data(#"{"ok":true}"#.utf8))
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)

        let challenge = try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))
        let header = try authorizationHeader(challenge: challenge, method: "GET",
                                             uri: "/hello", username: "admin",
                                             pw: "s3cret")
        let response = try rawExchange(port: port, requestLine: "GET /other HTTP/1.1",
                                       extraHeaders: ["Authorization": header])
        XCTAssertEqual(response.components(separatedBy: "\r\n").first,
                       "HTTP/1.1 401 Unauthorized")
        XCTAssertEqual(cam.failedAuthCount, 1)
        XCTAssertEqual(cam.requests.count, 0)
    }

    /// A nonce FakeCam never issued must fail like a wrong password does,
    /// not pass because the digest happens to be self-consistent.
    func testUnknownNonceIsAFailedAuthAttempt() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        cam.route("GET", "/hello", contentType: "application/json",
                  body: Data(#"{"ok":true}"#.utf8))
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)

        _ = try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))

        // Hand-build a header around a fabricated nonce -- all other
        // fields, and the digest over them, are otherwise correct.
        let fabricated = "f017deadbeef017deadbeef017de"
        let responseValue = digestResponse(algorithm: .md5,
                                           username: "admin", realm: FakeCam.realm,
                                           secret: "s3cret",
                                           method: "GET", uri: "/hello",
                                           nonce: fabricated, nc: "00000001",
                                           cnonce: "testcnonce", qop: "auth")
        let header = "Digest username=\"admin\", realm=\"\(FakeCam.realm)\", "
            + "nonce=\"\(fabricated)\", uri=\"/hello\", qop=auth, nc=00000001, "
            + "cnonce=\"testcnonce\", response=\"\(responseValue)\""
        let response = try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                                       extraHeaders: ["Authorization": header])
        XCTAssertEqual(response.components(separatedBy: "\r\n").first,
                       "HTTP/1.1 401 Unauthorized")
        XCTAssertEqual(cam.failedAuthCount, 1)
        XCTAssertEqual(cam.requests.count, 0)
    }

    /// The Task 1.4 client path end-to-end against the fake:
    /// `expireCurrentNonce()` makes the next challenge carry
    /// `stale="true"`, and the one retry that answers that challenge
    /// succeeds.
    func testStaleNoncePath() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        cam.route("GET", "/hello", contentType: "text/plain", body: Data("pong".utf8))
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)

        // 1) Collect a challenge, then expire its nonce via the hook.
        let challenge1 = try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))
        cam.expireCurrentNonce()

        // 2) Re-answer with the expired nonce: refused as a failed
        //    attempt, and the fresh challenge carries stale="true".
        let header1 = try authorizationHeader(challenge: challenge1, method: "GET",
                                              uri: "/hello", username: "admin",
                                              pw: "s3cret")
        let response2 = try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                                        extraHeaders: ["Authorization": header1])
        XCTAssertEqual(response2.components(separatedBy: "\r\n").first,
                       "HTTP/1.1 401 Unauthorized")
        let challenge2 = try challengeOf(response2)
        XCTAssertTrue(challenge2.contains("stale=\"true\""), challenge2)

        // 3) The single retry with the fresh nonce authenticates.
        let header2 = try authorizationHeader(challenge: challenge2, method: "GET",
                                              uri: "/hello", username: "admin",
                                              pw: "s3cret")
        let response3 = try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                                        extraHeaders: ["Authorization": header2])
        XCTAssertEqual(response3.components(separatedBy: "\r\n").first,
                       "HTTP/1.1 200 OK")
        // Only the expired-nonce attempt hit the lockout counter.
        XCTAssertEqual(cam.failedAuthCount, 1)
        XCTAssertEqual(cam.requests.count, 1)
    }

    // MARK: - start()/stop() exactly-once (Task 0.3c)

    /// Regression for the double-resume crash: the listener keeps
    /// reporting state after `.ready`, so `start()` funnels every state
    /// through `StartOnce`. This drives the gate directly -- first resume
    /// wins, the second is dropped; without the gate, the second resume
    /// here aborts the test process.
    func testStartOnceDropsEveryResumeAfterTheFirst() async throws {
        let value: String = try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<String, Error>) in
            let once = StartOnce<String>()
            XCTAssertTrue(once.resume(cont, with: .success("first")))
            XCTAssertFalse(once.resume(cont, with: .failure(FakeCamError.alreadyStarted)))
        }
        XCTAssertEqual(value, "first")
    }

    /// Regression for the hang: `stop()` before `.ready` used to clear
    /// `self.listener`, and the then-blocked identity guard left the
    /// pending `start()` unresolved forever. Whoever wins the race,
    /// `start()` must return or throw -- never hang.
    func testStopDuringStartNeverHangs() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        async let started = cam.start()
        cam.stop()
        do {
            _ = try await started      // .ready won: a URL
        } catch is FakeCamError {
            // stop() won: resolved with an error, as documented.
        }
        cam.stop()   // idempotent, in case start() won
    }

    /// The RFC 7616 §3.9.1 published vectors -- a request the RFC itself
    /// spells out, with the two `response` values quoted from the RFC, not
    /// produced by this code. These two literals are the only expected
    /// values in this file anchored to the outside world: a formula that
    /// drops or reorders any field (this file once omitted `qop`) fails
    /// here even while every other test in this suite stays green.
    /// All parameters are the RFC's public example values: user Mufasa,
    /// realm "http-auth@example.org", secret "Circle of Life",
    /// GET /dir/index.html, nc 00000001, qop auth, the nonce/cnonce below.
    func testRFC7616Section391PublishedResponses() {
        let vector: (FakeDigestAlgorithm) -> String = { algo in
            digestResponse(algorithm: algo,
                           username: "Mufasa", realm: "http-auth@example.org",
                           secret: "Circle of Life",
                           method: "GET", uri: "/dir/index.html",
                           nonce: "7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v",
                           nc: "00000001",
                           cnonce: "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ",
                           qop: "auth")
        }
        XCTAssertEqual(vector(.md5), "8ca523f5e9506fed4657c9700eebdbec")
        XCTAssertEqual(vector(.sha256),
                       "753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1")
    }

    // MARK: - One-shot atomicity (Task 1.4b item 5)

    /// Two CONCURRENT requests presenting the SAME valid Authorization
    /// (two separate connections, two Tasks, fired together): exactly one
    /// 200 and one 401, and the loser counts as a failed auth -- the
    /// one-shot nonce rule as a device would apply it. Sequential tests
    /// cannot express this; concurrency is the point.
    func testConcurrentSameNonceExactlyOneWinner() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        cam.route("GET", "/hello", contentType: "text/plain", body: Data("hi\n".utf8))
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)

        let challenge = try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))
        let auth = try authorizationHeader(challenge: challenge, method: "GET",
                                           uri: "/hello", username: "admin", pw: "s3cret")

        async let r1 = Task.detached { try? rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                                                        extraHeaders: ["Authorization": auth]) }.value
        async let r2 = Task.detached { try? rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                                                        extraHeaders: ["Authorization": auth]) }.value
        let statuses = [try? statusLineOf(await r1), try? statusLineOf(await r2)].compactMap { $0 }

        XCTAssertEqual(statuses.filter { $0 == 200 }.count, 1, "exactly one winner: \(statuses)")
        XCTAssertEqual(statuses.filter { $0 == 401 }.count, 1, "exactly one refused: \(statuses)")
        XCTAssertEqual(cam.failedAuthCount, 1, "the loser is a failed auth attempt")
        XCTAssertEqual(cam.requests.count, 1, "and exactly one request passed")
    }

    /// The discriminating unit: the CLAIM itself, driven from 16
    /// concurrent Tasks against a single issued nonce -- exactly one
    /// true. FakeCam serves connections on a serial queue, so the
    /// end-to-end path cannot interleave two serve() calls; this seam is
    /// where "check and removal are one lock section" is actually
    /// proven, and where the two-section mutation goes red (several
    /// winners).
    func testNonceClaimIsAtomicUnderConcurrency() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)

        let challenge = try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))
        let nonce = try XCTUnwrap(nonceOfChallenge(challenge))

        let claimed = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<16 {
                group.addTask { cam.consumeNonceIfIssued(nonce) }
            }
            var wins = 0
            for await won in group where won { wins += 1 }
            return wins
        }
        XCTAssertEqual(claimed, 1, "exactly one of 16 concurrent claims wins")
        XCTAssertFalse(cam.consumeNonceIfIssued(nonce), "spent stays spent")
    }

    /// Task 1.3's ordering, pinned end to end: a WRONG-password attempt
    /// on a still-valid nonce must not spend it -- the same nonce,
    /// answered correctly afterwards, still gets its 200.
    func testWrongPasswordDoesNotSpendValidNonce() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        cam.route("GET", "/hello", contentType: "text/plain", body: Data("hi\n".utf8))
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)

        let challenge = try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))
        let wrong = try authorizationHeader(challenge: challenge, method: "GET",
                                            uri: "/hello", username: "admin", pw: "nope")
        let wrongStatus = try statusLineOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                            extraHeaders: ["Authorization": wrong]))
        XCTAssertEqual(wrongStatus, 401)
        XCTAssertEqual(cam.failedAuthCount, 1)

        let right = try authorizationHeader(challenge: challenge, method: "GET",
                                            uri: "/hello", username: "admin", pw: "s3cret")
        let rightStatus = try statusLineOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                            extraHeaders: ["Authorization": right]))
        XCTAssertEqual(rightStatus, 200, "the wrong attempt must not have spent the nonce")
        XCTAssertEqual(cam.failedAuthCount, 1, "a correct answer is not a failed login")
    }

    /// Extracts the nonce parameter from a FakeCam challenge header.
    private func nonceOfChallenge(_ challenge: String) -> String? {
        guard let range = challenge.range(of: "nonce=\""),
              let end = challenge[range.upperBound...].firstIndex(of: "\"")
        else { return nil }
        return String(challenge[range.upperBound..<end])
    }

    private func statusLineOf(_ response: String?) throws -> Int {
        let head = try XCTUnwrap(response?.components(separatedBy: "\r\n").first)
        let parts = head.split(separator: " ", maxSplits: 2)
        return try XCTUnwrap(parts.count >= 2 ? Int(parts[1]) : nil)
    }
}

// MARK: - Wire helpers

private func rawExchange(port: Int, requestLine: String,
                         extraHeaders: [String: String] = [:]) throws -> String {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw PosixError(what: "socket", code: errno) }
    defer { close(fd) }

    var timeout = timeval(tv_sec: 3, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var nosigpipe: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(port)).bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connectResult = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connectResult == 0 else { throw PosixError(what: "connect", code: errno) }

    var request = requestLine + "\r\n"
    request += "Host: 127.0.0.1:\(port)\r\n"
    for (name, value) in extraHeaders {
        request += "\(name): \(value)\r\n"
    }
    request += "Connection: close\r\n\r\n"

    let bytes = [UInt8](request.utf8)
    var sent = 0
    while sent < bytes.count {
        let n = bytes[sent...].withUnsafeBytes { raw in
            send(fd, raw.baseAddress, raw.count, 0)
        }
        if n < 0, errno == EINTR { continue }
        guard n > 0 else { throw PosixError(what: "send", code: errno) }
        sent += n
    }

    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 8192)
    readLoop: while true {
        let n = recv(fd, &buffer, buffer.count, 0)
        switch n {
        case 0: break readLoop
        case ..<0:
            if errno == EINTR { continue readLoop }
            break readLoop      // timeout or peer reset: take what we have
        default:
            received.append(contentsOf: buffer[0..<n])
        }
    }
    return String(decoding: received, as: UTF8.self)
}

private func firstRange(of pattern: Data, in data: Data) -> Range<Data.Index>? {
    let haystack = [UInt8](data)
    let needle = [UInt8](pattern)
    guard haystack.count >= needle.count else { return nil }
    var i = 0
    while i + needle.count <= haystack.count {
        if Array(haystack[i..<(i + needle.count)]) == needle {
            return i..<(i + needle.count)
        }
        i += 1
    }
    return nil
}

private func headerValue(_ headerLines: [String], _ name: String) -> String? {
    headerLines.first { $0.lowercased().hasPrefix(name.lowercased() + ":") }?
        .dropFirst(name.count + 1)
        .trimmingCharacters(in: .whitespaces)
}

private func challengeOf(_ response: String) throws -> String {
    let lines = response.components(separatedBy: "\r\n")
    return try XCTUnwrap(
        headerValue(lines, "www-authenticate"),
        "no WWW-Authenticate header in:\n\(response)")
}

/// Parse the challenge, compute the digest with the server-side oracle,
/// hand-assemble the Authorization header.
private func authorizationHeader(challenge: String, method: String, uri: String,
                                 username: String, pw: String) throws -> String {
    let parsed = try parseDigestAuthorization(challenge)
    let serverRealm = try XCTUnwrap(parsed.realm)
    let serverNonce = try XCTUnwrap(parsed.nonce)
    let algo = FakeDigestAlgorithm(rawValue: parsed.algorithm ?? "MD5") ?? .md5
    let response = digestResponse(algorithm: algo,
                                  username: username, realm: serverRealm, secret: pw,
                                  method: method, uri: uri,
                                  nonce: serverNonce, nc: "00000001", cnonce: "testcnonce",
                                  qop: "auth")
    return "Digest username=\"\(username)\", realm=\"\(serverRealm)\", "
        + "nonce=\"\(serverNonce)\", uri=\"\(uri)\", qop=auth, nc=00000001, "
        + "cnonce=\"testcnonce\", response=\"\(response)\""
}

private struct PosixError: Error {
    let what: String
    let code: Int32
}
