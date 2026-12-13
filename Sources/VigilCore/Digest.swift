// Digest: the client side of HTTP Digest Access Authentication, RFC 7616.
//
// Deliberately independent of VigilTestKit's FakeDigest: two independent
// implementations agreeing on the wire is the oracle, one shared one is not
// (see the header of Sources/VigilTestKit/FakeDigest.swift).
//
// Wire rules this file follows, each with its section:
// - qop="auth" response field order is normative (3.4.1):
//       response = H(H(A1) ":" unq(nonce) ":" nc ":" unq(cnonce) ":" unq(qop) ":" H(A2))
//   qop is a FIELD of the digest, not just a filter. Omitting it was the
//   Task 0.3 defect that the RFC 7616 published example caught.
// - A1 for the plain algorithms is "username:realm:password" (3.4.2, first
//   form); for the -sess variants the password is replaced by
//       H(unq(username) ":" unq(realm) ":" passwd) ":" unq(nonce) ":" unq(cnonce)
//   (3.4.2, second form -- "nonce-prime" is the challenge nonce,
//   "cnonce-prime" this request's cnonce).
// - A2 for qop="auth" is "METHOD:request-uri" (3.4.3).
// - Digest values are lowercase hex, most-significant nibble first (3.2).
// - `algorithm`, `qop` and `nc` MUST NOT be quoted (3.4, "For historical
//   reasons"); every other parameter value is a quoted-string, with `"` and
//   `\` backslash-escaped per the quoted-string of RFC 7230 (3.4.5 digests
//   the UNQUOTED value: escaping is transport, never part of A1/A2).
// - The Authorization header must carry the algorithm the challenge supplied
//   (3.4: "the values of the opaque and algorithm fields must be those
//   supplied in the WWW-Authenticate response header field").
// - The charset is fixed at UTF-8: password bytes go into the digest as
//   UTF-8, which is what a `charset="UTF-8"` challenge requires.
//
// Scope: qop "auth" and the qop-less RFC 2617 legacy form. `auth-int` and
// userhash are not implemented; a challenge whose qop list is present and
// lacks "auth" (and is not absent) throws `DigestError.unsupportedQop` at
// parse time -- we refuse to sign an answer a qop-requiring server would
// refuse, rather than spend the request on a 401.

import CryptoKit
import Foundation

/// The digest algorithms this client understands. The raw value is the
/// token used in the wire's `algorithm=` parameter.
public enum DigestAlgorithm: String, Sendable, CaseIterable {
    case md5 = "MD5"
    case sha256 = "SHA-256"
    case md5Sess = "MD5-sess"
    case sha256Sess = "SHA-256-sess"
}

public enum DigestError: Error, Equatable {
    /// No parsable Digest challenge: missing scheme, bad parameter syntax,
    /// an unterminated quoted-string, or a missing required field.
    case malformedChallenge
    /// The challenge's `algorithm=` token names a digest this client cannot
    /// compute (anything beyond the four RFC 7616 tokens). Distinct from
    /// `.malformedChallenge` on purpose: "I cannot do this algorithm" is
    /// about us, "this header is garbage" is about the device, and an
    /// operator reading the log needs to know which machine is broken.
    case unsupportedAlgorithm(String)
    /// The challenge offers a qop list, present and non-empty, that does
    /// not include `auth` -- the only qop mode this client implements
    /// (alongside the qop-LESS RFC 2617 form, which an absent parameter
    /// still selects). Answering such a challenge means signing something
    /// the server cannot accept, so it is refused here. A separate case
    /// from `.unsupportedAlgorithm` for the same reason: algorithm and
    /// qop are different knobs, and the fix an operator reaches for is
    /// different too.
    case unsupportedQop(String)
}

/// A parsed `WWW-Authenticate: Digest ...` challenge.
///
/// `init` throws `DigestError.malformedChallenge` when the header is not a
/// Digest challenge at all, its parameter syntax is broken, or `realm` or
/// `nonce` is absent -- a challenge without them cannot be answered, and a
/// server that issued one is broken, so surfacing it beats signing garbage.
/// It throws `DigestError.unsupportedAlgorithm` when a present
/// `algorithm=` token names a digest this client cannot compute (RFC 7616
/// 3.3 gives the MD5 default only to an absent parameter), and
/// `DigestError.unsupportedQop` when a present qop list lacks `auth`.
/// Everything else is tolerated: an unrecognised qop token alongside
/// `auth` simply stays in `qop` without entering the digest.
public struct DigestChallenge: Sendable {
    public var realm: String?
    public var nonce: String?
    public var opaque: String?
    /// The server's qop preference order, lower-cased. Empty when the
    /// challenge carries no qop (the RFC 2617 legacy form).
    public var qop: [String]
    public var algorithm: DigestAlgorithm
    public var stale: Bool

    public init(header: String) throws {
        var realm: String?
        var nonce: String?
        var opaque: String?
        var qopValue: String?
        var algorithm: String?
        var stale: String?

        let scalars = Array(header.unicodeScalars)
        var i = try DigestChallenge.consumeScheme(scalars)
        var params: [String: String] = [:]
        while true {
            DigestChallenge.skipBlanks(scalars, &i)
            if i == scalars.count { break }
            let keyStart = i
            while i < scalars.count, scalars[i] != "=" { i += 1 }
            guard i < scalars.count else { throw DigestError.malformedChallenge }
            let key = DigestChallenge.trimmed(scalars[keyStart..<i]).lowercased()
            guard !key.isEmpty else { throw DigestError.malformedChallenge }
            i += 1 // past '='
            DigestChallenge.skipBlanks(scalars, &i)
            let value: String
            if i < scalars.count, scalars[i] == "\"" || scalars[i] == "'" {
                let quote = scalars[i]
                i += 1
                // Build the value as scalars, never as UTF-16 units: a
                // scalar above U+FFFF is legal in a quoted-string, and
                // casting it to UniChar (UInt16) is a fixed-width
                // overflow -- a fatal trap, not a thrown error. A device
                // that put one exotic character in realm= or nonce=
                // would otherwise kill the whole process.
                var valueScalars: [Unicode.Scalar] = []
                while i < scalars.count, scalars[i] != quote {
                    if scalars[i] == "\\", i + 1 < scalars.count { i += 1 }
                    valueScalars.append(scalars[i])
                    i += 1
                }
                guard i < scalars.count else { throw DigestError.malformedChallenge }
                i += 1 // past closing quote
                value = String(String.UnicodeScalarView(valueScalars))
            } else {
                let valueStart = i
                while i < scalars.count, scalars[i] != "," { i += 1 }
                value = DigestChallenge.trimmed(scalars[valueStart..<i])
            }
            params[key] = value
            DigestChallenge.skipBlanks(scalars, &i)
            if i < scalars.count, scalars[i] == "," {
                i += 1
                continue
            }
            break
        }

        realm = params["realm"]
        nonce = params["nonce"]
        opaque = params["opaque"]
        qopValue = params["qop"]
        algorithm = params["algorithm"]
        stale = params["stale"]

        var qopList: [String] = []
        if let qopValue {
            qopList = qopValue.split(separator: ",", omittingEmptySubsequences: true)
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
        }
        // A qop parameter that is PRESENT and names modes, none of them
        // "auth", is a server requiring protection we cannot emit -- an
        // RFC 2617 answer would be refused. An absent qop (or the
        // degenerate empty value, naming no mode) remains the 2617 form.
        if let qopValue, !qopList.isEmpty, !qopList.contains("auth") {
            throw DigestError.unsupportedQop(qopValue)
        }
        // RFC 7616 3.3: an ABSENT algorithm parameter means MD5 — only an
        // absent one. A present token must name a digest we can compute;
        // signing with an algorithm the challenge never offered returns a
        // 401 we would wrongly count against the password.
        let alg: DigestAlgorithm
        if let algorithm {
            guard let known = Self.matchAlgorithm(algorithm) else {
                throw DigestError.unsupportedAlgorithm(algorithm)
            }
            alg = known
        } else {
            alg = .md5
        }
        guard let realm, let nonce else { throw DigestError.malformedChallenge }
        self.realm = realm
        self.nonce = nonce
        self.opaque = opaque
        self.qop = qopList
        self.algorithm = alg
        self.stale = stale?.caseInsensitiveCompare("true") == .orderedSame
    }

    // MARK: parsing helpers

    /// Resolves a challenge's algorithm token to one of the four published
    /// RFC 7616 algorithms: exact raw value first, then case- and
    /// hyphen-insensitive (`sha-256`, `SHA256`, `md5-sess` all name a
    /// published algorithm; a real firmware token like `SHA-512-256` names
    /// none and stays unknown). Normalisation only forgives spelling —
    /// it never invents an algorithm.
    private static func matchAlgorithm(_ token: String) -> DigestAlgorithm? {
        if let exact = DigestAlgorithm(rawValue: token) { return exact }
        func normalized(_ s: String) -> String {
            s.uppercased().replacingOccurrences(of: "-", with: "")
        }
        let needle = normalized(token)
        return DigestAlgorithm.allCases.first { normalized($0.rawValue) == needle }
    }

    /// Consumes a case-insensitive "Digest" scheme prefix plus separator;
    /// returns the index of the first parameter character.
    private static func consumeScheme(_ scalars: [Unicode.Scalar]) throws -> Int {
        let word = "Digest"
        var i = 0
        skipBlanks(scalars, &i)
        let n = word.unicodeScalars.count
        guard i + n <= scalars.count else { throw DigestError.malformedChallenge }
        let head = String(String.UnicodeScalarView(scalars[i..<(i + n)]))
        guard head.caseInsensitiveCompare(word) == .orderedSame else {
            throw DigestError.malformedChallenge
        }
        i += n
        let before = i
        skipBlanks(scalars, &i)
        guard i > before, i < scalars.count else { throw DigestError.malformedChallenge }
        return i
    }

    private static func skipBlanks(_ scalars: [Unicode.Scalar], _ i: inout Int) {
        while i < scalars.count, scalars[i] == " " || scalars[i] == "\t" { i += 1 }
    }

    /// Trims ASCII and Unicode blanks from a scalar slice.
    private static func trimmed(_ slice: ArraySlice<Unicode.Scalar>) -> String {
        var s = String(String.UnicodeScalarView(slice))
        while let f = s.unicodeScalars.first, CharacterSet.whitespaces.contains(f) {
            s.removeFirst()
        }
        while let l = s.unicodeScalars.last, CharacterSet.whitespaces.contains(l) {
            s.removeLast()
        }
        return s
    }
}

/// Answers one challenge, tracking the request counter (`nc`) across a
/// session. Call `header(method:uri:...)` once per request: each call
/// bumps `nc` (1, 2, 3, ... -> 8-digit hex per RFC 7616 3.2.2/3.3), and the
/// value the digest was computed over is the value emitted.
///
/// The `uri` argument is signed AND sent verbatim -- a real device rejects
/// a header whose `uri=` differs from the request target it arrives on,
/// so callers must pass exactly the target they then put on the request
/// line (path plus query).
public struct DigestAuthorizer: Sendable {
    public let challenge: DigestChallenge
    /// The next request counter, 0-based count of headers issued so far.
    public private(set) var nc = 0

    public init(challenge: DigestChallenge) {
        self.challenge = challenge
    }

    /// Builds one `Authorization: Digest ...` value. Pass a fixed `cnonce`
    /// to reproduce a published vector; leave nil for a fresh random one.
    public mutating func header(method: String, uri: String, username: String,
                                password: String, cnonce: String? = nil) -> String {
        nc += 1
        let ncToken = String(format: "%08x", nc)   // 3.2.2: hex, no "0x"
        // The six-field 3.4.1 form is used iff the challenge asked for
        // qop="auth". An ABSENT qop is the RFC 2617 three-field form: a
        // qop/nc/cnonce trio the server never requested is a digest that
        // server cannot even recompute. A present list without "auth" was
        // already refused at DigestChallenge.init (unsupportedQop).
        let useQopAuth = challenge.qop.contains("auth")
        // An empty-string cnonce is a caller-supplied value, not "none".
        let cnonceValue = cnonce ?? (useQopAuth ? Self.randomToken() : "")

        return Self.headerValue(
            algorithm: challenge.algorithm, username: username,
            realm: challenge.realm ?? "", nonce: challenge.nonce ?? "",
            opaque: challenge.opaque, method: method, uri: uri,
            password: password, nc: ncToken, cnonce: cnonceValue,
            qopAuth: useQopAuth)
    }

    /// The whole header for an already-decided field set -- the one place
    /// the response digest is computed. `qopAuth` selects the 3.4.1
    /// six-field form; false gives the RFC 2617 three-field form.
    private static func headerValue(algorithm: DigestAlgorithm, username: String,
                                    realm: String, nonce: String, opaque: String?,
                                    method: String, uri: String, password: String,
                                    nc: String, cnonce: String, qopAuth: Bool) -> String {
        let response: String
        if qopAuth {
            // 3.4.1, qop="auth": the six-field order is normative.
            let a2 = "\(method):\(uri)"                                   // 3.4.3
            response = hash(algorithm,
                            "\(a1(algorithm, username: username, realm: realm, password: password, nonce: nonce, cnonce: cnonce))"
                            + ":\(nonce):\(nc):\(cnonce):auth:\(hash(algorithm, a2))")
        } else {
            // RFC 2617 legacy, no qop: response = H(A1:nonce:H(A2)).
            let a2 = "\(method):\(uri)"
            response = hash(algorithm,
                            "\(a1(algorithm, username: username, realm: realm, password: password, nonce: nonce, cnonce: cnonce))"
                            + ":\(nonce):\(hash(algorithm, a2))")
        }

        // 3.4.5: quoted-string values, escaping is transport only.
        // 3.4: algorithm/qop/nc MUST NOT be quoted; algorithm is echoed
        // exactly as challenged.
        var parts = [
            "username=\"\(qstring(username))\"",
            "realm=\"\(qstring(realm))\"",
            "nonce=\"\(qstring(nonce))\"",
            "uri=\"\(qstring(uri))\"",
            "algorithm=\(algorithm.rawValue)",
            "response=\"\(response)\"",
        ]
        if qopAuth {
            parts.append("qop=auth")
            parts.append("nc=\(nc)")
            parts.append("cnonce=\"\(qstring(cnonce))\"")
        }
        if let opaque { parts.append("opaque=\"\(qstring(opaque))\"") }
        return "Digest " + parts.joined(separator: ", ")
    }

    /// H(A1) -- the hash of the A1 string, ready to enter the response.
    /// 3.4.2 plain form: digest the raw "username:realm:password".
    /// 3.4.2 -sess form: the inner digest becomes the password component,
    /// keyed further by the challenge nonce and this request's cnonce
    /// (the RFC's nonce-prime / cnonce-prime).
    private static func a1(_ algorithm: DigestAlgorithm, username: String,
                           realm: String, password: String, nonce: String,
                           cnonce: String) -> String {
        let base = hash(algorithm, "\(username):\(realm):\(password)")
        switch algorithm {
        case .md5, .sha256:
            return base
        case .md5Sess, .sha256Sess:
            return hash(algorithm, "\(base):\(nonce):\(cnonce)")
        }
    }

    /// 3.2: lowercase hex, most-significant nibble first.
    private static func hash(_ algorithm: DigestAlgorithm, _ string: String) -> String {
        let bytes = Data(string.utf8)
        switch algorithm {
        case .md5, .md5Sess:
            return hex(Insecure.MD5.hash(data: bytes))
        case .sha256, .sha256Sess:
            return hex(SHA256.hash(data: bytes))
        }
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        var out = ""
        out.reserveCapacity(64)
        for byte in bytes { out += String(format: "%02x", byte) }
        return out
    }

    /// RFC 7230 quoted-string: `"` and `\` are backslash-escaped. The
    /// digest always uses the RAW value (3.4.5's unq), never the escaped one.
    private static func qstring(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
             .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// 16 random bytes as lowercase hex -- a fresh cnonce (RFC 7616 3.3
    /// recommends the server-side nonce's construction for cnonce too).
    private static func randomToken() -> String {
        hex(SymmetricKey(size: .init(bitCount: 128)).withUnsafeBytes { Array($0) })
    }
}
