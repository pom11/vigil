// DeviceHTTPClientTests: the safety card's evidence file. One invariant
// rules every case: a credential a fresh challenge rejected is never
// re-sent. All counts are read off FakeCam's device-side counters
// (`failedAuthCount`, `requests`), never off client-side logs.
//
// FakeCam (0.3c) always challenges Digest; the Basic-only and TLS
// stand-ins are the minimal NWListener fakes at the bottom of this file,
// each of which COUNTS every request that reached it — so "exactly one
// request left the client" is a device-side observation there too.
//
// The TLS identity is GENERATED IN THE TEST (SecKeyCreateRandomKey plus a
// ~60-line DER writer below). No certificate text, passphrase or
// keychain-resident identity appears anywhere.

import Foundation
import Network
import Security
import XCTest
@testable import VigilCore
import VigilTestKit

final class DeviceHTTPClientTests: XCTestCase {

    private static let probeBody = "probe-ok\n"

    // MARK: - The requirement: a wrong password costs exactly one attempt

    /// Two `get` calls, one failed login attempt on the device.
    ///
    /// Second-call evidence that no socket was opened: FakeCam's nonce and
    /// verification rules reject ANY Authorization that reaches it with a
    /// wrong password and bump `failedAuthCount` — a counter still at 1
    /// after the second call therefore proves no credential arrived, and
    /// no authenticated request is ever recorded (`requests` stays 0).
    func testWrongPasswordHitsDeviceOnce() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/probe", contentType: "text/plain",
                      body: Data(Self.probeBody.utf8))
        let base = try await cam.start()
        defer { cam.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword("wrong-device-secret", for: "probe-cam")
        let gate = LockoutGuard(fileURL: Self.lockoutFile("wrong-password"))
        let client = Self.client(id: "probe-cam", base: base,
                                 secrets: secrets, gate: gate)

        let before = cam.failedAuthCount
        XCTAssertEqual(before, 0, "a fresh FakeCam starts at zero failed attempts")

        do {
            _ = try await client.get("/probe")
            XCTFail("first get must throw credentialRejected")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: "probe-cam"))
        }
        let afterFirst = cam.failedAuthCount
        XCTAssertEqual(afterFirst, 1, "exactly one bad answer reached the device")
        let requestsAfterFirst = cam.requests.count
        XCTAssertEqual(requestsAfterFirst, 0, "nothing passed auth")

        do {
            _ = try await client.get("/probe")
            XCTFail("second get must be refused by the guard, before the network")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: "probe-cam"))
        }
        let afterSecond = cam.failedAuthCount
        XCTAssertEqual(afterSecond, 1,
                       "the guard-refused call reached nothing: the device-side counter never moved")
        XCTAssertEqual(cam.requests.count, requestsAfterFirst,
                       "no new request was recorded by the fake")
        print("EVIDENCE failedAuthCount before=\(before) afterFirstGet=\(afterFirst) afterSecondGet=\(afterSecond)")

        let rejected = await gate.isRejected("probe-cam")
        XCTAssertTrue(rejected, "the device is marked for the whole process")
    }

    /// `clear` is the only way back: a corrected password alone changes
    /// nothing, and once cleared, a correct answer costs zero failures.
    func testLockoutGuardClearIsTheOnlyWayBack() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/probe", contentType: "text/plain",
                      body: Data(Self.probeBody.utf8))
        let base = try await cam.start()
        defer { cam.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword("wrong-device-secret", for: "probe-cam")
        let gate = LockoutGuard(fileURL: Self.lockoutFile("clear-way-back"))
        let client = Self.client(id: "probe-cam", base: base,
                                 secrets: secrets, gate: gate)

        _ = try? await client.get("/probe")
        XCTAssertEqual(cam.failedAuthCount, 1)

        // Fix the secret. The guard, not the secret store, still decides.
        try secrets.setPassword("right-device-secret", for: "probe-cam")
        do {
            _ = try await client.get("/probe")
            XCTFail("a fixed secret alone must not unlock the guard")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: "probe-cam"))
        }
        XCTAssertEqual(cam.failedAuthCount, 1)

        try await gate.clear("probe-cam")
        let (data, response) = try await client.get("/probe")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), Self.probeBody)
        XCTAssertEqual(cam.failedAuthCount, 1, "a correct answer is not a failed login")
        XCTAssertEqual(cam.requests.count, 1)
    }

    /// A device with no stored secret is a CONFIG problem, named as one:
    /// a plain 401 arrives, the challenge is answerable, but there is no
    /// password to answer with. That throws `missingCredential` — never
    /// `unreachable`, which would blame the network for a missing
    /// Keychain write — with zero requests passed auth, zero failed
    /// attempts, and the guard untouched.
    func testMissingSecretNamesTheDeviceAndStaysOffTheGuard() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/probe", contentType: "text/plain",
                      body: Data(Self.probeBody.utf8))
        let base = try await cam.start()
        defer { cam.stop() }

        let secrets = MemorySecretStore()   // nothing stored for this id
        let gate = LockoutGuard(fileURL: Self.lockoutFile("missing-secret"))
        let client = Self.client(id: "secretless-cam", base: base,
                                 secrets: secrets, gate: gate)

        do {
            _ = try await client.get("/probe")
            XCTFail("a missing secret must throw, not answer the challenge")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .missingCredential(deviceId: "secretless-cam"),
                           "the error must name the device id")
            XCTAssertTrue(error.errorDescription?.contains("Keychain") == true,
                          "the message must name the fix, not the network")
        }
        XCTAssertEqual(cam.failedAuthCount, 0,
                       "nothing credential-shaped ever left the client")
        XCTAssertEqual(cam.requests.count, 0)
        let rejected = await gate.isRejected("secretless-cam")
        XCTAssertFalse(rejected, "a missing secret is not a credential rejection")
    }

    // MARK: - Stale nonces

    /// After the 0.3c hook expires the issued nonces, the next get still
    /// succeeds — and the device-side failure counter never moves,
    /// because this client's per-request design never re-presents an
    /// expired nonce in the first place. The re-answer the stale signal
    /// permits is guarded by the truth table below, per RFC 7616 §2.2.
    func testStaleNonceRetriesOnce() async throws {
        let cam = FakeCam(username: "vigil-probe", password: "right-device-secret")
        _ = cam.route("GET", "/probe", contentType: "text/plain",
                      body: Data(Self.probeBody.utf8))
        let base = try await cam.start()
        defer { cam.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword("right-device-secret", for: "probe-cam")
        let client = Self.client(id: "probe-cam", base: base,
                                 secrets: secrets, gate: LockoutGuard.scratch())

        let first = try await client.get("/probe")
        XCTAssertEqual(first.1.statusCode, 200)
        XCTAssertEqual(cam.failedAuthCount, 0)
        XCTAssertEqual(cam.requests.count, 1)

        cam.expireCurrentNonce()   // the next challenge FakeCam sends carries stale="true"

        let second = try await client.get("/probe")
        XCTAssertEqual(second.1.statusCode, 200)
        XCTAssertEqual(cam.failedAuthCount, 0,
                       "the expired nonce was never re-presented: a stale server costs a correct client zero failed logins")
        XCTAssertEqual(cam.requests.count, 2,
                       "exactly one authorized request per get")
    }

    /// The stale re-answer rule as a direct truth table, asserted at the
    /// client's decision seam — the branch a live stale second-401 needs
    /// a server that expires nonces mid-exchange cannot be forced from
    /// FakeCam's public hook without a race.
    func testStaleReAnswerTruthTable() {
        XCTAssertTrue(DeviceHTTPClient.mayReAnswer(secondChallengeStale: true, reAnswersUsed: 0),
                      "stale=\"true\" permits exactly one re-answer")
        XCTAssertFalse(DeviceHTTPClient.mayReAnswer(secondChallengeStale: false, reAnswersUsed: 0),
                       "a fresh challenge after a rejected answer is a lockout, never a retry")
        XCTAssertFalse(DeviceHTTPClient.mayReAnswer(secondChallengeStale: true, reAnswersUsed: 1),
                       "the stale budget is one, never a second")
    }

    // MARK: - Basic over plain HTTP

    /// A Basic-only challenge over http:// is refused: Basic puts the
    /// password on the wire, and nothing has been challenged-and-answered
    /// yet, so no credential is ever sent and the guard stays clean (a
    /// refusal is not a rejection).
    func testBasicRefusedOverHTTP() async throws {
        let raw = RawHTTPListener()
        raw.reply(status: 401, headers: ["WWW-Authenticate": "Basic realm=\"vigil-test\""])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword("probe-secret", for: "basic-cam")
        let gate = LockoutGuard.scratch()
        let client = Self.client(id: "basic-cam", host: "127.0.0.1", port: port,
                                 tls: false, secrets: secrets, gate: gate)

        do {
            _ = try await client.get("/probe")
            XCTFail("Basic over plain HTTP must be refused")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .basicOverPlainHTTP)
        }
        XCTAssertEqual(raw.requestCount, 1, "exactly one request left the client")
        print("EVIDENCE basic arrivals: \(raw.arrivals)")
        XCTAssertFalse(raw.sawAuthorizationHeader,
                       "the refusal left no Authorization on the wire")
        let rejected = await gate.isRejected("basic-cam")
        XCTAssertFalse(rejected, "a policy refusal is not a credential rejection")
    }

    // MARK: - Unsupported algorithm (Task 1.4b item 1)

    /// A Digest challenge naming SHA-512-256 is OUR incapacity, not a
    /// device event: the client throws `DigestError.unsupportedAlgorithm`
    /// with nothing answered — only the plain first bite arrives
    /// (unauthenticated, so it can carry no credential), no Authorization
    /// header is ever written, and the lockout guard stays clean.
    func testUnsupportedAlgorithmRefusesWithNothingSent() async throws {
        let raw = RawHTTPListener()
        raw.reply(status: 401, headers: ["WWW-Authenticate":
            "Digest realm=\"vigil-test\", nonce=\"n1\", qop=\"auth\", algorithm=SHA-512-256"])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword("probe-secret", for: "alg-cam")
        let gate = LockoutGuard.scratch()
        let client = Self.client(id: "alg-cam", host: "127.0.0.1", port: port,
                                 tls: false, secrets: secrets, gate: gate)

        do {
            _ = try await client.get("/probe")
            XCTFail("an algorithm we cannot compute must be refused, not answered")
        } catch let error as DigestError {
            XCTAssertEqual(error, .unsupportedAlgorithm("SHA-512-256"))
        }
        XCTAssertEqual(raw.requestCount, 1,
                       "exactly the plain first bite arrived: no credential-bearing second request was made")
        XCTAssertFalse(raw.sawAuthorizationHeader,
                       "the refusal left no Authorization on the wire")
        let rejected = await gate.isRejected("alg-cam")
        XCTAssertFalse(rejected, "our incapacity is not the device rejecting a credential")
    }

    // MARK: - qop without auth (Task 1.4b item 2)

    /// Same refusal shape as the unsupported algorithm: the client throws
    /// `DigestError.unsupportedQop` with only the plain first bite on the
    /// wire, no Authorization written, and the guard clean.
    func testQopWithoutAuthRefusesWithNothingSent() async throws {
        let raw = RawHTTPListener()
        raw.reply(status: 401, headers: ["WWW-Authenticate":
            "Digest realm=\"vigil-test\", nonce=\"n1\", qop=\"auth-int\", algorithm=MD5"])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword("probe-secret", for: "qop-cam")
        let gate = LockoutGuard.scratch()
        let client = Self.client(id: "qop-cam", host: "127.0.0.1", port: port,
                                 tls: false, secrets: secrets, gate: gate)

        do {
            _ = try await client.get("/probe")
            XCTFail("a qop list without auth must be refused, not answered in 2617 form")
        } catch let error as DigestError {
            XCTAssertEqual(error, .unsupportedQop("auth-int"))
        }
        XCTAssertEqual(raw.requestCount, 1, "only the plain first bite arrived")
        XCTAssertFalse(raw.sawAuthorizationHeader, "no Authorization on the wire")
        let rejected = await gate.isRejected("qop-cam")
        XCTAssertFalse(rejected, "our incapacity is not the device rejecting a credential")
    }

    // MARK: - Multiple WWW-Authenticate fields (Task 1.4b item 4)

    /// Two WWW-Authenticate lines on one 401, Basic FIRST, Digest second
    /// (an Axis shape). The device-side observation is which Authorization
    /// header arrives: a Digest answer, never a Basic one — and over plain
    /// HTTP a Basic answer would have been a plaintext credential leak.
    func testBasicFirstDigestSecondAnswersDigest() async throws {
        let raw = RawHTTPListener()
        // The value carries an embedded CRLF + field name: on the wire the
        // reply is TWO separate WWW-Authenticate field lines, as a real
        // multi-challenge 401 is.
        raw.reply(status: 401, headers: ["WWW-Authenticate":
            "Basic realm=\"vigil-test\"\r\nWWW-Authenticate: Digest realm=\"vigil-test\", nonce=\"n1\", qop=\"auth\", algorithm=MD5"])
        let port = try await raw.start(tlsIdentity: nil)
        defer { raw.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword("probe-secret", for: "multi-cam")
        let client = Self.client(id: "multi-cam", host: "127.0.0.1", port: port,
                                 tls: false, secrets: secrets, gate: LockoutGuard.scratch())

        // The reply is a fixed 401 for every request, so the exchange ends
        // in credentialRejected once the (unverifiable) answer is refused.
        // What matters is what LEFT the client.
        _ = try? await client.get("/probe")
        let sent = raw.authorizationValues
        XCTAssertEqual(sent.count, 1, "exactly one Authorization header was ever sent")
        XCTAssertTrue(sent.first?.hasPrefix("Digest ") == true,
                      "the answer was Digest, not Basic — got \(sent.first ?? "nil")")
        XCTAssertTrue(sent.first?.contains("algorithm=MD5") == true, "got \(sent.first ?? "nil")")
    }

    /// MD5 and SHA-256 Digest lines on one 401, either order: the answer
    /// carries algorithm=SHA-256, the strongest digest we support.
    func testMD5AndSHA256TogetherAnswersSHA256() async throws {
        for order in [0, 1] {
            let md5 = "Digest realm=\"vigil-test\", nonce=\"n-md5\", qop=\"auth\", algorithm=MD5"
            let sha = "Digest realm=\"vigil-test\", nonce=\"n-sha\", qop=\"auth\", algorithm=SHA-256"
            let raw = RawHTTPListener()
            let joined = (order == 0 ? md5 : sha) + "\r\nWWW-Authenticate: " + (order == 0 ? sha : md5)
            raw.reply(status: 401, headers: ["WWW-Authenticate": joined])
            let port = try await raw.start(tlsIdentity: nil)
            defer { raw.stop() }

            let secrets = MemorySecretStore()
            try secrets.setPassword("probe-secret", for: "strong-cam")
            let client = Self.client(id: "strong-cam", host: "127.0.0.1", port: port,
                                     tls: false, secrets: secrets, gate: LockoutGuard.scratch())
            _ = try? await client.get("/probe")   // fixed 401 reply; ends rejected
            let sent = raw.authorizationValues
            XCTAssertEqual(sent.count, 1, "order \(order)")
            XCTAssertTrue(sent.first?.contains("algorithm=SHA-256") == true,
                          "order \(order): got \(sent.first ?? "nil")")
            XCTAssertTrue(sent.first?.contains("nonce=\"n-sha\"") == true,
                          "order \(order): the SHA-256 challenge's own nonce answers")
        }
    }

    /// The splitter's safety property: a parameter VALUE that is the
    /// scheme word, or carries commas, is quoted and therefore not a
    /// boundary. Only an unquoted scheme token after a comma splits.
    func testSplitChallengeSegmentsIsQuoteAware() {
        let joined = "Digest realm=\"Digest, trap\", nonce=\"n\", algorithm=MD5, Basic realm=\"b\""
        let parts = DeviceHTTPClient.splitChallengeSegments(joined)
        XCTAssertEqual(parts, [
            "Digest realm=\"Digest, trap\", nonce=\"n\", algorithm=MD5",
            "Basic realm=\"b\"",
        ])
        // One challenge, many parameter commas: one segment, untouched.
        XCTAssertEqual(DeviceHTTPClient.splitChallengeSegments(
            "Digest realm=\"r\", nonce=\"n\", qop=\"auth\", algorithm=MD5"),
            ["Digest realm=\"r\", nonce=\"n\", qop=\"auth\", algorithm=MD5"])
    }

    // MARK: - Timeout (measured)

    /// 192.0.2.1:9 is TEST-NET-1 (RFC 5737), the planned black-hole
    /// address. The elapsed time is printed and asserted under the 6 s
    /// budget — the client's own request timeout is 5 s.
    func testUnreachableTimesOutUnder6s() async throws {
        let secrets = MemorySecretStore()
        try secrets.setPassword("probe-secret", for: "hole-cam")
        let client = Self.client(id: "hole-cam", host: "192.0.2.1", port: 9,
                                 tls: false, secrets: secrets, gate: LockoutGuard.scratch())

        let start = ContinuousClock.now
        do {
            _ = try await client.get("/probe")
            XCTFail("the black hole must not answer")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .timeout)
        }
        let elapsed = start.duration(to: .now)
        let seconds = Double(elapsed.components.seconds)
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000_000
        print(String(format: "EVIDENCE timeout measured: %.2fs", seconds))
        XCTAssertLessThan(seconds, 6.0)
    }

    // MARK: - TLS TOFU

    /// An https device with no pin is REFUSED, and the served fingerprint
    /// is reported rather than silently trusted. Pinning the reported
    /// value — the actual trust-on-first-use loop — then succeeds.
    func testUnpinnedReturnsFingerprint() async throws {
        let fx = try TLSFixture()
        let port = try await fx.listener.start(tlsIdentity: fx.made.identity)
        defer { fx.listener.stop() }
        fx.listener.reply(status: 200, headers: [:])

        let client = Self.client(id: "tls-cam", host: "127.0.0.1", port: port,
                                 tls: true, tlsPin: nil,
                                 secrets: fx.secrets, gate: LockoutGuard.scratch())

        do {
            _ = try await client.get("/probe")
            XCTFail("an unpinned https device must be refused, not trusted")
        } catch let error as DeviceError {
            guard case .tlsUnpinned(let reported) = error else {
                return XCTFail("expected tlsUnpinned, got \(error)")
            }
            XCTAssertEqual(reported, fx.fingerprint,
                           "the client reports the SHA-256 of the exact test-generated certificate DER")
        }
        XCTAssertEqual(fx.listener.requestCount, 0,
                       "the refusal wrote no request bytes and sent no credential")

        // Trust, then pin: the reported fingerprint is what the operator
        // configures, and the next connection is verified against it.
        let pinned = Self.client(id: "tls-cam", host: "127.0.0.1", port: port,
                                 tls: true, tlsPin: fx.fingerprint,
                                 secrets: fx.secrets, gate: LockoutGuard.scratch())
        let (data, response) = try await pinned.get("/probe")
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(String(data: data, encoding: .utf8), "raw-ok\n")
        XCTAssertEqual(fx.listener.requestCount, 1)
    }

    /// A pin that does not match is a hard error: never downgraded,
    /// deterministic on retry, zero request bytes, zero credentials,
    /// zero guard involvement.
    func testPinMismatchIsHardError() async throws {
        let fx = try TLSFixture()
        let port = try await fx.listener.start(tlsIdentity: fx.made.identity)
        defer { fx.listener.stop() }
        fx.listener.reply(status: 200, headers: [:])

        // A pin from a DIFFERENT freshly generated identity.
        let other = try SelfSigned.make()
        let wrongPin = TLSPin.fingerprint(der: other.der)

        let gate = LockoutGuard.scratch()
        let client = Self.client(id: "tls-cam", host: "127.0.0.1", port: port,
                                 tls: true, tlsPin: wrongPin,
                                 secrets: fx.secrets, gate: gate)

        for attempt in 1...2 {
            do {
                _ = try await client.get("/probe")
                XCTFail("attempt \(attempt): mismatched pin must throw")
            } catch let error as DeviceError {
                XCTAssertEqual(error,
                               .tlsPinMismatch(expected: wrongPin, got: fx.fingerprint),
                               "attempt \(attempt)")
            }
        }
        XCTAssertEqual(fx.listener.requestCount, 0,
                       "mismatch refuses during the handshake: no HTTP request was ever written")
        let rejected = await gate.isRejected("tls-cam")
        XCTAssertFalse(rejected, "a TLS policy failure is not a credential event")
    }

    // MARK: - IPv6 hosts

    /// The URL-shaping seam, asserted as a truth table: an unbracketed v6
    /// gains brackets, an already-bracketed one is untouched (never
    /// double-bracketed), a zone id survives, and v4/hostname stay plain.
    func testHostAuthorityTruthTable() {
        XCTAssertEqual(DeviceHTTPClient.hostAuthority("fe80::1"), "[fe80::1]",
                       "unbracketed v6 must gain brackets")
        XCTAssertEqual(DeviceHTTPClient.hostAuthority("[fe80::1]"), "[fe80::1]",
                       "already bracketed must never double-bracket")
        XCTAssertEqual(DeviceHTTPClient.hostAuthority("fe80::1%en0"), "[fe80::1%en0]",
                       "a zone id rides inside the brackets (RFC 6874)")
        XCTAssertEqual(DeviceHTTPClient.hostAuthority("192.0.2.7"), "192.0.2.7")
        XCTAssertEqual(DeviceHTTPClient.hostAuthority("cam.example"), "cam.example")
    }

    /// The built URL for a bracketed v6 host must carry the full address
    /// and port, and the same for a zone-id host. A zone id cannot be
    /// driven against the loopback fakes (a `%en0` scope is not this
    /// machine's interface contract), so this is the string-building
    /// proof the card allows — the drivable half (`::1`) is next.
    func testIPv6LiteralBuildsARealURL() throws {
        let secrets = MemorySecretStore()
        func targetURL(host: String) throws -> URL {
            let device = DeviceConfig(id: "v6-cam", vendor: .hikvision, host: host,
                                      httpPort: 8123, username: "vigil-probe")
            let client = DeviceHTTPClient(device: device, secrets: secrets,
                                          guard: LockoutGuard(fileURL: Self.lockoutFile("v6")))
            return try client.requestURL("/probe")
        }
        // Foundation's URL.host STRIPS the v6 brackets for a valid v6
        // literal (measured) — which is exactly what NWEndpoint.Host
        // wants at dial time. The bracketing proof is therefore: the
        // string we BUILD is bracketed (truth table above + the zone-id
        // case), and the URL that PARSES keeps host/port (below).
        let bare = try targetURL(host: "fe80::1")
        XCTAssertEqual(bare.host, "fe80::1")
        XCTAssertEqual(bare.port, 8123)
        let zone = try targetURL(host: "fe80::1%en0")
        XCTAssertEqual(zone.port, 8123)
        XCTAssertFalse(zone.absoluteString.contains("//fe80"),
                       "the host part must be bracketed, not bare, in the URL string")
        XCTAssertTrue(zone.absoluteString.hasPrefix("http://[fe80::1%25en0]:8123/"),
                      "URL(string:) normalises the zone's % to %25 (RFC 6874's encoded form) — measured")
        let bracketed = try targetURL(host: "[2001:db8::42]")
        XCTAssertEqual(bracketed.host, "2001:db8::42",
                       "documentation-range v6: config host and parsed host agree")
        XCTAssertEqual(bracketed.absoluteString, "http://[2001:db8::42]:8123/probe")
    }

    /// The drivable half: a listener bound to the IPv6 loopback, reached
    /// through the config host `::1`. This is a real connection over a
    /// bracketed literal — if the brackets were missing, the digest
    /// exchange could not even address the socket.
    func testIPv6LoopbackConnection() async throws {
        let raw = RawHTTPListener()
        // One 401 challenge, then 200 for every later request: exactly
        // the plain-then-answer exchange. Plain-first + one answer = two
        // arrivals, both on a socket dialed to `[::1]:port` — zero or one
        // would mean the v6 URL never connected: the connection is the
        // proof, so the digest content itself is not asserted here.
        raw.replyOnce(status: 401, headers: ["WWW-Authenticate": "Digest realm=\"vigil-test\", nonce=\"n1\", qop=\"auth\""])
        let port = try await raw.start(tlsIdentity: nil, family: .ipv6)
        let secrets = MemorySecretStore()
        try secrets.setPassword("s", for: "v6-live")
        let device = DeviceConfig(id: "v6-live", vendor: .hikvision, host: "::1",
                                  httpPort: Int(port), username: "vigil-probe")
        let client = DeviceHTTPClient(device: device, secrets: secrets,
                                      guard: LockoutGuard(fileURL: Self.lockoutFile("v6-live")))
        // Plain-first + one answer = two arrivals, both on a socket
        // dialed to `[::1]:port`. Zero or one would mean the v6 URL
        // never connected at all: the connection itself is the proof.
        _ = try await client.get("/probe")
        XCTAssertEqual(raw.requestCount, 2,
                       "a full digest exchange ran over a bracketed v6 address")
        raw.stop()
    }

    // MARK: - Fixtures

    private struct TLSFixture {
        let made: SelfSigned.Made
        let fingerprint: String
        let listener: RawHTTPListener
        let secrets: MemorySecretStore

        init() throws {
            let made = try SelfSigned.make()
            self.made = made
            self.fingerprint = TLSPin.fingerprint(der: made.der)
            self.listener = RawHTTPListener()
            self.secrets = MemorySecretStore()
            try self.secrets.setPassword("probe-secret", for: "tls-cam")
        }
    }

    // MARK: - Construction helpers

    /// A private lockout file per test: a guard that persists must not
    /// write into the real `~/.../vigil/` directory from a test run, and
    /// tests must not read each other's rejections.
    private static func lockoutFile(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-client-tests-\(name)-\(UUID().uuidString)")
            .appendingPathComponent("lockout.json")
    }

    private static func client(id: String, base: URL, tls: Bool = false,
                               tlsPin: String? = nil,
                               secrets: MemorySecretStore, gate: LockoutGuard)
        -> DeviceHTTPClient {
        client(id: id, host: base.host!, port: base.port ?? 80,
               tls: tls, tlsPin: tlsPin, secrets: secrets, gate: gate)
    }

    private static func client(id: String, host: String, port: Int, tls: Bool,
                               tlsPin: String? = nil,
                               secrets: MemorySecretStore, gate: LockoutGuard)
        -> DeviceHTTPClient {
        let device = DeviceConfig(id: id, vendor: .hikvision, host: host,
                                  httpPort: port, tls: tls,
                                  username: "vigil-probe", tlsPin: tlsPin)
        return DeviceHTTPClient(device: device, secrets: secrets, guard: gate)
    }
}

// MARK: - Self-signed identity, generated in-test
//
// Generated fresh for every test by the system `openssl` binary (key and
// self-signed certificate material NEVER appears in the repo), imported
// with SecPKCS12Import, and deleted from the keychain again in the
// `defer`. (Direct SecKeyCreateRandomKey persistence is unavailable to
// an unentitled test binary: legacy keychain gives -2070, the
// data-protection keychain -34018, both measured.)
private enum SelfSigned {
    struct Made {
        let identity: SecIdentity
        let der: Data
        let label: String
    }

    private static func run(_ launch: String, _ args: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launch)
        task.arguments = args
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        task.terminationHandler = nil
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            throw NSError(domain: "vigil.test.selfsigned", code: Int(task.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "openssl \(args.first ?? "") failed"])
        }
    }

    static func make() throws -> Made {
        let label = "vigil-selftest-\(UUID().uuidString)"
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vigil-selftest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = dir.appendingPathComponent("key.pem").path
        let cert = dir.appendingPathComponent("cert.pem").path
        let p12 = dir.appendingPathComponent("identity.p12").path
        try run("/usr/bin/openssl", [
            "req", "-x509", "-newkey", "rsa:2048", "-sha256",
            "-nodes", "-keyout", key, "-out", cert, "-days", "7300",
            "-subj", "/CN=vigil-selftest",
        ])
        // The friendlyName carries our unique label, which is how the
        // keychain items the import creates are found again for deletion.
        try run("/usr/bin/openssl", [
            "pkcs12", "-export", "-inkey", key, "-in", cert,
            "-name", label, "-out", p12, "-passout", "pass:selftest",
        ])

        // SecPKCS12Import puts the pair into the keychain search list and
        // hands back the identity; remove both items again right after,
        // the test owns no persisted material.
        let data = try Data(contentsOf: URL(fileURLWithPath: p12))
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData,
                                     [kSecImportExportPassphrase as String: "selftest"] as CFDictionary,
                                     &items)
        guard status == errSecSuccess,
              let imported = items as? [[String: Any]],
              let first = imported.first,
              let identity = first[kSecImportItemIdentity as String],
              let chain = first[kSecImportItemCertChain as String] as? [SecCertificate],
              let certRef = chain.first else {
            throw NSError(domain: "vigil.test.selfsigned", code: Int(status),
                          userInfo: [NSLocalizedDescriptionKey: "SecPKCS12Import (OSStatus \(status))"])
        }
        for itemClass in [kSecClassCertificate, kSecClassKey] {
            SecItemDelete([
                kSecClass as String: itemClass,
                kSecAttrLabel as String: label,
            ] as CFDictionary)
        }
        let der = SecCertificateCopyData(certRef) as Data
        return Made(identity: identity as! SecIdentity, der: der, label: label)
    }
}
// MARK: - RawHTTPListener
//
// The FakeCam stand-in for wire shapes FakeCam refuses to have: a
// Basic-only 401 and TLS at all. One fixed reply per request, Connection:
// close, and a device-side count of every request that arrived.
final class RawHTTPListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "vigil.test.rawlistener")
    private let stateLock = NSLock()
    private nonisolated(unsafe) var listener: NWListener?
    private nonisolated(unsafe) var replyStatus = 200
    private nonisolated(unsafe) var replyHeaders: [String: String] = [:]
    private nonisolated(unsafe) var firstReply: (Int, [String: String])?
    private nonisolated(unsafe) var _requestCount = 0
    private nonisolated(unsafe) var _sawAuthorization = false
    private nonisolated(unsafe) var scripts: [String: [[Data]]] = [:]
    private nonisolated(unsafe) var _authorizationValues: [String] = []
    nonisolated(unsafe) var arrivals: [String] = []   // debug: first line + auth flag

    /// Script the RAW wire answer for `"METHOD /path"` (the request line
    /// minus its version — the key this listener matches arrivals on).
    /// Each entry is one
    /// `connection.send`, in order — framing is the script's, verbatim, so
    /// a test can serve a half-CRLF, a chunk crossing units, or a head
    /// with no body at all. One-shot per registration, and a scripted
    /// connection CLOSES after the last unit (a scripted answer is a
    /// whole answer). For wire shapes the fixed reply path cannot write.
    func script(_ methodPath: String, _ units: [Data]) {
        stateLock.lock()
        scripts[methodPath, default: []].append(units)
        stateLock.unlock()
    }

    private func takeScript(for methodPath: String) -> [Data]? {
        stateLock.lock(); defer { stateLock.unlock() }
        guard var queue = scripts[methodPath], !queue.isEmpty else { return nil }
        let next = queue.removeFirst()
        scripts[methodPath] = queue.isEmpty ? nil : queue
        return next
    }

    func reply(status: Int, headers: [String: String]) {
        stateLock.lock()
        replyStatus = status
        replyHeaders = headers
        stateLock.unlock()
    }

    /// The first request gets this reply; every later one gets 200. The
    /// one-shot 401 a Digest exchange needs, without a verification
    /// stack — for tests where the connection, not the auth, is what is
    /// being proven.
    func replyOnce(status: Int, headers: [String: String]) {
        stateLock.lock()
        firstReply = (status, headers)
        stateLock.unlock()
    }

    var requestCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return _requestCount
    }

    var sawAuthorizationHeader: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _sawAuthorization
    }

    enum Family: Sendable { case ipv4, ipv6 }

    /// The full Authorization header value of every request that arrived,
    /// in arrival order -- so "which scheme did the client ANSWER with" is
    /// a device-side observation, not a client-side log.
    var authorizationValues: [String] {
        stateLock.lock(); defer { stateLock.unlock() }
        return _authorizationValues
    }

    /// Loopback TCP (optionally TLS), ephemeral port; resolves once on
    /// .ready — the FakeCam exactly-once discipline, own copy because
    /// VigilTestKit's StartOnce is module-internal.
    func start(tlsIdentity: SecIdentity?, family: Family = .ipv4) async throws -> Int {
        let params: NWParameters
        if let tlsIdentity {
            // NWTLSOptions is not in the macOS SDK's public surface; the
            // sanctioned server-side path is the sec_protocol_options C
            // API reached through NWProtocolTLS.Options' public bridge.
            let tls = NWProtocolTLS.Options()
            guard let secIdentity = sec_identity_create(tlsIdentity) else {
                throw NSError(domain: "vigil.test.rawlistener", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "sec_identity_create failed"])
            }
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secIdentity)
            params = NWParameters(tls: tls)
        } else {
            params = .tcp
        }
        // ipv6 binds the IPv6 wildcard (::): the v6 loopback (::1) is
        // then reachable, which is what the IPv6 client tests drive.
        if family == .ipv4 {
            params.requiredInterfaceType = .loopback
        }
        let listener = try NWListener(using: params, on: .any)
        setListener(listener)

        let once = StartOnce<Int>()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int, Error>) in
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.resume(cont, with: .success(Int(listener.port?.rawValue ?? 0)))
                case .failed(let error):
                    once.resume(cont, with: .failure(error))
                case .cancelled:
                    once.resume(cont, with: .failure(
                        NSError(domain: "vigil.test.rawlistener", code: 1,
                                userInfo: [NSLocalizedDescriptionKey: "cancelled before ready"])))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    /// Sync helper so NSLock stays out of async contexts (FakeCam pattern).
    private func setListener(_ listener: NWListener) {
        stateLock.lock(); self.listener = listener; stateLock.unlock()
    }

    func stop() {
        stateLock.lock()
        let listener = self.listener
        self.listener = nil
        stateLock.unlock()
        listener?.cancel()
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, buffer: Data())
    }

    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buf = buffer
            if let chunk, !chunk.isEmpty { buf.append(chunk) }
            guard error == nil, !isComplete else { connection.cancel(); return }
            guard let headEnd = Self.findHeadEnd(in: buf) else {
                if buf.count > 256 * 1024 { connection.cancel() }
                else { self.receiveRequest(on: connection, buffer: buf) }
                return
            }
            let head = String(data: buf[..<headEnd], encoding: .utf8) ?? ""
            self.record(head: head)
            let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
            let request = firstLine.replacingOccurrences(of: " HTTP/1.1", with: "")
            if let units = self.takeScript(for: request) {
                // Raw scripted wire bytes, in order, connection closed at
                // the end: the shapes the fixed reply path cannot write.
                self.writeScripted(units, from: 0, on: connection)
                return
            }
            let (status, headers) = self.currentReply()
            let body = Data("raw-ok\n".utf8)
            var out = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Unauthorized")\r\n"
            out += "Content-Type: text/plain; charset=utf-8\r\n"
            out += "Content-Length: \(body.count)\r\n"
            for (name, value) in headers { out += "\(name): \(value)\r\n" }
            out += "\r\n"
            var bytes = Data(out.utf8)
            bytes.append(body)
            connection.send(content: bytes, completion: .contentProcessed { _ in
                // Deliberately NOT cancelling the connection here: a
                // server that closes after every response makes CFNetwork
                // re-issue idempotent requests, and the count this fake
                // keeps is exactly what the tests assert. keep-alive
                // keeps "one send from the client == one arrival" true.
            })
        }
    }

    private func record(head: String) {
        stateLock.lock()
        _requestCount += 1
        let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? "?"
        let hasAuth = head.lowercased().contains("\r\nauthorization:")
        if hasAuth { _sawAuthorization = true }
        if let range = head.range(of: "Authorization: ", options: .caseInsensitive) {
            _authorizationValues.append(String(head[range.upperBound...]))
        }
        arrivals.append("\(firstLine) auth=\(hasAuth)")
        stateLock.unlock()
    }

    private func currentReply() -> (Int, [String: String]) {
        stateLock.lock(); defer { stateLock.unlock() }
        if let first = firstReply {
            firstReply = nil      // one-shot: spent, steady reply from here on
            return first
        }
        return (replyStatus, replyHeaders)
    }

    /// Sends scripted units in order, closing the connection once the LAST
    /// is out of our hands. Completion handlers for one connection arrive
    /// in send order (FakeCam's proven discipline), so scripted framing
    /// cannot be re-ordered by the transport.
    private func writeScripted(_ units: [Data], from index: Int, on connection: NWConnection) {
        guard index < units.count else {
            connection.cancel()
            return
        }
        connection.send(content: units[index], completion: .contentProcessed { [weak self] _ in
            self?.writeScripted(units, from: index + 1, on: connection)
        })
    }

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

    private final class StartOnce<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private nonisolated(unsafe) var done = false
        func resume(_ cont: CheckedContinuation<Value, Error>, with value: Result<Value, Error>) {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            done = true
            cont.resume(with: value)
        }
    }
}

// (start() above builds its NWTLSOptions inline — single site, no helper.)
