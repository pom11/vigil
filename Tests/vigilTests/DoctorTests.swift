import Foundation
import XCTest
@testable import vigil
import VigilCore
import VigilTestKit

// Task 1.11 — `vigil doctor`.
//
// The table runs with a recording stub transport wherever the point is
// WHICH requests happened (a stub is how "no new attempt" and "zero sockets"
// become assertions), and with the REAL client against a REAL FakeCam where
// the point is the full chain — notably `testRejectedCredentialFails`, which
// reads the device's own failure counter, not a stub's bookkeeping.
//
// Config dirs are temp; every guard is `LockoutGuard.scratch()` (the hygiene
// gate's standing rule); hosts are 127.0.0.1 (loopback, the sanctioned test
// address) or the TEST-NET blocks; every user, name and "hash" in every
// fixture is invented.
final class DoctorTests: XCTestCase {

    // MARK: - Stub transport

    private final class StubTransport: DoctorTransport, @unchecked Sendable {
        enum Outcome: Sendable {
            case ok(status: Int, date: String?)
            case fail(Error)
        }

        private let lock = NSLock()
        private var outcomes: [String: Outcome]
        private var bodies: [String: Data] = [:]
        private var recorded: [String] = []

        init(routes: [String: Outcome] = [:]) {
            self.outcomes = routes
        }

        /// Doctor reads no body from `/`, but the admin endpoints ARE their
        /// bodies — the only two places a fixture has to reach.
        func setBody(_ body: Data, for path: String) {
            lock.lock(); bodies[path] = body; lock.unlock()
        }

        /// Call-shape sugar for the cases: the route first, the fixture after.
        func overrideBody(_ path: String, _ body: Data) { setBody(body, for: path) }

        var paths: [String] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }

        /// All lock-taking happens in this SYNC slice — NSLock is
        /// unavailable from async contexts by Swift 6 design, and the
        /// bookkeeping needs no suspension anyway.
        private func take(_ path: String) -> (Outcome, Data) {
            lock.lock(); defer { lock.unlock() }
            recorded.append(path)
            return (outcomes[path] ?? .ok(status: 200, date: nil), bodies[path] ?? Data())
        }

        func get(_ path: String) async throws -> (Data, HTTPURLResponse) {
            let (outcome, body) = take(path)
            switch outcome {
            case .ok(let status, let date):
                var headers: [String: String] = [:]
                if let date { headers["Date"] = date }
                let response = HTTPURLResponse(url: URL(string: "http://198.51.100.7/")!,
                                               statusCode: status, httpVersion: "HTTP/1.1",
                                               headerFields: headers)!
                return (body, response)
            case .fail(let error):
                throw error
            }
        }
    }

    // MARK: - Fixtures (every name in them is invented)

    /// Hikvision `UserLevel` shape, invented users, invented id numbers.
    private static let hikUsersAdmin = """
    <?xml version="1.0" encoding="UTF-8"?>
    <UserLevel version="2.0" xmlns="http://www.isapi.org/ver20/XMLSchema">
      <user id="1" enabled="true">
        <userLevel>Administrator</userLevel>
        <strUser name="operator"/>
      </user>
      <user id="2" enabled="true">
        <userLevel>operator</userLevel>
        <strUser name="yardsvc"/>
      </user>
    </UserLevel>
    """
    private static let hikUsersOperator = """
    <?xml version="1.0" encoding="UTF-8"?>
    <UserLevel version="2.0" xmlns="http://www.isapi.org/ver20/XMLSchema">
      <user id="3" enabled="true">
        <userLevel>Administrator</userLevel>
        <strUser name="install"/>
      </user>
      <user id="4" enabled="true">
        <userLevel>operator</userLevel>
        <strUser name="operator"/>
      </user>
    </UserLevel>
    """

    /// Axis `pwdgrp` shape — the second field is deliberately a string that
    /// reads like a hash so the leak assertion has something to hunt.
    private static let axisPwdgrp = """
    root:Jq9inventednotahash0f:0:0:Administrator:/:bin/FALSE
    watcher:Rz2inventednotahash8p:1001:10:Viewer:/:bin/FALSE

    """

    // MARK: - Harness

    private func device(id: String, vendor: Vendor = .hikvision, host: String = "198.51.100.7",
                        httpPort: Int? = 80, tls: Bool = false, pin: String? = nil,
                        user: String = "operator") -> DeviceConfig {
        DeviceConfig(id: id, vendor: vendor, host: host, httpPort: httpPort,
                     rtspPort: 554, tls: tls, username: user, tlsPin: pin, name: nil)
    }

    /// A deps bundle whose drivers are 1.9's `FakeDriver` unless a case says
    /// otherwise: identity reads succeed, three channels, main+sub streams.
    private func doctorDeps(dir: URL, devices: [DeviceConfig],
                            drivers: DriverFactory? = nil) throws -> CommandDeps {
        let store = ConfigStore(url: dir.appendingPathComponent("vigil.toml"))
        try store.save(devices)
        let secrets = MemorySecretStore()
        try secrets.setPassword("invented-pass-never-printed", for: devices.first?.id ?? "x")
        return CommandDeps(
            configURL: store.url,
            secrets: secrets,
            lockout: LockoutGuard.scratch(),
            output: CapturedOutput.make(json: false),            drivers: drivers ?? { device, secrets, lockout in
                FakeDriver(device: device, secrets: secrets, lockout: lockout)
            },
            secretReader: { _ in "" },
            pinLearner: { _ in "" },
            confirmer: { _ in true }
        )
    }

    private func runDoctor(_ deps: CommandDeps, stubs: [String: StubTransport] = [:])
        async throws -> DoctorReport {
        let doctor = DeviceDoctor { device, _ in
            stubs[device.id] ?? StubTransport()
        }
        return try await doctor.run(deps: deps)
    }

    private func check(_ report: DoctorReport, _ row: String, _ name: String) -> DoctorCheck {
        report.rows.first(where: { $0.device == row })!.checks.first(where: { $0.name == name })!
    }

    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-1.11-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - The four plan-named cases

    /// A plain-HTTP device that is otherwise perfectly healthy: the TLS row
    /// warns, nothing else does, the exit is 0. A warn is advice.
    func testPlainHTTPWarns() async throws {
        let dir = try tempDirectory()
        let deps = try doctorDeps(dir: dir, devices: [device(id: "gate-cam")])
        let stub = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/ISAPI/Security/users": .ok(status: 200, date: nil),
        ])
        // The user-level body: the stub returns the admin fixture as the
        // body of the users route, so route the stub through it.
        stub.overrideBody("/ISAPI/Security/users", Self.hikUsersAdmin.data(using: .utf8)!)
        let report = try await runDoctor(deps, stubs: ["gate-cam": stub])

        XCTAssertEqual(check(report, "gate-cam", "tls").status, .warn)
        XCTAssertEqual(check(report, "gate-cam", "reachable").status, .ok)
        XCTAssertEqual(check(report, "gate-cam", "auth").status, .ok)
        XCTAssertEqual(check(report, "gate-cam", "admin_user").status, .ok)
        XCTAssertEqual(check(report, "gate-cam", "substream").status, .ok)
        XCTAssertEqual(check(report, "gate-cam", "clock_skew").status, .unknown,
                         "no Date header is an unknown, not a warn — let alone a fail")
        XCTAssertEqual(report.exitCode, 0, "a table of warns must exit 0")
    }

    /// An operator-level account on an otherwise healthy device: the admin
    /// row WARNS (it is a config reality, not a fault), and the names of the
    /// OTHER users in the document never appear anywhere near the output.
    func testAdminUserWarns() async throws {
        let dir = try tempDirectory()
        let deps = try doctorDeps(dir: dir, devices: [device(id: "yard-cam")])
        let stub = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/ISAPI/Security/users": .ok(status: 200, date: nil),
        ])
        stub.overrideBody("/ISAPI/Security/users", Self.hikUsersOperator.data(using: .utf8)!)
        let report = try await runDoctor(deps, stubs: ["yard-cam": stub])

        let admin = check(report, "yard-cam", "admin_user")
        XCTAssertEqual(admin.status, .warn)
        XCTAssertTrue(admin.detail.contains("operator"), "the row names the configured user's own level")
        XCTAssertEqual(report.exitCode, 0)

        // The leak half: 'install' is the Administrator in the fixture — the
        // one entry a curious parser might surface. It, and the other user,
        // appear nowhere in the table text or payload.
        let captured = CapturedOutput.drain()
        XCTAssertFalse(captured.stdout.contains("install"))
        XCTAssertFalse(captured.stdout.contains("yardsvc"))
        XCTAssertFalse(captured.stderr.contains("install"))
    }

    /// A device whose only stream is the main one: the substream row warns,
    /// with the roles it did see named.
    func testMissingSubstreamWarns() async throws {
        let dir = try tempDirectory()
        let deps = try doctorDeps(dir: dir, devices: [device(id: "door-cam")]) { device, _, _ in
            MainOnlyDriver(device: device)
        }
        let stub = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/ISAPI/Security/users": .ok(status: 200, date: nil),
        ])
        stub.overrideBody("/ISAPI/Security/users", Self.hikUsersAdmin.data(using: .utf8)!)
        let report = try await runDoctor(deps, stubs: ["door-cam": stub])

        XCTAssertEqual(check(report, "door-cam", "substream").status, .warn)
        XCTAssertEqual(report.exitCode, 0, "a missing sub is a warn: the viewer still works, on main")
    }

    /// The lockout invariant from the CLI's side, over the REAL chain: a
    /// fake camera's own failed-login counter moves exactly once — on the
    /// first doctor run — and not at all on the second, because the guard
    /// answers for the device before any socket opens.
    func testRejectedCredentialFails() async throws {
        let cam = FakeCam(username: "operator", password: "the-real-invented-password")
        let url = try await cam.start()
        addTeardownBlock { cam.stop() }

        let dir = try tempDirectory()
        let store = ConfigStore(url: dir.appendingPathComponent("vigil.toml"))
        try store.save([device(id: "gate-cam", host: "127.0.0.1", httpPort: url.port!)])
        let secrets = MemorySecretStore()
        try secrets.setPassword("wrong-but-never-guess-why", for: "gate-cam")
        let lockout = LockoutGuard.scratch()
        let deps = CommandDeps(
            configURL: store.url, secrets: secrets, lockout: lockout,
            output: CapturedOutput.make(json: false),
            drivers: { device, secrets, lockout in
                FakeDriver(device: device, secrets: secrets, lockout: lockout)
            },
            secretReader: { _ in "" }, pinLearner: { _ in "" }, confirmer: { _ in true }
        )
        let counter = DialCounter()
        let doctor = DeviceDoctor { device, deps in
            counter.bump()   // counts TRANSPORT CONSTRUCTIONS: a guard-blocked device must never reach this line
            return ClientTransport(client: DeviceHTTPClient(device: device, secrets: deps.secrets,
                                                            guard: deps.lockout))
        }

        cam.route("GET", "/", contentType: "text/plain", body: Data())

        let first = try await doctor.run(deps: deps)
        let rejectionsAfterFirst = cam.failedAuthCount
        let requestsAfterFirst = cam.requests.count
        let dialsAfterFirst = counter.count
        XCTAssertEqual(check(first, "gate-cam", "auth").status, .fail)
        XCTAssertEqual(first.exitCode, 1, "a fail row exits 1 — the plan's doctor code")

        let second = try await doctor.run(deps: deps)
        let rejectionsAfterSecond = cam.failedAuthCount
        let requestsAfterSecond = cam.requests.count
        let dialsAfterSecond = counter.count

        XCTAssertEqual(rejectionsAfterSecond, rejectionsAfterFirst,
                       "the second doctor run spent a NEW rejection on the device")
        XCTAssertEqual(requestsAfterSecond, requestsAfterFirst,
                       "the second doctor run reached the device authenticated")
        XCTAssertEqual(dialsAfterSecond, dialsAfterFirst,
                       "the second doctor run OPENED A TRANSPORT AT ALL — the guard must answer before any dial")
        XCTAssertEqual(dialsAfterFirst, 1, "run one dialed exactly once: no second socket even for the '/' probe plus identity probe")
        XCTAssertEqual(check(second, "gate-cam", "auth").status, .fail,
                       "the stored rejection is itself the fail the row reports")
        XCTAssertEqual(second.exitCode, 1)

        print("EVIDENCE rejected-credential counts — device-side failedAuth "
              + "after run 1: \(rejectionsAfterFirst), after run 2: \(rejectionsAfterSecond); "
              + "authed arrivals after run 1: \(requestsAfterFirst), after run 2: \(requestsAfterSecond); "
              + "transports built after run 1: \(dialsAfterFirst), after run 2: \(dialsAfterSecond)")
    }

    // MARK: - The invariants the card names

    /// A 403 on the user-list read is the endpoint WORKING. It must surface
    /// as `unknown` with exit 0 — the reviewer checks exactly this row.
    func testAdminRefusalIsUnknownNotFail() async throws {
        let dir = try tempDirectory()
        let deps = try doctorDeps(dir: dir, devices: [device(id: "gate-cam")])
        let stub = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/ISAPI/Security/users": .fail(DeviceError.http(403)),
        ])
        let report = try await runDoctor(deps, stubs: ["gate-cam": stub])
        let admin = check(report, "gate-cam", "admin_user")
        XCTAssertEqual(admin.status, .unknown)
        XCTAssertEqual(report.exitCode, 0)
        XCTAssertEqual(stub.paths.filter { $0 == "/ISAPI/Security/users" }.count, 1,
                       "a permission answer asked twice is two permission answers; the second one costs the device")
    }

    /// Skew, both signs, at the function the table uses — plus the plan's
    /// exact boundary: 60 s is ok, 61 s warns, and the seconds are printed.
    func testClockSkewWarnsBothSigns() throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let ahead = DoctorRunner.skewCheck(deviceDateHeader: Self.httpDate(now.addingTimeInterval(600)), now: now)
        XCTAssertEqual(ahead.status, .warn)
        XCTAssertTrue(ahead.detail.contains("+600"), "the seconds must be printed, signed: \(ahead.detail)")

        let behind = DoctorRunner.skewCheck(deviceDateHeader: Self.httpDate(now.addingTimeInterval(-600)), now: now)
        XCTAssertEqual(behind.status, .warn)
        XCTAssertTrue(behind.detail.contains("-600"), "both directions carry the number: \(behind.detail)")

        let edge60 = DoctorRunner.skewCheck(deviceDateHeader: Self.httpDate(now.addingTimeInterval(60)), now: now)
        XCTAssertEqual(edge60.status, .ok, "the plan says > 60 is a warn; 60 is not")
        let edge61 = DoctorRunner.skewCheck(deviceDateHeader: Self.httpDate(now.addingTimeInterval(61)), now: now)
        XCTAssertEqual(edge61.status, .warn)
    }

    /// Three distinguishable rows, three different causes — the card's
    /// requirement that unreachable / auth-rejected / pin-mismatch never
    /// collapse into each other. The pin case: reachable is OK (a
    /// connection was made), only the tls row fails.
    func testPinMismatchStaysItsOwnRow() async throws {
        let dir = try tempDirectory()
        let pin = String(repeating: "ab", count: 32)
        let deps = try doctorDeps(dir: dir, devices: [device(id: "gate-cam", tls: true, pin: pin)])
        let stub = StubTransport(routes: [
            "/": .fail(DeviceError.tlsPinMismatch(expected: pin, got: String(repeating: "cd", count: 32))),
        ])
        let report = try await runDoctor(deps, stubs: ["gate-cam": stub])
        XCTAssertEqual(check(report, "gate-cam", "reachable").status, .ok)
        XCTAssertEqual(check(report, "gate-cam", "tls").status, .fail)
        XCTAssertEqual(check(report, "gate-cam", "auth").status, .unknown,
                       "nothing was proven about the credential — it was never offered")
        XCTAssertEqual(report.exitCode, 1)
        XCTAssertEqual(stub.paths.count, 1, "a mismatch is never retried, not even by a doctor")
    }

    /// An unreachable device: the reachable row fails, everything else is
    /// unknown-because-dead-socket, exit 1.
    func testUnreachableIsItsOwnRow() async throws {
        let dir = try tempDirectory()
        let deps = try doctorDeps(dir: dir, devices: [device(id: "dead-cam")])
        let stub = StubTransport(routes: ["/": .fail(DeviceError.unreachable)])
        let report = try await runDoctor(deps, stubs: ["dead-cam": stub])
        XCTAssertEqual(check(report, "dead-cam", "reachable").status, .fail)
        XCTAssertEqual(check(report, "dead-cam", "auth").status, .unknown)
        XCTAssertEqual(check(report, "dead-cam", "tls").status, .warn, "plain HTTP stays a warn regardless — two independent facts")
        XCTAssertEqual(report.exitCode, 1)
    }

    /// An https device with no pin: nothing is dialled, at all. The row
    /// answers from config — a warn with the fix named.
    func testUnpinnedHTTPSAsksTheDeviceNothing() async throws {
        let dir = try tempDirectory()
        let deps = try doctorDeps(dir: dir, devices: [device(id: "gate-cam", tls: true)])
        let stub = StubTransport()
        let report = try await runDoctor(deps, stubs: ["gate-cam": stub])
        XCTAssertEqual(stub.paths, [], "an unpinned https device must not be connected to, even to ask '/'")
        XCTAssertEqual(check(report, "gate-cam", "tls").status, .warn)
        XCTAssertEqual(check(report, "gate-cam", "reachable").status, .unknown)
        XCTAssertEqual(report.exitCode, 0)
    }

    /// An RTSP-only device: the HTTP rows answer "no HTTP API configured",
    /// the stream read still runs (1.6c discovers channels for these), and
    /// the row is a `warn` at worst — never a fail for a gap the config
    /// itself declares.
    func testNoHTTPDeviceIsUnknownNotFail() async throws {
        let dir = try tempDirectory()
        let deps = try doctorDeps(dir: dir, devices: [device(id: "nvr-in", httpPort: nil)])
        let stub = StubTransport()
        let report = try await runDoctor(deps, stubs: ["nvr-in": stub])
        XCTAssertEqual(stub.paths, [])
        XCTAssertEqual(check(report, "nvr-in", "reachable").status, .unknown)
        XCTAssertEqual(check(report, "nvr-in", "auth").status, .unknown)
        XCTAssertEqual(check(report, "nvr-in", "admin_user").status, .unknown)
        XCTAssertEqual(check(report, "nvr-in", "substream").status, .ok, "the RTSP-swept streams still answer")
        XCTAssertEqual(report.exitCode, 0)
    }

    /// The exit rule, both ways, from ONE config: a warn-only table exits 0;
    /// add one dead device and the same table exits 1.
    func testExitCodeZeroAllWarnOneFail() async throws {
        let dir = try tempDirectory()
        let warnOnly = try doctorDeps(dir: dir, devices: [device(id: "plain-cam")])
        let plain = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/ISAPI/Security/users": .fail(DeviceError.http(403)),
        ])
        let first = try await runDoctor(warnOnly, stubs: ["plain-cam": plain])
        XCTAssertEqual(first.rows.first!.status, .warn)
        XCTAssertEqual(first.exitCode, 0, "the all-warn table exits 0")

        let dir2 = try tempDirectory()
        let mixed = try doctorDeps(dir: dir2, devices: [device(id: "plain-cam"), device(id: "dead-cam", host: "192.0.2.9")])
        let dead = StubTransport(routes: ["/": .fail(DeviceError.unreachable)])
        let second = try await runDoctor(mixed, stubs: ["plain-cam": plain, "dead-cam": dead])
        XCTAssertEqual(second.rows.first!.status, .warn)
        XCTAssertEqual(second.rows.last!.status, .fail)
        XCTAssertEqual(second.exitCode, 1, "one fail row carries the whole table to 1")
    }

    // MARK: - The table, printed, with every status present

    /// Six devices, one per interesting state, rendered in full — the
    /// battery's "reproduce the doctor table" step reads this block. The
    /// axis fixture's invented hash and the invented password value are
    /// asserted ABSENT from every byte the command can print.
    func testFullDoctorTable() async throws {
        let dir = try tempDirectory()
        let devices = [
            device(id: "ok-cam", tls: true, pin: String(repeating: "ab", count: 32)),
            device(id: "plain-cam"),
            device(id: "admin-cam"),
            device(id: "noref-cam", vendor: .axis, host: "198.51.100.8", user: "watcher"),
            device(id: "dead-cam", host: "192.0.2.9"),
            device(id: "noproto-cam", host: "203.0.113.5"),
        ]
        let deps = try doctorDeps(dir: dir, devices: devices)
        let okStub = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/ISAPI/Security/users": .ok(status: 200, date: nil),
        ])
        okStub.overrideBody("/ISAPI/Security/users", Self.hikUsersAdmin.data(using: .utf8)!)
        let plainStub = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/ISAPI/Security/users": .ok(status: 200, date: nil),
        ])
        plainStub.overrideBody("/ISAPI/Security/users", Self.hikUsersOperator.data(using: .utf8)!)
        let adminStub = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/ISAPI/Security/users": .fail(DeviceError.http(403)),
        ])
        let norefStub = StubTransport(routes: [
            "/": .ok(status: 200, date: nil),
            "/etc/pwdgrp": .ok(status: 200, date: nil),
        ])
        norefStub.overrideBody("/etc/pwdgrp", Self.axisPwdgrp.data(using: .utf8)!)
        let deadStub = StubTransport(routes: ["/": .fail(DeviceError.unreachable)])
        let noprotoStub = StubTransport(routes: ["/": .fail(DeviceError.timeout)])

        let report = try await runDoctor(deps, stubs: [
            "ok-cam": okStub, "plain-cam": plainStub, "admin-cam": adminStub,
            "noref-cam": norefStub, "dead-cam": deadStub, "noproto-cam": noprotoStub,
        ])

        // One of each of the four statuses, present at ROW level:
        XCTAssertEqual(check(report, "ok-cam", "tls").status, .ok)
        XCTAssertEqual(check(report, "plain-cam", "tls").status, .warn)
        XCTAssertEqual(check(report, "dead-cam", "reachable").status, .fail)
        XCTAssertEqual(check(report, "admin-cam", "admin_user").status, .unknown)

        let captured = CapturedOutput.drain()
        print("EVIDENCE full doctor table:")
        print(captured.stdout)
        print("EVIDENCE end table")
        XCTAssertTrue(captured.stdout.contains("ok"))
        XCTAssertTrue(captured.stdout.contains("warn"))
        XCTAssertTrue(captured.stdout.contains("fail"))
        XCTAssertEqual(report.exitCode, 1)

        // Leak surface: no password value, no hash, no other user's name.
        for secret in ["invented-pass-never-printed", "Jq9inventednotahash0f", "Rz2inventednotahash8p", "install"] {
            XCTAssertFalse(captured.stdout.contains(secret), "the table printed: \(secret)")
            XCTAssertFalse(captured.stderr.contains(secret))
        }
    }

    // MARK: - Helpers

    /// The HTTP-date rendering a device would send — same fixed-locale
    /// discipline as the engine's own reader.
    private static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.string(from: date)
    }
}

// MARK: - Stub drivers

/// Counts transport constructions — the last door before a socket.
private final class DialCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}
private struct MainOnlyDriver: DeviceDriver {
    var device: DeviceConfig
    func probe() async throws -> DeviceInfo {
        DeviceInfo(vendor: device.vendor, model: "VIGIL-MODEL-2", serial: "VIGILTEST0002",
                   firmware: "V2.0.0", name: "Main Only")
    }
    func channels() async throws -> [Channel] { [Channel(number: 1, name: "Door", online: true)] }
    func streams(for channel: Channel) async throws -> [StreamProfile] {
        [StreamProfile(id: "101", role: .main, codec: "h265", width: 1920, height: 1080, fps: 25)]
    }
    func snapshot(channel: Channel, profile: StreamProfile?) async throws -> Data { Data() }
    func rtspURL(for profile: StreamProfile) -> URL {
        URL(string: "rtsp://198.51.100.7:554/Streaming/Channels/\(profile.id)")!
    }
}
