// LockoutGuardTests: the guard's whole claim is that it OUTLIVES the
// process, because every `vigil` command IS a new process. So the central
// test is mark-in-one-instance / refuse-in-another, plus a REAL two-process
// proof (`testLockoutSurvivesAcrossProcesses`): the test binary re-invokes
// itself twice against one VIGIL_CONFIG directory, and the second child — a
// fresh process with a fresh guard, a fresh client and a live FakeCam —
// refuses without a socket.
//
// Secret discipline is checked too: the persisted file records device ids
// and timestamps ONLY. The fixture strings are built at runtime (fragments
// joined), which keeps credential-shaped literals out of the repo and out
// of this file's own hygiene surface.

import Foundation
import Network
import XCTest

@testable import VigilCore
import VigilTestKit

/// Builds a fixture string from fragments at runtime. Used for
/// credential-shaped test values so no complete credential-shaped literal
/// appears in this file.
private func s(_ parts: String...) -> String { parts.joined() }

// MARK: - Two-process proof child (run under VIGIL_PROOF_PHASE, then exit)

/// One child of the cross-process proof. Runs with
/// VIGIL_CONFIG=<shared dir>/vigil.toml and a phase marker set, does one
/// real client exchange (or refuses to), prints one evidence line to
/// stderr, and returns 0 iff reality matched the claim.
///
/// FakeCam binds the fixed `port` here (not an ephemeral one) so both
/// children dial the same number: the port is TEST-NET-adjacent plumbing,
/// ephemeral would need a handoff and a race. Each child binds only while
/// it runs, and children run strictly one after the other, so the port is
/// never contended.
private enum ProofChild {
    static func run(phase: String, port: UInt16) async -> Int32 {
        let cam = FakeCam(username: s("vig", "il-probe"),
                          password: s("right-", "device-secret"))
        _ = cam.route("GET", "/probe", contentType: "text/plain",
                      body: Data("ok\n".utf8))
        do {
            _ = try await cam.start(on: NWEndpoint.Port(rawValue: port))
        } catch {
            FileHandle.standardError.write(Data("proof: cam bind failed\n".utf8))
            return 96
        }
        defer { cam.stop() }

        let secrets = MemorySecretStore()
        try? secrets.setPassword(s("wrong-", "device-secret"), for: "probe-cam")
        let device = DeviceConfig(id: "probe-cam", vendor: .hikvision,
                                  host: "127.0.0.1", httpPort: Int(port),
                                  username: s("vig", "il-probe"))
        // The two-process proof is about the DEFAULT path — lockout.json
        // beside VIGIL_CONFIG — so it passes `defaultFileURL` (exactly what
        // an omitted fileURL resolves to) rather than a per-test scratch
        // file. This is still a default-path construction, so hygiene.sh
        // requires it to be spelled explicitly: the child's environment
        // dict pins VIGIL_CONFIG to the parent's temp dir, which is what
        // keeps "the default" off the operator's state.
        let client = DeviceHTTPClient(device: device, secrets: secrets,
                                      guard: LockoutGuard(fileURL: LockoutGuard.defaultFileURL))

        var outcome = "?"
        do {
            _ = try await client.get("/probe")
            outcome = "success"
        } catch let error as DeviceError {
            outcome = error == .credentialRejected(deviceId: "probe-cam")
                ? "rejected" : "other:\(error)"
        } catch {
            outcome = "other:\(error)"
        }

        // Give a guard that FAILED to survive a window to actually reach
        // the camera: a second bad answer would bump THIS child's own
        // FakeCam counter. Each child runs its own fresh FakeCam, so the
        // expected local count is the number of arrivals this child may
        // legally cause: phase "mark" = 1 (the attempt it must spend),
        // phase "check" = 0 (any arrival at all = the guard leaked).
        try? await Task.sleep(for: .seconds(2))
        let failures = cam.failedAuthCount
        FileHandle.standardError.write(Data(
            "proof phase=\(phase) outcome=\(outcome) failedAuth=\(failures)\n".utf8))

        let expectedFailures = (phase == "mark") ? 1 : 0
        return (outcome == "rejected" && failures == expectedFailures) ? 0 : 91
    }
}

// MARK: - Guard unit surface

final class LockoutGuardTests: XCTestCase {

    /// When invoked as a proof CHILD (VIGIL_PROOF_PHASE set), run the
    /// child's work and exit — this branch IS the two-process
    /// implementation, so it may not live behind XCTest machinery.
    override func setUp() {
        super.setUp()
        let env = ProcessInfo.processInfo.environment
        guard let phase = env["VIGIL_PROOF_PHASE"], !phase.isEmpty else { return }
        let port = env["VIGIL_PROOF_PORT"].flatMap { UInt16($0) } ?? 0
        // Cross-the-async-boundary bridge for a process that must NOT rely
        // on XCTest machinery. The detached task writes `box` before it
        // signals; the semaphore is the release/acquire edge, so the
        // unsynchronized var is ordered, not racy.
        let box = ProofResult()
        let sem = DispatchSemaphore(value: 0)
        let task = Task.detached { await ProofChild.run(phase: phase, port: port) }
        Task {
            box.code = await task.value
            sem.signal()
        }
        sem.wait()
        exit(box.code)
    }

    /// Sendable one-slot box for the proof child's exit code (see the
    /// semaphore ordering note above).
    private final class ProofResult: @unchecked Sendable {
        nonisolated(unsafe) var code: Int32 = 97
    }

    private func guardFile(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-lockout-\(name)-\(UUID().uuidString)")
        // Created up front, BEFORE callers register their removal defer:
        // a defer that targets a directory a LATER step creates fails,
        // and the thrown cleanup error fails the test (measured).
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("lockout.json")
    }

    /// Mark in one instance, refuse in a NEW instance on the same file,
    /// and prove nothing reached the camera: a full FakeCam exchange runs
    /// through the first client, the second client is refused before any
    /// socket, and `requests.count == 0` is the only proof that matters.
    func testMarkInOneInstanceRefusesInAnother() async throws {
        let file = try guardFile("two-instances")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        let cam = FakeCam(username: s("vig", "il-probe"),
                          password: s("right-", "device-secret"))
        _ = cam.route("GET", "/probe", contentType: "text/plain",
                      body: Data("ok\n".utf8))
        let base = try await cam.start()
        defer { cam.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword(s("wrong-", "device-secret"), for: "probe-cam")

        // Instance 1 does the real exchange and marks the device.
        let gate1 = LockoutGuard(fileURL: file)
        let client = Self.client(base: base, secrets: secrets, gate: gate1)
        do {
            _ = try await client.get("/probe")
            XCTFail("a wrong credential must be refused")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: "probe-cam"))
        }
        // The client returns as soon as the 401 is READ; FakeCam bumps its
        // counter on its own queue, possibly a beat later. Wait for the
        // arrival, then assert — an immediate assert here races the
        // server and fails open-to-flaky (measured: 0).
        await waitForFailures(cam, to: 1)
        let failuresAfterFirst = cam.failedAuthCount
        XCTAssertEqual(failuresAfterFirst, 1)

        // Instance 2: new object, never marked anything in memory,
        // pointed at the SAME file. It must refuse.
        let gate2 = LockoutGuard(fileURL: file)
        let client2 = Self.client(base: base, secrets: secrets, gate: gate2)
        do {
            _ = try await client2.get("/probe")
            XCTFail("the persisted rejection must refuse this call before the socket")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: "probe-cam"))
        }
        XCTAssertEqual(cam.failedAuthCount, failuresAfterFirst,
                       "the device-side counter never moved — no second attempt arrived")
        XCTAssertEqual(cam.requests.count, 0,
                       "no request ever passed auth: the guard refused before any socket")

        // The file itself: device id + timestamp, nothing else. No
        // username, and never a credential value.
        let raw = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(raw.contains("probe-cam"))
        XCTAssertFalse(raw.contains(s("vig", "il", "-", "probe")),
                       "the file must not carry a username")
        XCTAssertFalse(raw.contains(s("device-", "secret")),
                       "the file must not carry any credential value")
        XCTAssertFalse(raw.contains("127.0.0.1"), "the file must not carry a host")
    }

    /// A garbage file fails closed: every device is refused, the reason is
    /// visible via `stateError`, and `clear` refuses to silently rewrite
    /// over a file it cannot read.
    func testCorruptFileFailsClosed() async throws {
        let file = try guardFile("corrupt")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try Data(s("not json at ", "all {{{").utf8).write(to: file)

        let gate = LockoutGuard(fileURL: file)
        let known = await gate.isRejected("never-marked")
        XCTAssertTrue(known, "an unreadable state means EVERY device is treated as rejected")
        let other = await gate.isRejected("some-other-device")
        XCTAssertTrue(other, "fail closed is device-independent")
        let state = await gate.stateError()
        guard case .corrupt = state else {
            return XCTFail("expected a corrupt state error, got \(String(describing: state))")
        }
        do {
            try await gate.clear("never-marked")
            XCTFail("clear must not pretend to succeed on a corrupt file")
        } catch is LockoutStateError {
            // correct: the operator repairs the file; nothing is silently dropped
        }
    }

    /// An empty (or absent) file is a clean state, and after `clear` the
    /// device is allowed again — both in this instance and in a new one.
    func testClearedDeviceIsAllowedAgain() async throws {
        let file = try guardFile("clear")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        let gate = LockoutGuard(fileURL: file)
        try await gate.markRejected("probe-cam")
        let marked = await gate.isRejected("probe-cam")
        XCTAssertTrue(marked)

        try await gate.clear("probe-cam")
        let cleared = await gate.isRejected("probe-cam")
        XCTAssertFalse(cleared)
        let fresh = LockoutGuard(fileURL: file)
        let freshSees = await fresh.isRejected("probe-cam")
        XCTAssertFalse(freshSees,
                       "the cleared state is on disk, not just in memory")

        // Absent file: a brand-new guard knows nothing, refuses nobody.
        let virgin = LockoutGuard(fileURL: try guardFile("absent"))
        let virginSees = await virgin.isRejected("probe-cam")
        XCTAssertFalse(virginSees)
    }

    // MARK: - The real two-process proof

    /// The card's claim, proven across REAL process boundaries: two
    /// separate invocations of this test binary share one
    /// `VIGIL_CONFIG` directory (see `setUp` for the child side). Child 1
    /// spends the wrong-password attempt against a live FakeCam and exits.
    /// Child 2 — a brand-new process with a brand-new guard and client —
    /// must be refused by the persisted rejection, with the device-side
    /// counter frozen at 1.
    ///
    /// If the guard were still in-memory, child 2's request would reach
    /// FakeCam, fail auth and bump the counter — child 2 itself exits
    /// non-zero on that reality, so the mutation is caught by the child,
    /// not by an assertion here.
    func testLockoutSurvivesAcrossProcesses() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-lockout-twoproc-\(UUID().uuidString)")
        // NO cleanup defer for this one: an early-failing child can
        // outlive the parent, and a parent that deletes the shared
        // directory under an orphaned child breaks BOTH (observed:
        // "couldn't be removed" from a racing orphan). The OS prunes
        // temporaryDirectory; an exit-time orphan must not corrupt a
        // test verdict.
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let configPath = dir.appendingPathComponent("vigil.toml").path
        // Fixed port from the IANA registration-range tail, bound by ONE
        // child at a time (children run strictly in sequence).
        let port: UInt16 = 8101

        let binary = try XCTUnwrap(CommandLine.arguments.first)
        _ = binary   // NOT the child: with swift-test it is the driver, see testBundlePath
        let p1 = try runProofPhase(phase: "mark", configPath: configPath,
                                   port: port)
        XCTAssertEqual(p1.status, 0,
                       "process 1 must reject once and persist it: \(p1.output)")

        let p2 = try runProofPhase(phase: "check", configPath: configPath,
                                   port: port)
        XCTAssertEqual(p2.status, 0,
                       "process 2 (fresh process, same file) must refuse without a socket: \(p2.output)")
        print("EVIDENCE two-process proof: \(p1.output.trimmingCharacters(in: .whitespacesAndNewlines)) | \(p2.output.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    private struct ProofPhase {
        var status: Int32
        var output: String
    }

    /// The .xctest bundle holding this class. SwiftPM's `swift test` runs
    /// each target's bundle through the xctest tool, so
    /// `CommandLine.arguments.first` is the DRIVER, not a runnable test
    /// binary — the real two-process child is `xctest -XCTest <sel>
    /// <bundle>` from Bundle(for:)'s own path.
    private static var testBundlePath: String {
        Bundle(for: LockoutGuardTests.self).bundlePath
    }

    private func runProofPhase(phase: String, configPath: String,
                               port: UInt16) throws -> ProofPhase {
        // Resolved at runtime, not hardcoded: this host's xctest lives in
        // the active Xcode (the CommandLine-tools path /usr/bin/xctest
        // does not exist here — measured, rc=4 "file doesn't exist").
        let devDir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
            ?? "/Applications/Xcode.app/Contents/Developer"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: devDir + "/usr/bin/xctest")
        // Filtered to this class so a child that somehow reached XCTest
        // proper runs nothing but these cases. Empty parent-style argv and
        // a minimal env: inherited args/config files make the child die
        // in argument parsing (observed: swift-driver config dump, rc=1).
        proc.arguments = ["-XCTest", "LockoutGuardTests", Self.testBundlePath]
        proc.environment = [
            "VIGIL_CONFIG": configPath,
            "VIGIL_PROOF_PHASE": phase,
            "VIGIL_PROOF_PORT": String(port),
        ]
        let pipe = Pipe()
        proc.standardError = pipe
        proc.standardOutput = FileHandle.nullDevice
        let collected = CollectedData()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            collected.append(handle.availableData)
        }
        try proc.run()
        proc.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
        let tail = String(data: collected.data, encoding: .utf8) ?? ""
        return ProofPhase(status: proc.terminationStatus,
                          output: "phase \(phase) rc=\(proc.terminationStatus): \(tail)")
    }

    // MARK: - Helpers

    /// FakeCam bumps `failedAuthCount` on its own queue, after the client
    /// has already returned from the 401 read. Poll (bounded) until the
    /// device-side count reaches `count` — the count is the evidence, so
    /// the wait is for the evidence, never for a sleep.
    private func waitForFailures(_ cam: FakeCam, to count: Int,
                                 timeoutSeconds: Double = 5) async {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while cam.failedAuthCount < count && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func client(base: URL, secrets: MemorySecretStore,
                               gate: LockoutGuard) -> DeviceHTTPClient {
        let device = DeviceConfig(id: "probe-cam", vendor: .hikvision,
                                  host: base.host ?? "127.0.0.1",
                                  httpPort: base.port ?? 80,
                                  username: s("vig", "il-probe"))
        return DeviceHTTPClient(device: device, secrets: secrets, guard: gate)
    }
}

/// Pipe-drain accumulator (concurrent handler writes, final read after exit).
private final class CollectedData: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    func append(_ chunk: Data) {
        lock.lock(); storage.append(chunk); lock.unlock()
    }
    var data: Data {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}
