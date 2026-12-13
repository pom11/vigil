import Foundation
import Network
import Security

/// Everything that can go wrong on a device request.
///
/// No case ever carries a password, a Digest response, an Authorization
/// header or a challenge string — the only payloads are a device id, pin
/// fingerprints (hashes of public certificates) and status codes. An
/// `errorDescription` that quoted the wire would be a leak, so these
/// descriptions stay static per case.
public enum DeviceError: Error, Equatable, Sendable {
    /// A fresh challenge rejected this device's credential, or the request
    /// was refused earlier for that reason. Retrying is refused at the
    /// guard, before any socket, until `LockoutGuard.clear`.
    case credentialRejected(deviceId: String)
    /// A fresh 401 arrived but no password is stored for this device in
    /// the Keychain. Thrown BEFORE any credential is sent (there is none)
    /// and the device is NOT marked rejected — a missing secret is a
    /// config problem, not a device response, and the fix is an operator
    /// action (`vigil` password-set for this device id), not a retry.
    case missingCredential(deviceId: String)
    /// A Basic-only challenge arrived over plain HTTP. Basic carries the
    /// password on the wire; this client never sends Basic credentials
    /// over an unencrypted connection, and never sends any credential it
    /// has not just been challenged for.
    case basicOverPlainHTTP
    /// The served certificate hash differs from the configured pin. Hard
    /// error: never downgraded, never retried — a changed pin means a
    /// possible interception, and a device never sees a credential after
    /// it.
    case tlsPinMismatch(expected: String, got: String)
    /// An https device has no `tls_pin` configured. The client refuses to
    /// trust a certificate it has never verified; `fingerprint` is the
    /// value to put into `tls_pin` (trust, then pin — nothing is trusted
    /// silently).
    case tlsUnpinned(fingerprint: String)
    /// The request exceeded its timeout budget.
    case timeout
    /// An HTTP status that is not a success this client returns and not a
    /// 401 it knows how to answer.
    case http(Int)
    /// A `Transfer-Encoding: chunked` body that ended before the last
    /// chunk's terminating CRLF. Named for what actually happened: the
    /// device WAS reachable, it answered, and the answer ran out. Returning
    /// the bytes received so far would be the worse lie — a truncated
    /// VAPIX JSON is the shape a caller would then parse and act on.
    case bodyTruncated
    /// A chunked body whose framing is broken in a way more data cannot
    /// fix (a size line that is not hex, chunk data not closed by CRLF).
    /// Distinct from `.bodyTruncated` because "wait and retry" is the
    /// wrong advice for a device that frames its answers wrongly.
    case bodyMalformed
    /// The device sent more body than this client will hold — the fixed
    /// `DeviceHTTPClient.maxBodyBytes` budget, met or crossed by EITHER
    /// framing: a `Content-Length` that promises or delivers more, or a
    /// chunked stream whose decoded bytes reach the limit (checked the
    /// moment the count is met, never deferred to the terminator).
    /// Deliberately NOT `.bodyTruncated` ("more data might finish it" —
    /// it may, and it still will not be held) and not `.bodyMalformed`
    /// (the framing may be perfectly conformant): the fault is SIZE, and
    /// the honest advice is to look at what endpoint was asked, not at
    /// the network.
    case bodyTooLarge
    /// No usable connection (host/port unreachable, malformed URL, or the
    /// device has no HTTP port).
    case unreachable
}

extension DeviceError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .credentialRejected(let deviceId):
            return "credential for device '\(deviceId)' was rejected; further requests are refused until the lockout guard is cleared"
        case .missingCredential(let deviceId):
            return "no password is stored in the Keychain for device '\(deviceId)'; set it before retrying (nothing was sent to the device)"
        case .basicOverPlainHTTP:
            return "device offered Basic over plain HTTP; credentials are never sent that way"
        case .tlsPinMismatch:
            return "served certificate does not match the configured tls_pin"
        case .tlsUnpinned:
            return "https device has no tls_pin configured; the served fingerprint is reported, nothing is trusted"
        case .timeout:
            return "device request timed out"
        case .http(let status):
            return "device returned HTTP \(status)"
        case .bodyTruncated:
            return "device's chunked response ended before its final chunk; no part of the body is returned"
        case .bodyMalformed:
            return "device's chunked response violates the chunk framing (RFC 9112 7.1); no part of the body is returned"
        case .bodyTooLarge:
            return "device's response reached the \(DeviceHTTPClient.maxBodyBytes)-byte body budget; no part of the body is returned"
        case .unreachable:
            return "device is not reachable"
        }
    }
}

/// One device's HTTP API client: Digest-authenticated GETs, never more than
/// one answer per challenge, with the lockout guard in front of every
/// socket and TLS pinning (TOFU) in front of every credential.
///
/// Why a hand-rolled Network.framework transport instead of URLSession:
/// measured against the loopback fakes, URLSession RE-SENT a request
/// device-side after a 401 challenge round (two arrivals for one `send`),
/// invisible to the caller. For a client whose one hard invariant is
/// "a rejected credential is never re-sent, and the device's failed-login
/// counter is precious", request-count determinism is the API: this
/// transport opens ONE connection per request, writes exactly one
/// request, and a request can therefore only reach a device when
/// `send()` was called. The 1.3 round-trip tests made the same finding
/// about URLSession from the other side and stayed raw for it.
///
/// The request shape is deliberate: EVERY call starts with a plain,
/// unauthenticated request and answers the challenge that comes back.
/// Nothing is cached across calls and no Authorization header is ever
/// re-presented — a re-sent header is exactly the "replayed credential"
/// class of bug that spends a camera's lockout budget, and a real device,
/// like the strict FakeCam, may treat ANY re-presented nonce as a failed
/// login. The cost is one extra 401 round-trip per call; the device's
/// failed-login counter never moves for a correct password.
///
/// Flow (plan Task 1.4, straight-line on purpose — the audit question is
/// "how many Authorization headers can leave?": at most two, and only via
/// the stale branch):
///
///   1. guard.isRejected(id)  -> throw, NO socket opened
///   2. TLS: pin verified during handshake, before any request byte
///   3. plain GET             -> non-401: return / DeviceError.http
///   4. 401 + Digest          -> one answer. 401 again without
///      stale="true"         -> markRejected + credentialRejected.
///                               401 again WITH stale="true" -> exactly one
///      re-answer; a third 401 -> markRejected + credentialRejected.
///   5. 401 + Basic-only over http -> basicOverPlainHTTP (nothing was
///      sent, so the device is NOT marked rejected).
public final class DeviceHTTPClient: Sendable {
    private let device: DeviceConfig
    private let secrets: any SecretStore
    private let gate: LockoutGuard

    /// Whole-request budget, deliberately under 6 s (plan Task 1.4:
    /// unreachable devices are detected fast, not free).
    static let timeoutSeconds: TimeInterval = 5.0

    /// The body a device may get this process to HOLD: 8 MiB, met or
    /// crossed in DECODED bytes. A VAPIX/ISAPI JSON answer is a few KB
    /// even for a large channel list; anything past megabytes on a
    /// control-plane GET is either the wrong endpoint or a wrong device,
    /// and a bounded failure beats an OOM on a phone. Not configurable:
    /// a knob is an invitation to raise it, and the whole point is that
    /// no per-device config can be talked into unbounded memory.
    static let maxBodyBytes = 8 * 1024 * 1024

    public init(device: DeviceConfig, secrets: any SecretStore,
                guard gate: LockoutGuard = .shared) {
        self.device = device
        self.secrets = secrets
        self.gate = gate
    }

    /// GET `path` from this device's HTTP API.
    public func get(_ path: String) async throws -> (Data, HTTPURLResponse) {
        let deviceId = device.id

        // 1. The guard sits before the network: a rejected device never
        // produces a socket.
        if await gate.isRejected(deviceId) {
            throw DeviceError.credentialRejected(deviceId: deviceId)
        }

        let url = try requestURL(path)

        // 3. Plain first request. Never a cached Authorization (see the
        // class comment).
        let first = try await send(path: url, authorization: nil)
        guard first.1.statusCode == 401 else { return try validated(first) }

        // 4/5. One answer per fresh challenge.
        let challenge = try digestChallenge(from: first.1)
        let password = try password()
        let answer = answerHeader(challenge: challenge, target: requestTarget(url),
                                  username: device.username, password: password)
        let second = try await send(path: url, authorization: answer)
        guard second.1.statusCode == 401 else { return try validated(second) }

        // A second 401 means the answer just sent was rejected. Only a
        // stale="true" challenge permits a re-answer, and exactly one:
        // a stale challenge is the server saying "my nonce expired", not
        // "your password is wrong" (RFC 7616 §2.2). Anything else -- a
        // fresh challenge, a malformed one, none at all -- is a rejected
        // credential: mark the device so no later call ever re-sends it.
        let secondHeader = second.1.value(forHTTPHeaderField: "WWW-Authenticate")
        let secondChallenge = try? Self.selectDigestChallenge(header: secondHeader)
        let mayReAnswer = Self.mayReAnswer(
            secondChallengeStale: secondChallenge?.stale ?? false,
            reAnswersUsed: 0)
        guard mayReAnswer, let reChallenge = secondChallenge else {
            try await gate.markRejected(deviceId)
            throw DeviceError.credentialRejected(deviceId: deviceId)
        }
        let reAnswer = answerHeader(challenge: reChallenge, target: requestTarget(url),
                                    username: device.username, password: password)
        let third = try await send(path: url, authorization: reAnswer)
        if third.1.statusCode == 401 {
            // The re-answer was rejected too. That budget is spent.
            try await gate.markRejected(deviceId)
            throw DeviceError.credentialRejected(deviceId: deviceId)
        }
        return try validated(third)
    }

    // MARK: - Decision seams (pure, tested directly)

    /// The re-answer rule, factored out so its truth table is a test case
    /// even though a stale second-401 needs a server that expires nonces
    /// mid-exchange: only a stale challenge may be answered again, and a
    /// stale re-answer is never given a second one.
    static func mayReAnswer(secondChallengeStale stale: Bool, reAnswersUsed: Int) -> Bool {
        stale && reAnswersUsed == 0
    }

    // MARK: - Request shaping

    private func password() throws -> String {
        guard let password = try secrets.password(for: device.id), !password.isEmpty else {
            // Honest error: "unreachable" would send an operator chasing
            // cables when the fix is one Keychain write. Nothing has been
            // sent, so the device is NOT marked rejected.
            throw DeviceError.missingCredential(deviceId: device.id)
        }
        return password
    }

    /// Internal, not private: the IPv6 tests assert the exact URL built
    /// for a zone-id host, which cannot be driven against a loopback fake.
    func requestURL(_ path: String) throws -> URL {
        guard let port = device.httpPort, port > 0 else { throw DeviceError.unreachable }
        let scheme = device.tls ? "https" : "http"
        let normalized = path.hasPrefix("/") ? path : "/" + path
        guard let base = URL(string: "\(scheme)://\(Self.hostAuthority(device.host)):\(port)"),
              let url = URL(string: normalized, relativeTo: base)?.absoluteURL,
              url.host != nil else {
            throw DeviceError.unreachable
        }
        return url
    }

    /// The URL host component for a config host: an IPv6 literal gets
    /// brackets (`fe80::1` -> `[fe80::1]`), because an unbracketed v6 in
    /// `http://fe80::1:8000` parses as host `fe80` and sends a reachable
    /// device to `.unreachable`. An already-bracketed literal is returned
    /// untouched — never double-bracket. A zone id keeps its `%`, which
    /// RFC 6874 §2 permits in a URI host. Purely lexical: validity is the
    /// camera's business, not ours.
    static func hostAuthority(_ host: String) -> String {
        if host.hasPrefix("["), host.hasSuffix("]") { return host }
        return host.contains(":") ? "[" + host + "]" : host
    }

    /// The exact request-target written on the request line. Digest `uri=`
    /// is signed over THIS string, verbatim — a real device (and FakeCam)
    /// rejects a header whose uri differs.
    private func requestTarget(_ url: URL) -> String {
        let path = url.path.isEmpty ? "/" : url.path
        return url.query.map { "\(path)?\($0)" } ?? path
    }

    private func answerHeader(challenge: DigestChallenge, target: String,
                              username: String, password: String) -> String {
        var authorizer = DigestAuthorizer(challenge: challenge)
        return authorizer.header(method: "GET", uri: target,
                                 username: username, password: password)
    }

    /// Parse the 401's challenges. A real 401 can carry SEVERAL
    /// WWW-Authenticate field lines (Axis, some Hikvision firmware: Basic +
    /// Digest MD5 + Digest SHA-256, in any order); this client's transport
    /// hands the collection as ONE comma-joined value (see
    /// Exchange.parseHead), so the value is split on top-level
    /// `Digest`/`Basic` scheme boundaries and every Digest segment is
    /// parsed. The strongest digest we support answers (SHA-256 over MD5);
    /// a Basic segment is never answered over plain HTTP — it is only ever
    /// reported (basicOverPlainHTTP) when NO answerable Digest was offered
    /// and nothing was sent. An unsupported algorithm/qop on a segment that
    /// is the only Digest offered travels up untouched: our incapacity, not
    /// a device event, with no Authorization ever sent past this point.
    private func digestChallenge(from response: HTTPURLResponse) throws -> DigestChallenge {
        let header = response.value(forHTTPHeaderField: "WWW-Authenticate")
        do {
            return try Self.selectDigestChallenge(header: header)
        } catch DigestError.malformedChallenge {
            // Nothing answerable and nothing to diagnose: the same
            // http(401) an unparseable single challenge produced before.
            throw DeviceError.http(401)
        } catch is BasicOverPlainHTTPSignal {
            if !device.tls { throw DeviceError.basicOverPlainHTTP }
            throw DeviceError.http(401)
        }
        // An unsupportedAlgorithm/unsupportedQop propagates untouched:
        // our incapacity, not a device event -- nothing is sent past
        // this point, so the device is NOT marked rejected.
    }

    // MARK: - Challenge collection (pure, tested directly)

    /// Internal signal: Basic was the only scheme offered. Carries no
    /// decision about the transport (that is the instance method's).
    struct BasicOverPlainHTTPSignal: Error {}

    /// Split a joined WWW-Authenticate value into challenge segments at
    /// top-level scheme boundaries. A boundary is a `,` outside any
    /// quoted-string followed (after blanks) by a scheme token we know —
    /// `Digest` or `Basic`, case-insensitively, itself followed only by
    /// blanks, `=`, `,` or end. Parameters of a single challenge (the
    /// commas between `realm=`, `nonce=`, ...) are therefore never split
    /// points unless a parameter value happens to be the literal scheme
    /// word outside quotes, which RFC 7230 tokens exclude (`Digest` with a
    /// trailing space is not a token).
    static func splitChallengeSegments(_ header: String) -> [String] {
        let schemes = ["Digest", "Basic"]
        let scalars = Array(header.unicodeScalars)
        var segments: [String] = []
        var start = 0
        var i = 0
        var inQuote = false
        while i < scalars.count {
            let c = scalars[i]
            if inQuote {
                if c == "\\" { i += 2; continue }
                if c == "\"" { inQuote = false }
            } else if c == "\"" {
                inQuote = true
            } else if c == "," {
                // Probe for a scheme token after blanks.
                var j = i + 1
                while j < scalars.count, scalars[j] == " " || scalars[j] == "\t" { j += 1 }
                for scheme in schemes where matchScheme(scheme, at: j, in: scalars) {
                    let slice = String(String.UnicodeScalarView(scalars[start..<i]))
                        .trimmingCharacters(in: .whitespaces)
                    if !slice.isEmpty { segments.append(slice) }
                    start = j
                    i = j - 1   // resume after the comma; the token re-scans normally
                    break
                }
            }
            i += 1
        }
        let tail = String(String.UnicodeScalarView(scalars[min(start, scalars.count)...]))
            .trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { segments.append(tail) }
        return segments
    }

    /// Does the scheme word (case-insensitive) start at `at`, followed only
    /// by a terminator a scheme may have (blank, '=', ',', end)?
    private static func matchScheme(_ scheme: String, at: Int, in scalars: [Unicode.Scalar]) -> Bool {
        let word = Array(scheme.unicodeScalars)
        guard at + word.count <= scalars.count else { return false }
        for (k, want) in word.enumerated()
        where String(scalars[at + k]).lowercased() != String(want).lowercased() { return false }
        let after = at + word.count
        return after == scalars.count || scalars[after] == " " || scalars[after] == "\t"
            || scalars[after] == "=" || scalars[after] == ","
    }

    /// The scheme word a segment starts with, lowercased, or nil.
    static func scheme(of segment: String) -> String? {
        let word = segment.prefix { $0 != " " && $0 != "\t" && $0 != "=" && $0 != "," }
        let lower = word.lowercased()
        return (lower == "digest" || lower == "basic") ? lower : nil
    }

    /// SHA-256-based digests outrank MD5-based ones; within one hash the
    /// non-sess variant is preferred (equal strength, less state, wider
    /// device support). Returns a rank, higher = stronger.
    static func algorithmRank(_ algorithm: DigestAlgorithm) -> Int {
        switch algorithm {
        case .sha256: return 3
        case .sha256Sess: return 2
        case .md5: return 1
        case .md5Sess: return 0
        }
    }

    /// The one collection rule, in code: answer the strongest answerable
    /// Digest; report a Basic-only answerability to the caller via
    /// BasicOverPlainHTTPSignal; a lone unsupported algorithm/qop (and
    /// nothing answerable) rethrows that diagnosis.
    static func selectDigestChallenge(header: String?) throws -> DigestChallenge {
        guard let header else { throw DigestError.malformedChallenge }
        var best: (rank: Int, challenge: DigestChallenge)?
        var incapacity: DigestError?
        var sawBasic = false
        for segment in splitChallengeSegments(header) {
            switch scheme(of: segment) {
            case "digest":
                do {
                    let challenge = try DigestChallenge(header: segment)
                    let rank = algorithmRank(challenge.algorithm)
                    if best == nil || rank > best!.rank { best = (rank, challenge) }
                } catch let error as DigestError where error != .malformedChallenge {
                    if incapacity == nil { incapacity = error }
                } catch { /* malformed segment: it is not an answerable Digest */ }
            case "basic":
                sawBasic = true
            default:
                break   // unknown scheme: neither answer nor report
            }
        }
        if let best { return best.challenge }
        if let incapacity { throw incapacity }
        if sawBasic { throw BasicOverPlainHTTPSignal() }
        throw DigestError.malformedChallenge
    }

    private func validated(_ result: (Data, HTTPURLResponse)) throws -> (Data, HTTPURLResponse) {
        guard (200..<300).contains(result.1.statusCode) else {
            throw DeviceError.http(result.1.statusCode)
        }
        return result
    }

    // MARK: - Transport: one connection, one request, exactly once

    /// One request on one fresh connection. `Connection: close` on the
    /// wire; the connection object is created here, used here, cancelled
    /// here. Nothing retries at this layer because nothing CAN: there is
    /// no request queue, no connection pool, no retry timer.
    private func send(path url: URL, authorization: String?) async throws -> (Data, HTTPURLResponse) {
        let expectedPin = device.tls ? device.tlsPin.map(TLSPin.normalized) : nil
        let exchange = Exchange(url: url, expectedPin: expectedPin)

        let params: NWParameters
        if device.tls {
            let tls = NWProtocolTLS.Options()
            // The ONLY trust decision: system trust is bypassed
            // (sec_protocol default anchors are irrelevant for cameras
            // with private CAs); the pin is the trust.
            sec_protocol_options_set_verify_block(
                tls.securityProtocolOptions,
                { _, trustRef, complete in
                    exchange.evaluateServerTrust(trustRef, complete: { complete($0) })
                },
                exchange.queue)
            params = NWParameters(tls: tls)
        } else {
            params = .tcp
        }

        guard let host = url.host, let port = url.port,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw DeviceError.unreachable
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
            exchange.queue.async {
                exchange.attach(cont)
                exchange.begin(connection, url: url, target: self.requestTarget(url),
                               authorization: authorization)
            }
        }
    }
}

/// Per-request state for one connection. Every mutation happens on
/// `queue`, so no locks are needed; `resumed` is the exactly-once gate
/// for the single continuation. One class, one response, then cancel.
final class Exchange: @unchecked Sendable {
    let queue: DispatchQueue
    private let url: URL
    private let expectedPin: String?

    private var connection: NWConnection?
    private var timeoutItem: DispatchWorkItem?
    private var pending: CheckedContinuation<(Data, HTTPURLResponse), Error>?
    private var stashed: Result<(Data, HTTPURLResponse), Error>?
    private var resumed = false

    private var buffer = Data()
    private var parsed: (status: Int, headers: [String: String], bodyStart: Int,
                         contentLength: Int?, chunked: Bool)?

    /// The live chunked decode, advanced per receive from its own carried
    /// position (see `ChunkedBody.Cursor`). Owned by THIS Exchange, one
    /// response — the fresh-Exchange-per-request rule above is also what
    /// makes a fresh cursor per request a type-level fact, not a discipline.
    private var chunkCursor = ChunkedBody.Cursor()

    /// A TLS policy decision (pin mismatch / unpinned), remembered so the
    /// surfaced error is the decision, never the generic handshake
    /// failure that follows from refusing it.
    private var pinDecision: DeviceError?

    init(url: URL, expectedPin: String?) {
        self.url = url
        self.expectedPin = expectedPin
        self.queue = DispatchQueue(label: "vigil.device-http")
    }

    /// The per-Exchange body budget. One line from the client's constant
    /// in production; a settable internal (not a computed read) so a test
    /// can give an Exchange its own budget via the seam below.
    private(set) var bodyBudget = DeviceHTTPClient.maxBodyBytes

    /// Test seam: a SMALL budget only, never a large one. The wire tests
    /// that prove the cap's boundary need no 8 MiB fixture because of it.
    /// A budget at or above the production constant is not a cap test —
    /// it is a disabled guard waiting to rot — so it refuses.
    func testingBodyBudget(_ bytes: Int) {
        precondition(bytes > 0 && bytes < DeviceHTTPClient.maxBodyBytes,
                     "testingBodyBudget is for small budgets only")
        bodyBudget = bytes
    }

    func attach(_ cont: CheckedContinuation<(Data, HTTPURLResponse), Error>) {
        if let stashed {
            self.stashed = nil
            cont.resume(with: stashed)
        } else {
            pending = cont
        }
    }

    // Runs on queue.
    func begin(_ connection: NWConnection, url: URL, target: String, authorization: String?) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.queue.async {
                switch state {
                case .ready:
                    self.writeRequest(target: target, authorization: authorization)
                case .failed:
                    self.failWithPinOrUnreachable()
                case .cancelled:
                    self.failWithPinOrUnreachable()
                case .waiting:
                    // Ordinary connectivity stalls surface as .waiting and
                    // earn the full timeout budget (that is how an
                    // unreachable black hole is detected). But a handshake
                    // REFUSED by pin policy also parks here as a
                    // "retryable" failure -- for this client it is
                    // terminal: the decision was made, never retry a
                    // refused pin.
                    if self.pinDecision != nil {
                        self.failWithPinOrUnreachable()
                    }
                default:
                    break   // setup/preparing/ready-already-handled
                }
            }
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.finish(.failure(DeviceError.timeout))
                self.connection?.cancel()
            }
        }
        timeoutItem = item
        queue.asyncAfter(deadline: .now() + DeviceHTTPClient.timeoutSeconds, execute: item)
        connection.start(queue: queue)
    }

    /// sec_protocol_options_set_verify_block body. Decides ONLY on the
    /// configured pin: no pin -> refuse and report the fingerprint (the
    /// TOFU step); mismatch -> hard refuse; match -> proceed.
    func evaluateServerTrust(_ trustRef: sec_trust_t, complete: @escaping (Bool) -> Void) {
        queue.async {
            let trust = sec_trust_copy_ref(trustRef).takeRetainedValue() as! SecTrust
            let certs = (SecTrustCopyCertificateChain(trust) as NSArray?) as? [SecCertificate]
            guard let leaf = certs?.first else {
                self.pinDecision = .unreachable
                complete(false)
                return
            }
            let der = SecCertificateCopyData(leaf) as Data
            let got = TLSPin.fingerprint(der: der)
            guard let expected = self.expectedPin else {
                self.pinDecision = .tlsUnpinned(fingerprint: got)
                complete(false)
                return
            }
            guard TLSPin.matches(expected: expected, got: got) else {
                self.pinDecision = .tlsPinMismatch(expected: expected, got: got)
                complete(false)
                return
            }
            complete(true)
        }
    }

    private func writeRequest(target: String, authorization: String?) {
        let hostport = url.host.map { h in
            url.port.map { p in "\(h):\(p)" } ?? h
        } ?? "localhost"
        var request = "GET \(target) HTTP/1.1\r\n"
        request += "Host: \(hostport)\r\n"
        request += "Accept: */*\r\n"
        request += "Connection: close\r\n"
        request += "User-Agent: vigil/0.1\r\n"
        if let authorization {
            request += "Authorization: \(authorization)\r\n"
        }
        request += "\r\n"
        connection?.send(content: Data(request.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.queue.async {
                if error != nil {
                    self.failWithPinOrUnreachable()
                } else {
                    self.receive()
                }
            }
        })
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            self.queue.async {
                guard !self.resumed else { return }
                if let error {
                    _ = error
                    self.failWithPinOrUnreachable()
                    return
                }
                if let chunk, !chunk.isEmpty {
                    self.buffer.append(chunk)
                }
                if self.completeIfDone() { return }
                if isComplete {
                    // EOF before a full response.
                    if let parsed = self.parsed, parsed.chunked {
                        // One last advance with every byte that arrived. A
                        // stream whose terminator rode in this same batch
                        // is a legitimate success; one that ran out is a
                        // TRUNCATED body and never the short one we hold —
                        // handing back partial VAPIX JSON is how a caller
                        // ends up acting on a device state that was never
                        // reported whole.
                        switch self.chunkCursor.advance(Array(self.buffer[parsed.bodyStart...]),
                                                       maxBodyBytes: self.bodyBudget) {
                        case .complete(let body):
                            self.succeed(status: parsed.status, headers: parsed.headers,
                                         body: body)
                        case .exceedsCap:
                            self.finish(.failure(DeviceError.bodyTooLarge))
                        case .reading, .malformed:
                            self.finish(.failure(DeviceError.bodyTruncated))
                        }
                    } else if let parsed = self.parsed, parsed.contentLength == nil {
                        // Only meaningful if a header had arrived without
                        // Content-Length (body runs to close, per
                        // RFC 9112 §6.3). Bounded too — "runs to close" is
                        // exactly the framing with no promised size, so the
                        // budget is the only limit it has ever had.
                        let body = self.buffer[parsed.bodyStart...]
                        if body.count >= self.bodyBudget {
                            self.finish(.failure(DeviceError.bodyTooLarge))
                        } else {
                            self.succeed(status: parsed.status, headers: parsed.headers,
                                         body: Data(body))
                        }
                    } else {
                        self.finish(.failure(DeviceError.unreachable))
                    }
                    return
                }
                self.receive()
            }
        }
    }

    /// Parse the head as soon as it is complete; finish as soon as the
    /// FRAMING says the body is done — a satisfied `Content-Length` for a
    /// length-framed body, the last chunk for a chunked one. Returns true
    /// when the response is done.
    private func completeIfDone() -> Bool {
        if parsed == nil, let headEnd = Self.findHeadEnd(in: buffer) {
            guard let parsedHead = Self.parseHead(buffer[..<headEnd], url: url) else {
                finish(.failure(DeviceError.unreachable))
                return true
            }
            parsed = (parsedHead.status, parsedHead.headers, headEnd + 4,
                      parsedHead.contentLength, parsedHead.chunked)
            if parsedHead.status == 204 || parsedHead.status == 304 {
                // A status that forbids a body: there is nothing to frame.
                succeed(status: parsedHead.status, headers: parsedHead.headers, body: Data())
                return true
            }
            if parsedHead.contentLength == 0, !parsedHead.chunked {
                succeed(status: parsedHead.status, headers: parsedHead.headers, body: Data())
                return true
            }
        }
        guard let parsed else { return false }

        // The body-budget check for a LENGTH-framed body. The cursor has
        // its own for the chunked path below (decoded bytes, not framed).
        let have = buffer.count - parsed.bodyStart

        if parsed.chunked {
            // Chunk framing decides on its own verdict and a
            // `Content-Length` is IGNORED here (RFC 9112 6.1: a sender that
            // ships both means the transfer-coding, and a length-satisfied
            // read would cut the body at the wrong byte and call it done).
            // The cursor consumes each byte once, from its own carried
            // position; the budget is its decision too — met is exceeded,
            // checked mid-chunk, never deferred to the terminator.
            switch chunkCursor.advance(Array(buffer[parsed.bodyStart...]),
                                       maxBodyBytes: self.bodyBudget) {
            case .complete(let body):
                succeed(status: parsed.status, headers: parsed.headers, body: body)
                return true
            case .exceedsCap:
                // Size is decided before framing: a stream that met the
                // budget fails here even if it would have framed wrongly,
                // or never terminated, next.
                finish(.failure(DeviceError.bodyTooLarge))
                return true
            case .malformed:
                // More bytes cannot fix framing that is already wrong:
                // refuse now rather than spend the timeout budget.
                finish(.failure(DeviceError.bodyMalformed))
                return true
            case .reading:
                break   // a valid prefix: keep receiving
            }
            return false
        }

        if have >= bodyBudget {
            // A body that has DELIVERED the budget is too large whatever
            // the header promised. Checked BEFORE the promise, below, so
            // "delivered more than the limit" can never be talked into
            // looking like a truncation.
            finish(.failure(DeviceError.bodyTooLarge))
            return true
        }

        if let contentLength = parsed.contentLength {
            if contentLength >= bodyBudget {
                // A length that PROMISES the budget or more is refused
                // unread — the promise alone is the decision. A device
                // streaming 8 MiB to a control-plane GET has already told
                // us all we are entitled to act on; waiting to confirm it
                // byte by byte spends memory to prove a stated fact.
                finish(.failure(DeviceError.bodyTooLarge))
                return true
            }
            if have >= contentLength {
                let body = buffer[parsed.bodyStart..<(parsed.bodyStart + contentLength)]
                succeed(status: parsed.status, headers: parsed.headers, body: Data(body))
                return true
            }
        }
        return false
    }

    private func succeed(status: Int, headers: [String: String], body: Data) {
        guard let response = HTTPURLResponse(url: url, statusCode: status,
                                             httpVersion: "HTTP/1.1",
                                             headerFields: headers) else {
            finish(.failure(DeviceError.unreachable))
            return
        }
        finish(.success((body, response)))
        connection?.cancel()
    }

    private func failWithPinOrUnreachable() {
        finish(.failure(pinDecision ?? DeviceError.unreachable))
    }

    /// Exactly-once resume, queue-serialized. Stashes if the
    /// continuation has not attached yet (fast-failure race).
    private func finish(_ result: Result<(Data, HTTPURLResponse), Error>) {
        guard !resumed else { return }
        resumed = true
        timeoutItem?.cancel()
        if let pending {
            self.pending = nil
            pending.resume(with: result)
        } else {
            stashed = result
        }
    }

    // MARK: - Wire parsing

    private static func findHeadEnd(in data: Data) -> Data.Index? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else { return nil }
        var i = bytes.startIndex
        while i + 3 < bytes.endIndex {
            if bytes[i] == 13, bytes[i + 1] == 10, bytes[i + 2] == 13, bytes[i + 3] == 10 {
                return i
            }
            i += 1
        }
        return nil
    }

    /// The head parse. `chunked` is the framing verdict for the body: true
    /// only when `Transfer-Encoding` names `chunked` and nothing else (see
    /// `isChunked`). `contentLength` is still reported when present — a
    /// sender that ships both is broken, and the caller decides which
    /// framing wins (RFC 9112 6.1: Transfer-Encoding does).
    private static func parseHead(_ head: Data, url: URL)
        -> (status: Int, headers: [String: String], contentLength: Int?, chunked: Bool)? {
        guard let text = String(data: head, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard lines.count >= 2 else { return nil }
        let statusParts = lines[0].split(separator: " ", maxSplits: 2)
        guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/"),
              let status = Int(statusParts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name] {
                // RFC 9112 5.2: repeated field lines are equivalent to one
                // line whose value is the originals comma-joined. This is
                // the ONLY place a multi-challenge 401 becomes visible --
                // value(forHTTPHeaderField:) of the HTTPURLResponse built
                // from this dict then hands the joined string to the
                // challenge collector.
                headers[name] = existing + ", " + value
            } else {
                headers[name] = value
            }
        }
        let contentLength = headers["content-length"].flatMap(Int.init)
        let chunked = Self.isChunked(transferEncoding: headers["transfer-encoding"])
        if headers["transfer-encoding"] != nil, !chunked {
            // A coding this client cannot undo (`gzip`, a vendor token):
            // the pre-1.4d refusal, unchanged. Reading those bytes as the
            // body would hand back something that is not the body.
            return nil
        }
        return (status, headers, contentLength, chunked)
    }

    /// The one Transfer-Encoding rule: a body is chunked only when the
    /// coding list names `chunked` and NOTHING ELSE (RFC 9112 6.1 lists
    /// codings innermost-first, so `gzip, chunked` means the payload under
    /// the chunking is gzip — and this client has no gzip decoder).
    /// Case-insensitive token match, blank-tolerant, and a repeated
    /// `Transfer-Encoding: chunked` field line — which arrives comma-joined,
    /// RFC 9112 5.2 — is accepted: the same coding twice decodes as once,
    /// and refusing it would send a reachable Axis to `.unreachable`, the
    /// exact failure this card exists to remove.
    static func isChunked(transferEncoding: String?) -> Bool {
        guard let transferEncoding else { return false }
        let codings = transferEncoding.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        return !codings.isEmpty && codings.allSatisfy { $0 == "chunked" }
    }
}
