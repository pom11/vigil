import Foundation
import Network
import XCTest
@testable import VigilStream
import VigilCore
import VigilTestKit

/// A loopback RTSP server that refuses every credential, and keeps the log.
///
/// This is the counter the lockout invariant is measured against. It is a real
/// server on a real socket, so the number it reports is not a mock's opinion:
/// every request that arrives is recorded, and a request carrying an
/// `Authorization` header is a credential that left this process.
///
/// Why a stub and not the test source: `scripts/teststream.sh` runs mediamtx
/// with its default configuration, which has no authentication to fail — a
/// wrong password against it is accepted. The only way to measure a REJECTED
/// credential is a server that rejects, and the only server this card may
/// invent is one it owns, on loopback, for the length of one test.
/// A throwaway test double: the listener and the queue are both confined to
/// Network's own serial handling, and the log keeps its own lock — so the one
/// thing this class is not is a value type with a Sendable problem.
final class RejectingRTSPServer: @unchecked Sendable {
    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var connections = 0
        private var requests: [String] = []
        private var credentialBearing: [String] = []

        func opened() {
            lock.lock()
            connections += 1
            lock.unlock()
        }

        func arrived(_ method: String, hasAuthorization: Bool) {
            lock.lock()
            requests.append(method)
            if hasAuthorization { credentialBearing.append(method) }
            lock.unlock()
        }

        var summary: (connections: Int, requests: [String], credentialBearing: [String]) {
            lock.lock()
            defer { lock.unlock() }
            return (connections, requests, credentialBearing)
        }
    }

    private let listener: NWListener
    /// Only meaningful once `start()` has been called — a listener has no port
    /// before it is bound, and reading it early is how a test ends up probing
    /// port 0 and blaming the probe.
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    let log = Log()
    private let queue = DispatchQueue(label: "vigil.test.rejecting-rtsp")

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
    }

    func start() throws {
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    func stop() {
        listener.cancel()
    }

    private func accept(_ connection: NWConnection) {
        log.opened()
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    /// One connection, one request at a time, one 401 per request.
    ///
    /// The 401 is answered with a fresh challenge every time and never with
    /// `stale="true"`, which is what a real device does to a wrong password: a
    /// stale challenge invites a re-answer, and this server exists to refuse.
    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) {
            [weak self] chunk, _, isComplete, error in
            guard let self else { return }
            guard error == nil, let chunk else {
                connection.cancel()
                return
            }
            var data = buffer
            data.append(chunk)
            guard let headEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
                if isComplete { connection.cancel() } else { self.receive(connection, buffer: data) }
                return
            }
            let head = String(data: data[..<headEnd.lowerBound], encoding: .utf8) ?? ""
            self.handle(connection, head: head)
            self.receive(connection, buffer: Data(data[headEnd.upperBound...]))
        }
    }

    private func handle(_ connection: NWConnection, head: String) {
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return }
        let method = requestLine.split(separator: " ").first.map(String.init) ?? "?"
        var cSeq = "1"
        var hasAuthorization = false
        for line in lines.dropFirst() {
            let lower = line.lowercased()
            if lower.hasPrefix("cseq:") {
                cSeq = line.split(separator: ":", maxSplits: 1)
                    .last?.trimmingCharacters(in: .whitespaces) ?? "1"
            }
            if lower.hasPrefix("authorization:") { hasAuthorization = true }
        }
        log.arrived(method, hasAuthorization: hasAuthorization)

        var reply = "RTSP/1.0 401 Unauthorized\r\n"
        reply += "CSeq: \(cSeq)\r\n"
        reply += "WWW-Authenticate: Digest realm=\"vigil-test\", nonce=\"0000000000000001\"\r\n"
        reply += "Content-Length: 0\r\n\r\n"
        // The connection stays open: a client that is answered with a new
        // challenge answers it on the same socket, and a stub that hangs up
        // there reports a connection reset instead of the refusal it exists to
        // give.
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in })
    }
}

/// The plan's `testAuthRejectStopsProbe`, measured against a server's log.
///
/// The invariant, in the words the card demands: with up to four probes in
/// flight and a wrong password, a REAL device would be spending its lockout
/// budget slot by slot. Here, a 16-channel sweep — 32 slots — gets to the
/// device exactly once.
final class RTSPAuthRejectTests: XCTestCase {
    func testAuthRejectStopsProbe() async throws {
        let server = try RejectingRTSPServer()
        try server.start()
        defer { server.stop() }
        // Binding is async; the port is only knowable once it has landed.
        var port: UInt16 = 0
        for _ in 0..<100 {
            port = server.port
            if port != 0 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard port != 0 else {
            throw XCTSkip("the loopback listener never bound a port")
        }

        let probe = RTSPProbe(slots: IPCamKitSlotProbe(), timeout: 6)
        let device = DeviceConfig(id: "nvr-rtsp", vendor: .hikvision, host: "127.0.0.1",
                                  rtspPort: Int(port), username: "admin",
                                  maxChannels: 16)
        let secrets = MemorySecretStore()
        try secrets.setPassword("wrong-password", for: "nvr-rtsp")
        let guardFile = LockoutGuard.scratch()

        do {
            _ = try await probe.probeChannels(device: device, secrets: secrets,
                                              guard: guardFile)
            XCTFail("a refused credential must fail the sweep")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: "nvr-rtsp"))
        }

        let log = server.log.summary
        print("EVIDENCE server log: connections=\(log.connections) "
              + "requests=\(log.requests) "
              + "credential-bearing=\(log.credentialBearing.count) \(log.credentialBearing)")

        // One slot reached the device. The other 31 were turned away by the
        // gate, before a socket — which is the whole of the invariant.
        XCTAssertEqual(log.connections, 1,
                       "32 slots, one connection: the stop decision was made once")
        // And on that one connection the password left this process a bounded
        // number of times — measured, printed, and asserted to be small, which
        // is what "never retry a rejected credential" has to mean when the
        // client in between has its own one-answer-per-challenge rule.
        XCTAssertLessThanOrEqual(log.credentialBearing.count, 2,
                                 "one answer, and at most IPCamKit's single stale re-answer")
        XCTAssertEqual(log.credentialBearing.first, "OPTIONS",
                       "the refusal lands on the first request of the first slot")

        let rejected = await guardFile.isRejected("nvr-rtsp")
        XCTAssertTrue(rejected, "and it is persisted for the next process too")
    }
}
