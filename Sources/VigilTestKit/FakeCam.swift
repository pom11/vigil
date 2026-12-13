// FakeCam: an in-process HTTP/1.1 server on NWListener that stands in for a
// real camera's HTTP API (ISAPI / VAPIX) in offline tests.
//
// Security posture of the fake itself: every request must carry a valid
// Digest Authorization header, verified by FakeDigest -- never by VigilCore,
// so the two stay independent oracles (see FakeDigest.swift header). Each
// rejected attempt bumps `failedAuthCount`; tests assert callers never
// retry past a failure against a real lockout-sensitive device.
//
// HTTP shape: one request per connection, always answered with
// `Connection: close`, so clients see a simple, predictable wire.

import Foundation
import Network

/// A request FakeCam accepted (i.e. one that carried valid Digest auth).
/// Failed attempts are counted, not recorded.
public struct RecordedRequest: Sendable, Equatable {
    public var method: String
    public var path: String
    public var headers: [String: String]   // keys lower-cased
    public var body: Data

    public init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

/// A route: an exact `method` + `path` match answered with a fixed response.
public struct FakeRoute: Sendable {
    public var status: Int
    public var contentType: String
    public var body: Data

    public init(status: Int = 200, contentType: String, body: Data) {
        self.status = status
        self.contentType = contentType
        self.body = body
    }
}

/// One chunk of a chunked response: the data bytes, plus an optional chunk
/// extension written verbatim on the size line after the hex size (e.g.
/// `;name=value`). Extensions are a real device/CDN shape and a decoder
/// that reads the whole size line as a number breaks on them.
public struct FakeChunk: Sendable {
    public var data: Data
    public var ext: String

    public init(data: Data, ext: String = "") {
        self.data = data
        self.ext = ext
    }
}

/// How a chunked response ends on the wire.
public enum FakeChunkEnd: Sendable {
    /// `0\r\n` + trailer lines + the terminating empty CRLF: conformant.
    case terminator
    /// `0\r\n` and nothing else, then close — the last chunk arrived, its
    /// terminating CRLF did not.
    case lastChunkOnly
    /// No last chunk at all, then close — the body stops mid-stream.
    case abrupt
}

/// A route answered with a real chunked body: the fake writes chunk
/// framing onto the socket, one send per chunk, so the client sees genuine
/// wire framing rather than a mocked decode. Never a `Content-Length` — a
/// chunked response carrying one is a protocol violation, and the two
/// framing paths must not be able to shadow each other.
public struct FakeChunkedRoute: Sendable {
    public var status: Int
    public var contentType: String
    public var chunks: [FakeChunk]
    /// Trailer field lines written after the `0` size, e.g. `X-Trail: 1`.
    public var trailers: [String]
    public var end: FakeChunkEnd

    public init(status: Int = 200, contentType: String, chunks: [FakeChunk],
                trailers: [String] = [], end: FakeChunkEnd = .terminator) {
        self.status = status
        self.contentType = contentType
        self.chunks = chunks
        self.trailers = trailers
        self.end = end
    }
}

public enum FakeCamError: Error, Equatable {
    case alreadyStarted
    case listenerFailed(String)
}

/// The camera fake. Start it, point a driver at the returned
/// `http://127.0.0.1:<port>` base URL, register routes with `route(...)`.
public final class FakeCam: Sendable {
    public static let realm = "vigil-fakecam"

    private let username: String
    private let password: String
    private let algorithm: FakeDigestAlgorithm

    private let listenerQueue = DispatchQueue(label: "vigil.fakecam.listener")
    private let stateLock = NSLock()

    // Lock-guarded (stateLock); the class is Sendable by construction.
    nonisolated(unsafe) private var routesStorage: [String: FakeRoute] = [:]     // key "METHOD path"
    /// Chunked routes, same key space. Checked first: a method+path may be
    /// registered in only one of the two tables in a given test, and this
    /// order means a chunked registration can never be silently answered
    /// with a Content-Length body.
    nonisolated(unsafe) private var chunkedRoutesStorage: [String: FakeChunkedRoute] = [:]
    nonisolated(unsafe) private var requestsStorage: [RecordedRequest] = []
    nonisolated(unsafe) private var failedAuthStorage = 0
    nonisolated(unsafe) private var listener: NWListener?
    /// Nonces issued and not yet consumed. FakeCam nonces are one-shot:
    /// see `challengeHeaderValue` for the full rule.
    nonisolated(unsafe) private var issuedNoncesStorage: Set<String> = []
    /// Armed by `expireCurrentNonce()`; the next challenge carries
    /// `stale="true"` and clears it.
    nonisolated(unsafe) private var nextChallengeStale = false

    public init(username: String, password: String, algorithm: FakeDigestAlgorithm = .md5) {
        self.username = username
        self.password = password
        self.algorithm = algorithm
    }

    // MARK: - Public surface (per the plan)

    /// Register the fixed response for an exact method + path. Returns `self`
    /// so tests can chain. Call before `start()` for clarity; the table is
    /// read under a lock, so mid-run registration also works.
    @discardableResult
    public func route(_ method: String, _ path: String, status: Int = 200,
                      contentType: String, body: Data) -> Self {
        stateLock.lock()
        routesStorage["\(method) \(path)"] = FakeRoute(status: status, contentType: contentType, body: body)
        stateLock.unlock()
        return self
    }

    /// Register a CHUNKED response for an exact method + path: chunk
    /// framing is written onto the socket, one `send` per unit (head, each
    /// chunk, the last chunk), so the client decodes real wire framing and
    /// a chunk may straddle TCP segments. Chunked answers carry no
    /// `Content-Length`.
    @discardableResult
    public func route(_ method: String, _ path: String, chunked route: FakeChunkedRoute) -> Self {
        stateLock.lock()
        chunkedRoutesStorage["\(method) \(path)"] = route
        stateLock.unlock()
        return self
    }

    /// Number of requests that reached the server and failed Digest auth.
    public var failedAuthCount: Int {
        stateLock.lock(); defer { stateLock.unlock() }
        return failedAuthStorage
    }

    /// Requests that passed auth, in arrival order.
    public var requests: [RecordedRequest] {
        stateLock.lock(); defer { stateLock.unlock() }
        return requestsStorage
    }

    /// Bind an ephemeral port on the loopback interface and start accepting.
    /// - Returns: the base URL, `http://127.0.0.1:<port>`.
    public func start() async throws -> URL {
        try await start(on: nil)
    }

    /// Bind a FIXED port on the loopback interface — for tests that must
    /// hand the same port to a second process (an ephemeral one would need
    /// a handoff file and a bind race; a fixed one from a registration-
    /// range value needs neither).
    public func start(on port: NWEndpoint.Port?) async throws -> URL {
        try guardNotStarted()   // NSLock is unavailable from async contexts

        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        let listener = try NWListener(using: params, on: port ?? .any)
        self.listener = listener

        let once = StartOnce<URL>()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            // Every path funnels through `once`, and it is the ONLY
            // exactly-once gate -- a listener identity guard is not one:
            // the same listener keeps reporting state after `.ready`
            // (`.failed` on a later drop, `.cancelled` from `stop()`), and
            // resuming an already-resumed continuation crashes the test
            // process. A `.cancelled` that arrives after `stop()` has
            // already cleared `self.listener` must still resume (with an
            // error), or this await would hang forever.
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let port = listener.port?.rawValue ?? 0
                    let url = URL(string: "http://127.0.0.1:\(port)")!
                    once.resume(cont, with: .success(url))
                case .failed(let error):
                    once.resume(cont, with: .failure(
                        FakeCamError.listenerFailed(error.localizedDescription)))
                case .cancelled:
                    once.resume(cont, with: .failure(
                        FakeCamError.listenerFailed("cancelled before ready")))
                default:
                    break
                }
            }
            listener.start(queue: listenerQueue)
        }
    }

    /// Stop listening and drop all connections. Idempotent. Safe to call
    /// while a `start()` is still in flight: the pending `start()` then
    /// resolves with a `FakeCamError.listenerFailed`.
    public func stop() {
        stateLock.lock()
        let listener = self.listener
        self.listener = nil
        stateLock.unlock()
        listener?.cancel()
    }

    /// Test hook for the stale-nonce client path (Task 1.4,
    /// `testStaleNonceRetriesOnce`): expires the currently-valid nonces
    /// and arms the next 401 challenge this fake sends with
    /// `stale="true"` (RFC 7616 §2.2).
    ///
    /// After calling this, a client re-answering with an expired nonce is
    /// refused as an unknown-nonce attempt (it counts toward
    /// `failedAuthCount`) and receives a fresh challenge carrying
    /// `stale="true"` -- the signal a Digest client uses to retry exactly
    /// once, treating the exchange as a server-side expiry rather than a
    /// wrong password.
    public func expireCurrentNonce() {
        stateLock.lock()
        issuedNoncesStorage.removeAll()
        nextChallengeStale = true
        stateLock.unlock()
    }

    // MARK: - Connection handling

    private func handle(_ connection: NWConnection) {
        connection.start(queue: listenerQueue)
        receiveRequest(on: connection, buffer: Data())
    }

    /// Accumulate until the request head (CRLFCRLF) and any Content-Length
    /// body have arrived; then serve and close. Never more than one request
    /// per connection: the response carries `Connection: close`.
    private func receiveRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buf = buffer
            if let chunk, !chunk.isEmpty { buf.append(chunk) }

            guard error == nil, !isComplete else {
                connection.cancel()
                return
            }
            guard let headEnd = Self.findHeadEnd(in: buf) else {
                if buf.count > 512 * 1024 { connection.cancel() } else {
                    self.receiveRequest(on: connection, buffer: buf)
                }
                return
            }
            let headersEnd = headEnd + 4   // the CRLFCRLF itself
            let contentLength = Self.contentLength(in: buf[..<headEnd])
            if buf.count < headersEnd + contentLength {
                self.receiveRequest(on: connection, buffer: buf)
                return
            }
            self.serve(buf, headEnd: headEnd, bodyStart: headersEnd,
                       contentLength: contentLength, on: connection)
        }
    }

    private func serve(_ buf: Data, headEnd: Int, bodyStart: Int,
                       contentLength: Int, on connection: NWConnection) {
        let headData = buf[..<headEnd]
        guard let headText = String(data: headData, encoding: .utf8) else {
            write(response(status: 400, contentType: "text/plain; charset=utf-8",
                           body: Data("bad request\n".utf8), extraHeaders: nil), on: connection)
            return
        }
        let lines = headText.components(separatedBy: "\r\n")
        let requestParts = lines.first?.split(separator: " ", maxSplits: 2,
                                              omittingEmptySubsequences: true) ?? []
        guard requestParts.count >= 2 else {
            write(response(status: 400, contentType: "text/plain; charset=utf-8",
                           body: Data("bad request\n".utf8), extraHeaders: nil), on: connection)
            return
        }
        let method = String(requestParts[0])
        let target = String(requestParts[1])
        let path = target.split(separator: "?", maxSplits: 1,
                               omittingEmptySubsequences: true).first.map(String.init) ?? target
        let headers = Self.parseHeaders(lines[1..<lines.count])
        let body = bodyStart < buf.endIndex ? Data(buf[bodyStart..<(bodyStart + contentLength)]) : Data()

        // The no-auth first bite is the normal Digest handshake -- a fresh
        // challenge, NOT a failure. Only a request that carries an
        // Authorization header which fails verification is a wrong-credential
        // attempt: that is what a real device's lockout counter would tick,
        // and what the guard tests assert on (design 5.x, lockout guard).
        guard let authHeader = headers["authorization"] else {
            write(response(status: 401, contentType: "text/plain; charset=utf-8",
                           body: Data("unauthorized\n".utf8),
                           extraHeaders: ["WWW-Authenticate": challengeHeaderValue()]),
                  on: connection)
            return
        }
        let expected = DigestExpectations(
            username: username, secret: password,
            realm: Self.realm, method: method, algorithm: algorithm)
        // The nonce set and the full request target are the server-side
        // bindings: a fabricated or spent nonce, or a uri other than this
        // request's target, is a failed auth attempt -- exactly what a real
        // device rejects -- not a route miss.
        let snapshot: Set<String> = {
            stateLock.lock(); defer { stateLock.unlock() }
            return issuedNoncesStorage
        }()
        guard let parsed = try? parseDigestAuthorization(authHeader),
              digestVerifies(parsed: parsed, expected: expected,
                             requestTarget: target, issuedNonces: snapshot) else {
            bumpFailedAuth()
            write(response(status: 401, contentType: "text/plain; charset=utf-8",
                           body: Data("unauthorized\n".utf8),
                           extraHeaders: ["WWW-Authenticate": challengeHeaderValue()]),
                  on: connection)
            return
        }
        // Verified success: the one-shot nonce is now consumed -- atomically.
        // The claim decides: a concurrent connection that verified against
        // the same still-issued nonce but loses the claim is refused and
        // counted, exactly as a replay of a spent nonce must be. Ordering
        // from Task 1.3 is kept by construction: the claim runs only on
        // this branch, so a verification failure -- a wrong password -- can
        // never reach it, never spends the nonce.
        if let nonce = parsed.nonce, !consumeNonceIfIssued(nonce) {
            bumpFailedAuth()
            write(response(status: 401, contentType: "text/plain; charset=utf-8",
                           body: Data("unauthorized\n".utf8),
                           extraHeaders: ["WWW-Authenticate": challengeHeaderValue()]),
                  on: connection)
            return
        }

        stateLock.lock()
        requestsStorage.append(RecordedRequest(method: method, path: path, headers: headers, body: body))
        let route = routesStorage["\(method) \(path)"]
        let chunkedRoute = chunkedRoutesStorage["\(method) \(path)"]
        stateLock.unlock()

        if let chunkedRoute {
            writeChunked(chunkedRoute, on: connection)
        } else if let route {
            write(response(status: route.status, contentType: route.contentType,
                           body: route.body, extraHeaders: nil), on: connection)
        } else {
            write(response(status: 404, contentType: "application/xml",
                           body: Data("<Error><status>404</status></Error>\n".utf8),
                           extraHeaders: nil), on: connection)
        }
    }

    private func bumpFailedAuth() {
        stateLock.lock()
        failedAuthStorage += 1
        stateLock.unlock()
    }

    /// Atomic claim of a one-shot nonce: removes and returns whether THIS
    /// call consumed it, check and removal in ONE lock section. Returns
    /// false for a nonce never issued AND for one a concurrent verified
    /// request claimed first -- both are "you are not the first verified
    /// presentation", which is exactly the replay case the one-shot rule
    /// exists to catch (Task 1.4b item 5: the old code checked a snapshot
    /// and removed later, so two connections could both pass the check).
    ///
    /// Contract with `serve` (Task 1.3 ordering, kept): call only AFTER
    /// digest verification passed, so a wrong-password attempt never
    /// reaches this method and never spends a valid nonce.
    func consumeNonceIfIssued(_ nonce: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return issuedNoncesStorage.remove(nonce) != nil
    }

    // MARK: - Wire format

    /// One fresh random nonce per challenge, remembered until a verified
    /// response consumes it.
    ///
    /// Nonce rule -- the strictest a device could apply, so no bug that
    /// passes this fake can cost a real lockout attempt: **one-shot**.
    /// An issued nonce authenticates at most ONE request; re-presenting
    /// the same Authorization header afterwards fails, as does a nonce
    /// FakeCam never issued. Both count toward `failedAuthCount`. Only
    /// under this rule is it true that a captured response header cannot
    /// be replayed.
    ///
    /// When a test has expired the current nonce
    /// (`expireCurrentNonce()`), the challenge also carries
    /// `stale="true"` (RFC 7616 §2.2), consuming that one-shot marker.
    private func challengeHeaderValue() -> String {
        var nonceBytes = [UInt8](repeating: 0, count: 16)
        for i in nonceBytes.indices { nonceBytes[i] = UInt8.random(in: 0...255) }
        let nonce = nonceBytes.map { String(format: "%02x", $0) }.joined()
        stateLock.lock()
        issuedNoncesStorage.insert(nonce)
        let stale = nextChallengeStale
        nextChallengeStale = false
        stateLock.unlock()
        var value = "Digest realm=\"\(Self.realm)\", nonce=\"\(nonce)\", "
            + "qop=\"auth\", algorithm=\(algorithm.rawValue), charset=\"UTF-8\""
        if stale { value += ", stale=\"true\"" }
        return value
    }

    private func response(status: Int, contentType: String, body: Data,
                          extraHeaders: [String: String]?) -> Data {
        var head = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n"
        if let extraHeaders {
            for (name, value) in extraHeaders {
                head += "\(name): \(value)\r\n"
            }
        }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(body)
        return out
    }

    /// Chunk framing on the wire for one route: the head, then one `send`
    /// per chunk, then the last chunk as its own unit — so a chunk boundary
    /// is a real wire event and not a decode the test mocked. The
    /// connection closes when the last unit is out of our hands.
    private func writeChunked(_ route: FakeChunkedRoute, on connection: NWConnection) {
        var head = "HTTP/1.1 \(route.status) \(Self.reasonPhrase(route.status))\r\n"
        head += "Content-Type: \(route.contentType)\r\n"
        head += "Transfer-Encoding: chunked\r\n"
        head += "Connection: close\r\n"
        head += "\r\n"
        var units: [Data] = [Data(head.utf8)]

        for chunk in route.chunks {
            var unit = Data(String(format: "%x", chunk.data.count).utf8)
            unit.append(Data(chunk.ext.utf8))          // chunk extension, verbatim
            unit.append(Data("\r\n".utf8))
            unit.append(chunk.data)
            unit.append(Data("\r\n".utf8))             // the CRLF that closes a chunk
            units.append(unit)
        }

        switch route.end {
        case .terminator:
            var last = Data("0\r\n".utf8)
            for trailer in route.trailers {
                last.append(Data("\(trailer)\r\n".utf8))
            }
            last.append(Data("\r\n".utf8))             // terminates the trailer section
            units.append(last)
        case .lastChunkOnly:
            units.append(Data("0\r\n".utf8))
        case .abrupt:
            break                                      // no last chunk: the body just stops
        }
        writeUnits(units, from: 0, on: connection)
    }

    /// Sends in order, closing the connection once the LAST one is out.
    /// Completion handlers for one connection arrive in send order, so the
    /// framing cannot be re-ordered by the transport.
    private func writeUnits(_ units: [Data], from index: Int, on connection: NWConnection) {
        guard index < units.count else {
            connection.cancel()
            return
        }
        connection.send(content: units[index], completion: .contentProcessed { [weak self] _ in
            self?.writeUnits(units, from: index + 1, on: connection)
        })
    }

    private func write(_ data: Data, on connection: NWConnection) {
        // Close only once the bytes are out of our hands (or the send failed).
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Sync helper so the lock stays out of async contexts.
    private func guardNotStarted() throws {
        stateLock.lock(); defer { stateLock.unlock() }
        guard listener == nil else { throw FakeCamError.alreadyStarted }
    }

    // MARK: - Parsing helpers

    static func findHeadEnd(in buf: Data) -> Int? {
        let bytes = [UInt8](buf)
        let pattern: [UInt8] = [13, 10, 13, 10]   // CRLFCRLF
        guard bytes.count >= 4 else { return nil }
        var i = 0
        while i + 4 <= bytes.count {
            if bytes[i] == pattern[0], bytes[i + 1] == pattern[1],
               bytes[i + 2] == pattern[2], bytes[i + 3] == pattern[3] {
                return i
            }
            i += 1
        }
        return nil
    }

    /// Header fields from the head lines (request line excluded), keys
    /// lower-cased. Duplicate names keep the last value.
    static func parseHeaders(_ lines: ArraySlice<String>) -> [String: String] {
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            headers[name] = value
        }
        return headers
    }

    static func contentLength(in headData: Data) -> Int {
        let text = String(data: headData, encoding: .utf8) ?? ""
        for line in text.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length" {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                return Int(value) ?? 0
            }
        }
        return 0
    }

    static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 500: return "Internal Server Error"
        default: return "Status"
        }
    }
}

/// An exactly-once gate for a checked continuation. `FakeCam.start()` uses
/// it because an NWListener reports state changes for the life of the
/// object, well past the `.ready` the caller awaits: a later `.failed` or
/// `.cancelled` would otherwise resume an already-resumed continuation,
/// which is fatal in Swift. The first call resumes; every later one is
/// dropped. Internal, not private, so FakeCamTests can drive it directly.
final class StartOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    /// Resumes `cont` unless something already has. Returns whether this
    /// call was the one that resumed.
    @discardableResult
    func resume(_ cont: CheckedContinuation<Value, Error>,
                with result: Result<Value, Error>) -> Bool {
        lock.lock()
        guard !resumed else { lock.unlock(); return false }
        resumed = true
        lock.unlock()
        cont.resume(with: result)
        return true
    }
}
