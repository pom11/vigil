// DigestTests: VigilCore's client-side Digest (Task 1.3), pinned to the
// RFC 7616 published example, plus a round-trip against the independent
// FakeCam oracle.
//
// Discipline note (the point of this card): every expected `response=`
// value below is quoted from outside this codebase -- the RFC's published
// example, or a value derived by a published-stdlib recipe written next to
// the assertion (the -sess cases). None of them is produced by the code
// under test. If one of these literals ever fails, the formula is wrong,
// not the expectation.
//
// The round-trip tests stay raw (bare BSD socket, hand-parsed), copying
// FakeCamTests' approach: URLSession would rewrite or hide the very 401 +
// WWW-Authenticate exchange under test.

import Foundation
import XCTest
import VigilCore
import VigilTestKit

final class DigestTests: XCTestCase {

    // MARK: - RFC 7616 §3.9.1 published vector

    /// §3.9.1's parameters. The published example gives the Authorization
    /// header's nonce/algorithm values; the domain and stale attributes are
    /// absent from the example, so they are absent here.
    private static let rfc391Challenge =
        "Digest realm=\"http-auth@example.org\", "
        + "nonce=\"7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v\", "
        + "qop=\"auth\", algorithm=SHA-256"

    private static let rfcNonce = "7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v"
    private static let rfcCnonce = "f2/wE4q74E6zIJEtWaHKaf5wv/H5QzzpXusqGemxURZJ"

    /// Same parameters, MD5 challenged (the RFC's example lists both).
    private static let rfc391ChallengeMD5 =
        "Digest realm=\"http-auth@example.org\", "
        + "nonce=\"7ypf/xlj9XXwfDPEoM4URrv/xwf94BcCAzFZH4GiTo0v\", "
        + "qop=\"auth\", algorithm=MD5"

    func testRFC7616MD5() throws {
        // The published §3.9.1 MD5 answer, quoted from the RFC (and from
        // the plan, which fixes it verbatim).
        let expected = "response=\"8ca523f5e9506fed4657c9700eebdbec\""

        let challenge = try DigestChallenge(header: Self.rfc391ChallengeMD5)
        XCTAssertEqual(challenge.realm, "http-auth@example.org")
        XCTAssertEqual(challenge.nonce, Self.rfcNonce)
        XCTAssertEqual(challenge.qop, ["auth"])
        XCTAssertFalse(challenge.stale)

        var authorizer = DigestAuthorizer(challenge: challenge)
        let header = authorizer.header(method: "GET", uri: "/dir/index.html",
                                       username: "Mufasa", password: "Circle of Life",
                                       cnonce: Self.rfcCnonce)
        XCTAssertTrue(header.contains(expected),
                      "expected \(expected)\nin\n\(header)")
        // Field echo the RFC's example header shows: unq(nonce) verbatim,
        // first nc, qop/nc unquoted, the digest algorithm named.
        XCTAssertTrue(header.contains("nonce=\"\(Self.rfcNonce)\""), header)
        XCTAssertTrue(header.contains("nc=00000001"), header)
        XCTAssertTrue(header.contains("qop=auth"), header)
        XCTAssertTrue(header.contains("cnonce=\"\(Self.rfcCnonce)\""), header)
        XCTAssertTrue(header.contains("algorithm=MD5"), header)
    }

    func testRFC7616SHA256() throws {
        // The published §3.9.1 SHA-256 answer, quoted from the RFC.
        let expected = "response=\"753927fa0e85d155564e2e272a28d1802ca10daf4496794697cf8db5856cb6c1\""

        let challenge = try DigestChallenge(header: Self.rfc391Challenge)
        XCTAssertEqual(challenge.algorithm, .sha256)

        var authorizer = DigestAuthorizer(challenge: challenge)
        let header = authorizer.header(method: "GET", uri: "/dir/index.html",
                                       username: "Mufasa", password: "Circle of Life",
                                       cnonce: Self.rfcCnonce)
        XCTAssertTrue(header.contains(expected),
                      "expected \(expected)\nin\n\(header)")
        XCTAssertTrue(header.contains("algorithm=SHA-256"), header)
    }

    // MARK: - -sess variants (no published vector; external derivation)

    // No -sess example is published (3.9.1 shows MD5/SHA-256 only; 3.9.2 is
    // SHA-512-256 with userhash and is not implemented). These expectations
    // therefore come from the RFC's own 3.4.2 -sess definition applied by a
    // published stdlib, NOT from this package. Derivation (Python hashlib,
    // run 2026-12-13, published 3.9.1 parameters):
    //
    //     a1   = H("Mufasa:http-auth@example.org:Circle of Life")
    //     ha1  = H(a1 + ":" + nonce + ":" + cnonce)      <- 3.4.2, -sess form
    //     ha2  = H("GET:/dir/index.html")
    //     resp = H(ha1 + ":" + nonce + ":00000001:" + cnonce + ":auth:" + ha2)
    //
    // MD5     -> e783283f46242139c486a698fec7211d
    // SHA-256 -> 2fd51b3a77ad75bad6afad6003e818d767133c46d9e2749e7f5232ae1ea3efd7
    //
    // Reproduce exactly as shown with `python3 -c` over hashlib; the values
    // are independent of any code in this repo.

    func testMD5Sess() throws {
        let challenge = try DigestChallenge(header:
            "Digest realm=\"http-auth@example.org\", nonce=\"\(Self.rfcNonce)\", "
            + "qop=\"auth\", algorithm=MD5-sess")
        var authorizer = DigestAuthorizer(challenge: challenge)
        let header = authorizer.header(method: "GET", uri: "/dir/index.html",
                                       username: "Mufasa", password: "Circle of Life",
                                       cnonce: Self.rfcCnonce)
        XCTAssertTrue(header.contains("response=\"e783283f46242139c486a698fec7211d\""), header)
    }

    func testSHA256Sess() throws {
        let challenge = try DigestChallenge(header:
            "Digest realm=\"http-auth@example.org\", nonce=\"\(Self.rfcNonce)\", "
            + "qop=\"auth\", algorithm=SHA-256-sess")
        var authorizer = DigestAuthorizer(challenge: challenge)
        let header = authorizer.header(method: "GET", uri: "/dir/index.html",
                                       username: "Mufasa", password: "Circle of Life",
                                       cnonce: Self.rfcCnonce)
        XCTAssertTrue(header.contains(
            "response=\"2fd51b3a77ad75bad6afad6003e818d767133c46d9e2749e7f5232ae1ea3efd7\""), header)
    }

    // MARK: - challenge parsing

    func testParsesQuotedCommaInRealm() throws {
        // A quoted value may contain commas (3.4.5); the realm below must
        // survive as ONE value, not split at the comma.
        let header = "Digest realm=\"a,b\", nonce=\"n1\", qop=\"auth, auth-int\", "
            + "algorithm=SHA-256, opaque=\"o, p\", stale=true"
        let challenge = try DigestChallenge(header: header)
        XCTAssertEqual(challenge.realm, "a,b")
        XCTAssertEqual(challenge.nonce, "n1")
        XCTAssertEqual(challenge.opaque, "o, p")
        XCTAssertEqual(challenge.qop, ["auth", "auth-int"])
        XCTAssertEqual(challenge.algorithm, .sha256)
        XCTAssertTrue(challenge.stale)
    }

    func testParsesEscapesAndDefaults() throws {
        // Transport escapes are stripped when parsing (the digest sees the
        // raw value, 3.4.5); absent algorithm defaults to MD5 (3.3);
        // unknown qop tokens are kept out of the preference list's meaning
        // but preserved in order.
        let challenge = try DigestChallenge(
            header: "Digest realm=\"q\\\"comma\\\\x\", nonce=\"n\", qop=\"auth\"")
        XCTAssertEqual(challenge.realm, "q\"comma\\x")
        XCTAssertEqual(challenge.algorithm, .md5)
        XCTAssertFalse(challenge.stale)

        for bad in ["", "Basic realm=\"x\"", "Digest", "Digest realm=\"unclosed",
                    "Digest nonce=\"n\"", "Digest realm=\"r\""] {
            XCTAssertThrowsError(try DigestChallenge(header: bad), bad) { error in
                XCTAssertEqual(error as? DigestError, .malformedChallenge)
            }
        }
    }

    // MARK: - algorithm token matching (Task 1.4b item 1)

    /// Case- and hyphen-variants of the four published tokens name an
    /// algorithm we CAN compute: they must resolve, not fall to MD5.
    func testAlgorithmCaseAndHyphenVariantsResolve() throws {
        let cases: [(String, DigestAlgorithm)] = [
            ("MD5", .md5), ("md5", .md5),
            ("SHA-256", .sha256), ("sha-256", .sha256), ("SHA256", .sha256),
            ("MD5-sess", .md5Sess), ("md5-sess", .md5Sess), ("MD5SESS", .md5Sess),
            ("SHA-256-sess", .sha256Sess), ("sha256-sess", .sha256Sess),
            ("Sha256-Sess", .sha256Sess),
        ]
        for (token, expected) in cases {
            let challenge = try DigestChallenge(header:
                "Digest realm=\"r\", nonce=\"n\", algorithm=\(token)")
            XCTAssertEqual(challenge.algorithm, expected, "token \(token)")
        }
    }

    /// A token that names a digest we cannot compute -- a genuine RFC 8959
    /// `SHA-512-256`, an invented name, or the empty token -- refuses to
    /// parse as `.unsupportedAlgorithm(token)`, never silently as MD5.
    func testUnknownAlgorithmThrowsUnsupportedAlgorithm() {
        for token in ["SHA-512-256", "SHA-1", "bcrypt", ""] {
            XCTAssertThrowsError(try DigestChallenge(header:
                "Digest realm=\"r\", nonce=\"n\", algorithm=\(token)"), "token \(token.debugDescription)") { error in
                XCTAssertEqual(error as? DigestError, .unsupportedAlgorithm(token))
            }
        }
    }

    /// An ABSENT algorithm parameter still means MD5 (RFC 7616 3.3) --
    /// the default survives exactly as far as the spec carries it.
    func testAbsentAlgorithmStillMeansMD5() throws {
        let challenge = try DigestChallenge(header: "Digest realm=\"r\", nonce=\"n\"")
        XCTAssertEqual(challenge.algorithm, .md5)
    }

    // MARK: - qop lists without auth (Task 1.4b item 2)

    /// A server offering only modes other than `auth` requires protection
    /// we do not emit; the old behaviour fell through to the RFC 2617
    /// three-field answer, which such a server refuses. Refuse at parse.
    func testQopWithoutAuthRefuses() {
        for qop in ["auth-int", "auth-conf", "auth-int, auth-conf"] {
            XCTAssertThrowsError(try DigestChallenge(header:
                "Digest realm=\"r\", nonce=\"n\", qop=\"\(qop)\""), qop) { error in
                XCTAssertEqual(error as? DigestError, .unsupportedQop(qop))
            }
        }
    }

    /// `auth` anywhere in the offered list is answerable, whatever else
    /// the list names -- and the answer is the qop="auth" six-field form,
    /// with the response pinned by an external hashlib derivation (the
    /// script beside this suite's vectors, 3.4.1 order):
    /// md5(md5("Mufasa:realm:pw") : N : 00000001 : C : auth : md5("GET:/y"))
    /// = c1efb5ecb49bda71dc26eeb373f0a07e.
    func testQopWithAuthAmongOthersSigns() throws {
        let challenge = try DigestChallenge(header:
            "Digest realm=\"realm\", nonce=\"N\", qop=\"auth-int, auth\", algorithm=MD5")
        XCTAssertEqual(challenge.qop, ["auth-int", "auth"])
        var authorizer = DigestAuthorizer(challenge: challenge)
        let header = authorizer.header(method: "GET", uri: "/y",
                                       username: "Mufasa", password: "pw", cnonce: "C")
        XCTAssertTrue(header.contains("qop=auth"), header)
        XCTAssertTrue(header.contains("response=\"c1efb5ecb49bda71dc26eeb373f0a07e\""), header)
    }

    /// An ABSENT qop still selects the RFC 2617 three-field form: no qop,
    /// no nc, no cnonce on the wire, and the response is the 2617 formula,
    /// pinned externally: md5(md5("u:r:p") : n : md5("GET:/x"))
    /// = 3042aef13752cb1d63f6787a080ffdfc.
    func testAbsentQopKeepsRFC2617Form() throws {
        let challenge = try DigestChallenge(header: "Digest realm=\"r\", nonce=\"n\"")
        XCTAssertTrue(challenge.qop.isEmpty)
        var authorizer = DigestAuthorizer(challenge: challenge)
        let header = authorizer.header(method: "GET", uri: "/x",
                                       username: "u", password: "p")
        XCTAssertFalse(header.contains("qop="), header)
        XCTAssertFalse(header.contains("nc="), header)
        XCTAssertFalse(header.contains("cnonce="), header)
        XCTAssertTrue(header.contains("response=\"3042aef13752cb1d63f6787a080ffdfc\""), header)
    }

    /// Non-BMP scalars in a quoted value must parse without trapping --
    /// the old `UniChar(scalars[i].value)` cast is a fatal fixed-width
    /// overflow above U+FFFF, killing the process on hostile realm/nonce
    /// content -- and must digest over their raw UTF-8 exactly as an
    /// independent implementation does. Expected value: published-stdlib
    /// hashlib run (3.4.1 six-field order, SHA-256) over realm
    /// "cam\u{00E9}ra\u{1F600}", nonce "n\u{00F6}n1\u{10437}end", cnonce
    /// "cn\u{1F600}x", nc 00000001, Mufasa / "Circle of Life", GET
    /// /dir/index.html -- NOT produced by this codebase.
    func testNonBMPScalarsInQuotedValuesParseAndDigest() throws {
        let realm = "cam\u{00E9}ra\u{1F600}"
        let nonce = "n\u{00F6}n1\u{10437}end"
        let cnonce = "cn\u{1F600}x"
        let challenge = try DigestChallenge(header:
            "Digest realm=\"\(realm)\", nonce=\"\(nonce)\", qop=\"auth\", algorithm=SHA-256")
        XCTAssertEqual(challenge.realm, realm)
        XCTAssertEqual(challenge.nonce, nonce)
        var authorizer = DigestAuthorizer(challenge: challenge)
        let header = authorizer.header(method: "GET", uri: "/dir/index.html",
                                       username: "Mufasa", password: "Circle of Life",
                                       cnonce: cnonce)
        XCTAssertTrue(header.contains(
            "response=\"bed671cc5cd71d995f27c2ee2faff339ed972e83d2d1f36e139e232c808923cd\""), header)
    }

    // MARK: - nc tracking

    func testNcIncrements() throws {
        let challenge = try DigestChallenge(header: Self.rfc391Challenge)
        var authorizer = DigestAuthorizer(challenge: challenge)
        var seen: [String] = []
        for _ in 0..<3 {
            let header = authorizer.header(method: "GET", uri: "/dir/index.html",
                                           username: "Mufasa", password: "Circle of Life",
                                           cnonce: Self.rfcCnonce)
            // nc is emitted unquoted per 3.4 ("MUST NOT generate the quoted
            // string syntax"): capture `nc=` up to the next separator.
            guard let range = header.range(of: "nc=") else {
                return XCTFail("no nc field in \(header)")
            }
            let tail = header[range.upperBound...]
            let end = tail.firstIndex(where: { $0 == "," || $0 == " " }) ?? tail.endIndex
            seen.append(String(tail[..<end]))
        }
        XCTAssertEqual(seen, ["00000001", "00000002", "00000003"])
    }

    // MARK: - round-trip against the independent FakeCam oracle

    /// The four password shapes the plan names, each round-tripped end to
    /// end. A password never travels on the wire -- only digests over its
    /// RAW bytes do (3.4.5: the digest sees `unq` values, escaping is
    /// transport for emitted fields), so shapes carrying `"` or a literal
    /// `\` need nothing special and must still complete with 200. The
    /// qstring escaping this client implements guards the fields that DO
    /// travel (username, nonce, cnonce, opaque, uri); a wrong digest or a
    /// mis-signed request target here lands as a counted 401 under 0.3c's
    /// strict FakeCam.
    func testSpecialCharPasswords() async throws {
        for password in ["a\"b", "x:y", "p\\q", "ö ü"] {
            let cam = FakeCam(username: "admin", password: password)
            cam.route("GET", "/hello", contentType: "text/plain",
                      body: Data("hi\n".utf8))
            let url = try await cam.start()
            defer { cam.stop() }
            let port = try XCTUnwrap(url.port)

            // 1) Unauthenticated GET -> 401 challenge, parsed via the
            //    real client path (no hand-built fields anywhere).
            let challengeHeader = try challengeOf(
                try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1"))
            let challenge = try DigestChallenge(header: challengeHeader)

            // 2) Answer it with the authorizer: exact request target
            //    signed AND sent, the challenge's own nonce consumed.
            var authorizer = DigestAuthorizer(challenge: challenge)
            let auth = authorizer.header(method: "GET", uri: "/hello",
                                         username: "admin", password: password)
            let status = try statusOf(
                try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1",
                                extraHeaders: ["Authorization": auth]))
            let shape = password.debugDescription
            XCTAssertEqual(status, 200, "password shape \(shape)")
            XCTAssertEqual(cam.failedAuthCount, 0, "password shape \(shape)")
            XCTAssertEqual(cam.requests.count, 1, "password shape \(shape)")
        }
    }

    // MARK: - one-shot nonce: the authorizer consumes the challenge's nonce

    /// Re-sending the SAME Authorization header must fail: FakeCam nonces
    /// are one-shot (0.3c). A client that cached the header, or signed a
    /// constant nonce instead of the challenge's, is caught here.
    func testReplayedHeaderIsRejected() async throws {
        let cam = FakeCam(username: "admin", password: "s3cret")
        cam.route("GET", "/hello", contentType: "text/plain", body: Data("hi\n".utf8))
        let url = try await cam.start()
        defer { cam.stop() }
        let port = try XCTUnwrap(url.port)

        let challenge = try DigestChallenge(header: try challengeOf(
            try rawExchange(port: port, requestLine: "GET /hello HTTP/1.1")))
        var authorizer = DigestAuthorizer(challenge: challenge)
        let auth = authorizer.header(method: "GET", uri: "/hello",
                                     username: "admin", password: "s3cret")
        XCTAssertEqual(try statusOf(try rawExchange(port: port,
                         requestLine: "GET /hello HTTP/1.1",
                         extraHeaders: ["Authorization": auth])), 200)
        // Same header, fresh connection: spent nonce -> 401, counted.
        XCTAssertEqual(try statusOf(try rawExchange(port: port,
                         requestLine: "GET /hello HTTP/1.1",
                         extraHeaders: ["Authorization": auth])), 401)
        XCTAssertEqual(cam.failedAuthCount, 1)
        XCTAssertEqual(cam.requests.count, 1)
    }
}

// MARK: - raw-socket helpers (mirroring FakeCamTests' approach)

private struct PosixError: Error, CustomStringConvertible {
    let what: String
    let code: Int32
    var description: String { "\(what) failed, errno \(code)" }
}

/// Send one raw HTTP/1.1 request, read until the peer closes
/// (`FakeCam` answers every response with `Connection: close`).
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

private func headerLine(_ response: String, _ name: String) throws -> String {
    for line in response.components(separatedBy: "\r\n").dropFirst() {
        if line.lowercased().hasPrefix(name.lowercased() + ":") {
            return line.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces)
        }
    }
    throw PosixError(what: "missing header \(name)", code: 0)
}

private func challengeOf(_ response: String) throws -> String {
    try headerLine(response, "www-authenticate")
}

private func statusOf(_ response: String) throws -> Int {
    let head = try XCTUnwrap(response.components(separatedBy: "\r\n").first)
    let parts = head.split(separator: " ", maxSplits: 2)
    return try XCTUnwrap(parts.count >= 2 ? Int(parts[1]) : nil)
}

