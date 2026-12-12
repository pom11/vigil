// FakeDigest: the small HTTP Digest implementation FakeCam verifies with.
//
// Deliberately independent of VigilCore: Task 1.3 implements VigilCore's own
// Digest handling, so FakeCam must not share code with it. Two independent
// implementations agreeing on the wire is the oracle; one shared one is not.
//
// Scope: RFC 7616 `qop="auth"` only, algorithms MD5 and SHA-256, no sess
// variants. The `stale` attribute is issued (by FakeCam, under the
// FakeCam.expireCurrentNonce test hook) but never consumed here: the fake
// is the server, and `stale` is a hint from server to client.

import CryptoKit
import Foundation

/// The algorithms FakeCam can challenge with. The raw value is the token
/// placed in the `algorithm=` parameter of the challenge.
public enum FakeDigestAlgorithm: String, Sendable {
    case md5 = "MD5"
    case sha256 = "SHA-256"
}

/// One client-provided `Authorization: Digest ...` header, parsed.
/// A nil field means the client simply did not send it; verification treats
/// that as a failed auth attempt, not an error.
public struct DigestAuthRequest: Sendable {
    public var username: String?
    public var realm: String?
    public var nonce: String?
    public var uri: String?
    public var qop: String?
    public var nc: String?
    public var cnonce: String?
    public var response: String?
    public var opaque: String?
    public var algorithm: String?

    public init() {}
}

public enum FakeDigestError: Error, Equatable {
    case malformedHeader
}

/// The values the server side knows that go into the expected digest.
public struct DigestExpectations: Sendable {
    public var username: String
    public var secret: String
    public var realm: String
    public var method: String
    public var algorithm: FakeDigestAlgorithm

    public init(username: String, secret: String, realm: String, method: String,
                algorithm: FakeDigestAlgorithm = .md5) {
        self.username = username
        self.secret = secret
        self.realm = realm
        self.method = method
        self.algorithm = algorithm
    }
}

/// Returns `true` only when `header` is well-formed, passes the two
/// server-binding checks whose arguments were supplied, and its `response`
/// matches the digest computed over the expectations. The caller
/// (`FakeCam`) counts both malformed and mismatched attempts as failed auth.
///
/// - Parameters:
///   - requestTarget: the full request target from the request line (path
///     plus query), when the caller has one. If non-nil, the parsed `uri`
///     must equal it exactly -- a real device rejects a digest signed for
///     a different `uri` than the request being made, and the
///     client-supplied `uri` alone proves nothing about which request the
///     client actually sent.
///   - issuedNonces: the set of nonces this server has issued and not yet
///     consumed, when the caller has it. If non-nil, the parsed `nonce`
///     must be a member: a fabricated or already-spent nonce then fails
///     without any password-keyed digest being consulted at all. The
///     caller consumes a nonce on verified success.
///
/// Both checks are optional parameters, not global state, so a test can
/// still verify a header it hand-built against a server whose nonces or
/// request line it does not hold (pass nothing for the check to skip).
public func digestVerifies(header: String,
                           expected: DigestExpectations,
                           requestTarget: String? = nil,
                           issuedNonces: Set<String>? = nil) -> Bool {
    guard let parsed = try? parseDigestAuthorization(header) else { return false }
    return digestVerifies(parsed: parsed, expected: expected,
                          requestTarget: requestTarget, issuedNonces: issuedNonces)
}

/// The same check for a header the caller has already parsed -- what
/// `FakeCam` calls, since it parses anyway to consume the nonce.
public func digestVerifies(parsed: DigestAuthRequest,
                           expected: DigestExpectations,
                           requestTarget: String? = nil,
                           issuedNonces: Set<String>? = nil) -> Bool {
    guard let username = parsed.username,
          let nonce = parsed.nonce,
          let uri = parsed.uri,
          let response = parsed.response else { return false }
    guard username == expected.username else { return false }
    // A nonce we never issued (or already spent -- FakeCam nonces are
    // one-shot, see FakeCam.challengeHeaderValue) is a failed attempt,
    // checked before the password-keyed digest so an unknown nonce can
    // never probe it.
    if let issuedNonces, !issuedNonces.contains(nonce) { return false }
    // A digest signed for a uri other than the request actually sent is
    // rejected even though it is self-consistent -- the client picked both
    // sides. Compare against the full target, path plus query.
    if let requestTarget, uri != requestTarget { return false }
    // Only qop="auth" is ever issued, so only qop="auth" is accepted back.
    // The accepted value is also a field of the digest, so it is bound and
    // passed down rather than discarded by the guard.
    guard let qop = parsed.qop, qop == "auth",
          let nc = parsed.nc, let cnonce = parsed.cnonce else { return false }
    let computed = digestResponse(
        algorithm: expected.algorithm,
        username: username, realm: expected.realm, secret: expected.secret,
        method: expected.method, uri: uri,
        nonce: nonce, nc: nc, cnonce: cnonce, qop: qop
    )
    return computed.caseInsensitiveCompare(response) == .orderedSame
}

/// The RFC 7616 §3.4.1 response computation (qop="auth" form). The field
/// order is normative:
///
///     response = H("<ha1>:<unq(nonce)>:<nc>:<unq(cnonce)>:<unq(qop)>:<ha2>")
///
/// with `ha1 = H("<username>:<realm>:<secret>")` (RFC 7616 §3.4.2) and
/// `ha2 = H("<method>:<uri>")` (§3.4.3). `qop` is a field of the digest,
/// not just a filter: pass the qop value being verified. Also usable by
/// tests to hand-build a client header against FakeCam.
public func digestResponse(algorithm: FakeDigestAlgorithm,
                           username: String, realm: String, secret: String,
                           method: String, uri: String,
                           nonce: String, nc: String, cnonce: String,
                           qop: String) -> String {
    let ha1 = hashValue(algorithm, "\(username):\(realm):\(secret)")
    let ha2 = hashValue(algorithm, "\(method):\(uri)")
    return hashValue(algorithm, "\(ha1):\(nonce):\(nc):\(cnonce):\(qop):\(ha2)")
}

// MARK: - Hashing

private func hashValue(_ algorithm: FakeDigestAlgorithm, _ string: String) -> String {
    let bytes = Data(string.utf8)
    switch algorithm {
    case .md5:
        return hex(Insecure.MD5.hash(data: bytes))
    case .sha256:
        return hex(SHA256.hash(data: bytes))
    }
}

private func hex(_ bytes: some Sequence<UInt8>) -> String {
    var out = ""
    out.reserveCapacity(64)
    for byte in bytes {
        out += String(format: "%02x", byte)
    }
    return out
}

// MARK: - Header parsing

/// Parses `Digest k1="v1", k2=v2, ...` (case-insensitive keys, quoted values
/// may contain commas). Throws `malformedHeader` when the `Digest` scheme
/// prefix is absent, i.e. when there is no digest header to parse at all.
/// Missing individual fields are not an error -- they surface as nil.
public func parseDigestAuthorization(_ header: String) throws -> DigestAuthRequest {
    let scalars = Array(header.unicodeScalars)
    var i = 0

    func skipSpaces() {
        while i < scalars.count, scalars[i] == " " || scalars[i] == "\t" { i += 1 }
    }

    func consumeCaseInsensitive(_ word: String) -> Bool {
        let n = word.unicodeScalars.count
        guard i + n <= scalars.count else { return false }
        let slice = String(String.UnicodeScalarView(scalars[i..<(i + n)]))
        guard slice.caseInsensitiveCompare(word) == .orderedSame else { return false }
        i += n
        return true
    }

    // Scheme: "Digest" (case-insensitive), then whitespace.
    skipSpaces()
    guard consumeCaseInsensitive("Digest") else { throw FakeDigestError.malformedHeader }
    let before = i
    skipSpaces()
    guard i > before else { throw FakeDigestError.malformedHeader }

    var items: [String: String] = [:]
    parseLoop: while true {
        skipSpaces()
        if i >= scalars.count { break }
        let keyStart = i
        while i < scalars.count, scalars[i] != "=" { i += 1 }
        guard i < scalars.count else { throw FakeDigestError.malformedHeader }
        let key = String(String.UnicodeScalarView(scalars[keyStart..<i]))
            .trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty else { throw FakeDigestError.malformedHeader }
        i += 1 // past '='
        skipSpaces()
        var value: String
        if i < scalars.count && (scalars[i] == "\"" || scalars[i] == "'") {
            let quote = scalars[i]
            i += 1
            let valueStart = i
            while i < scalars.count, scalars[i] != quote { i += 1 }
            guard i < scalars.count else { throw FakeDigestError.malformedHeader }
            value = String(String.UnicodeScalarView(scalars[valueStart..<i]))
            i += 1 // past closing quote
        } else {
            let valueStart = i
            while i < scalars.count, scalars[i] != "," { i += 1 }
            value = String(String.UnicodeScalarView(scalars[valueStart..<i]))
                .trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        }
        items[key] = value
        skipSpaces()
        if i < scalars.count && scalars[i] == "," {
            i += 1
            continue parseLoop
        }
        break parseLoop
    }

    var req = DigestAuthRequest()
    req.username = items["username"]
    req.realm = items["realm"]
    req.nonce = items["nonce"]
    req.uri = items["uri"]
    req.qop = items["qop"]
    req.nc = items["nc"]
    req.cnonce = items["cnonce"]
    req.response = items["response"]
    req.opaque = items["opaque"]
    req.algorithm = items["algorithm"]
    return req
}
