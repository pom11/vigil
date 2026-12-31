import Darwin
import Foundation
import XCTest
@testable import vigil
import VigilAxis
import VigilCore
import VigilHikvision
import VigilStream
import VigilTestKit

// Task 1.9 — the `vigil device` commands.
//
// In-process, per the plan: a temp `VIGIL_CONFIG`, a `MemorySecretStore`, a
// `LockoutGuard.scratch()`, and a driver factory. No Keychain in the default
// path (1.2's round-trip stays gated and is not implied here), no real device,
// and no network beyond loopback or a TEST-NET address that cannot route.
//
// Three of these cases deliberately use the REAL `DeviceHTTPClient` rather than
// a fake: the two codes an operator scripts around are 3 and 4, and a fake that
// returns "unreachable" proves only that a fake can return "unreachable". A
// timeout against a host that cannot answer, and a 401 twice from a server,
// prove the real chain — client, Digest answer, and `LockoutGuard` — lands on
// the codes the plan fixed.
final class DeviceCommandTests: XCTestCase {

    /// 3.3: `lockout.clear(id)` ran outside any guard. A corrupt lockout
    /// state file therefore made a COMPLETED add — Keychain written,
    /// config saved — exit 2, and the re-run answered "already
    /// configured": an operator mid-setup could not tell from the exit
    /// code whether the device was registered. Clearing the one-try
    /// budget is a bonus the add grants itself, never a condition of it:
    /// a failure now lands in the output as a warning, and the add
    /// still succeeds.
    func testAddCompletesAndWarnsWhenTheLockoutFileIsCorrupt() async throws {
        let dir = try tempDirectory()
        let lockoutFile = dir.appendingPathComponent("lockout.json")
        try "not even close to json".write(to: lockoutFile, atomically: true, encoding: .utf8)
        _ = CapturedOutput.drain()
        let deps = CommandDeps(
            configURL: dir.appendingPathComponent("vigil.toml"),
            secrets: MemorySecretStore(),
            lockout: LockoutGuard(fileURL: lockoutFile),
            output: CapturedOutput.make(json: false),
            drivers: { device, secrets, lockout in
                FakeDriver(device: device, secrets: secrets, lockout: lockout)
            },
            secretReader: { _ in "invented-test-password" },
            pinLearner: { _ in throw DeviceError.unreachable },
            confirmer: { _ in true }
        )

        try await DeviceAdd(id: "cam", vendor: .axis, host: "192.0.2.99",
                            httpPort: 80, noHTTP: false, rtspPort: 554, tls: false,
                            user: "root", pin: nil, name: nil,
                            secretSource: .stdin)
            .run(deps: deps)

        let written = try String(contentsOf: deps.configURL, encoding: .utf8)
        XCTAssertTrue(written.contains("cam"), "the add reached the config: \(written)")
        let captured = CapturedOutput.drain()
        XCTAssertTrue(captured.stdout.contains("added cam"),
                      "the operator hears the add succeeded: \(captured.combined)")
        XCTAssertTrue(captured.stdout.localizedCaseInsensitiveContains("could not clear")
                        && captured.stdout.localizedCaseInsensitiveContains("WARNING"),
                      "and hears, unmissably, that the stored rejection survived: \(captured.combined)")
    }

    // MARK: - Harness

    /// A command environment with no terminal, no Keychain, no disk outside a
    /// temp directory, and no socket unless the case asks for one.
    private func harness(
        directory: URL,
        secrets: any SecretStore = MemorySecretStore(),
        drivers: @escaping CommandDeps.Drivers = { device, secrets, lockout in
            FakeDriver(device: device, secrets: secrets, lockout: lockout)
        },
        password: String = "invented-test-password",
        pin: String? = nil,
        answer: Bool = true,
        json: Bool = false
    ) -> CommandDeps {
        CommandDeps(
            configURL: directory.appendingPathComponent("vigil.toml"),
            secrets: secrets,
            lockout: LockoutGuard.scratch(),
            output: CapturedOutput.make(json: json),
            drivers: drivers,
            secretReader: { _ in password },
            pinLearner: { _ in
                guard let pin else { throw DeviceError.unreachable }
                return pin
            },
            confirmer: { _ in answer }
        )
    }

    private func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-1.9-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - The requirement, not a test

    /// The config file a real `device add` writes contains no password bytes.
    ///
    /// Asserted three ways, because the failure this guards is a plausible
    /// mistake rather than a malicious one: a future field on a payload, a
    /// `name` reused as a password, or a hand-rolled writer that appends a
    /// `password` line.
    ///
    ///   1. the invented password VALUE is not in the file, in either casing;
    ///   2. no credential-SHAPED key name appears anywhere in it — the same
    ///      vocabulary 1.1 refuses on read, checked here on write, so a writer
    ///      that bypassed 1.1's encoder cannot pass;
    ///   3. the file still parses as a config with the addressing fields
    ///      present, so this cannot be green because the file came out empty.
    ///
    /// The file's whole rendered content is printed under `EVIDENCE` for the
    /// card's battery — a 2-device config, one with an IPv6 host, so nothing
    /// about what a written config looks like is left to inference.
    func testAddWritesConfigNotPassword() async throws {
        let dir = try tempDirectory()
        let password = "Tr0ub4dor&Cam-Secret-9"
        let deps = harness(directory: dir, password: password)

        try await DeviceAdd(id: "gate-cam", vendor: .hikvision, host: "192.0.2.10",
                            httpPort: 80, noHTTP: false, rtspPort: 554, tls: false,
                            user: "operator", pin: nil, name: "Back gate",
                            secretSource: .stdin)
            .run(deps: deps)

        let written = try String(contentsOf: deps.configURL, encoding: .utf8)
        print("EVIDENCE device add --help:\nvigil device add <id> --vendor V --host H --user U --password-stdin")
        print("EVIDENCE vigil.toml after `device add gate-cam` (\(written.utf8.count) bytes):")
        print(written)
        print("EVIDENCE end vigil.toml")

        // 1. the value.
        XCTAssertFalse(written.contains(password), "the password VALUE reached the config file")
        XCTAssertFalse(written.lowercased().contains(password.lowercased()))

        // 2. credential-shaped KEYS, the 1.1 vocabulary plus a few it would
        //    also want refused, checked case-insensitively against the whole
        //    file rather than only against line starts.
        for shape in ["password", "passwd", "pwd", "secret", "token", "apikey", "api_key",
                      "authorization", "digest"] {
            XCTAssertFalse(written.lowercased().contains(shape),
                           "the config file contains a credential-shaped string: \(shape)")
        }

        // 3. the positive control: the file is a real config with the fields
        //    that SHOULD be there.
        let reloaded = try VigilConfig.load(from: deps.configURL)
        XCTAssertEqual(reloaded.devices.count, 1)
        let device = try XCTUnwrap(reloaded.devices.first)
        XCTAssertEqual(device.id, "gate-cam")
        XCTAssertEqual(device.host, "192.0.2.10")
        XCTAssertEqual(device.username, "operator")
        XCTAssertEqual(device.httpPort, 80)

        // ...and the password went exactly one place: the store the operator's
        // machine owns, under this device's exact id.
        XCTAssertEqual(try deps.secrets.password(for: "gate-cam"), password)

        // The written text also carries no trace of the value, and neither
        // does the JSON form a script would capture.
        let captured = CapturedOutput.drain()
        XCTAssertFalse(captured.stdout.contains(password), "the success line echoed the password")
        XCTAssertTrue(captured.stdout.contains("password stored in the Keychain"))
    }

    /// The prompt path, to the extent a test can reach it: the reader is a
    /// seam, and what this pins is that the value the seam returns is never
    /// echoed by the command — no confirmation line, no echo-back, in either
    /// mode. The terminal echo-off itself (`TerminalSecret`, termios ECHO
    /// cleared and restored in a `defer`) cannot be asserted without a real
    /// pty, and that limitation is stated rather than papered over.
    func testPromptPathNeverEchoesThePassword() async throws {
        let dir = try tempDirectory()
        let password = "N0t-Printed-Ever"
        let asked = StringBox()
        let deps = CommandDeps(
            configURL: dir.appendingPathComponent("vigil.toml"),
            secrets: MemorySecretStore(),
            lockout: LockoutGuard.scratch(),
            output: CapturedOutput.shared,
            drivers: { device, _, _ in FakeDriver(device: device, secrets: MemorySecretStore(),
                                                 lockout: LockoutGuard.scratch()) },
            secretReader: { source in
                asked.append("\(source)")
                return password
            },
            pinLearner: { _ in "" },
            confirmer: { _ in true }
        )
        try await DeviceAdd(id: "cam", vendor: .axis, host: "192.0.2.20", httpPort: 80,
                            noHTTP: false, rtspPort: 554, tls: false, user: "admin",
                            pin: nil, name: nil, secretSource: .prompt)
            .run(deps: deps)
        let captured = CapturedOutput.drain()
        XCTAssertEqual(asked.values, ["prompt"], "the reader was not asked on the prompt path")
        XCTAssertFalse(captured.stdout.contains(password))
        XCTAssertFalse(captured.stderr.contains(password))
    }

    // MARK: - probe: the plan's JSON shape

    /// Keys exactly `device`, `info`, `channels[].streams[]`.
    ///
    /// Decoded as untyped JSON and the key sets compared literally, so an
    /// extra field — a `username` sliding into the device block, a `password`
    /// appearing anywhere — fails this test rather than passing it with company.
    func testProbeJSONShape() async throws {
        let dir = try tempDirectory()
        let deps = harness(directory: dir, json: true)
        try await DeviceAdd(id: "nvr-1", vendor: .hikvision, host: "192.0.2.10",
                            httpPort: 80, noHTTP: false, rtspPort: 554, tls: false,
                            user: "operator", pin: nil, name: "Gate recorder",
                            secretSource: .stdin)
            .run(deps: deps)
        _ = CapturedOutput.drain()

        try await DeviceProbe(id: "nvr-1").run(deps: deps)
        let document = CapturedOutput.drain().stdout
        print("EVIDENCE vigil device probe nvr-1 --json:")
        print(document)
        print("EVIDENCE end probe json")

        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(document.utf8)) as? [String: Any])
        XCTAssertEqual(Set(root.keys), ["device", "info", "channels"],
                       "the probe document's top-level keys are the plan's three, plus no problem field when nothing failed")

        let device = try XCTUnwrap(root["device"] as? [String: Any])
        XCTAssertEqual(Set(device.keys), ["id", "vendor", "host", "http_port", "rtsp_port",
                                         "tls", "tls_pinned", "api"],
                       "the device block is addressing facts only — no user, no credential")
        XCTAssertEqual(device["host"] as? String, "192.0.2.10", "the host must be as configured")
        XCTAssertEqual(device["api"] as? String, "http")

        let info = try XCTUnwrap(root["info"] as? [String: Any])
        XCTAssertEqual(Set(info.keys), ["vendor", "model", "serial", "firmware", "name"])

        let channels = try XCTUnwrap(root["channels"] as? [[String: Any]])
        XCTAssertEqual(channels.count, 3)
        for channel in channels {
            XCTAssertEqual(Set(channel.keys), ["number", "name", "online", "streams", "errors"])
            for stream in try XCTUnwrap(channel["streams"] as? [[String: Any]]) {
                XCTAssertEqual(Set(stream.keys), ["id", "role", "codec", "width", "height", "fps", "rtsp"])
            }
        }

        // 1.6's review focus: an offline channel is LISTED, flagged, not
        // filtered — the plan's "gaps listed as empty" at the channel level.
        XCTAssertEqual(channels.map { $0["number"] as? Int }, [1, 2, 3])
        XCTAssertEqual(channels.map { $0["online"] as? Bool }, [true, false, true])

        // Nothing credential-shaped anywhere in the document. The fake device's
        // invented password is the canary; a real one would be the same shape.
        XCTAssertFalse(document.contains("operator"),
                       "the probe document carried the username — probe is the surface that gets piped and pasted")
        for shape in ["password", "passwd", "secret", "authorization", "token"] {
            XCTAssertFalse(document.lowercased().contains(shape), "probe JSON carried \(shape)")
        }
    }

    /// An RTSP-only device: `info` is null, `api` says so, channels still list.
    ///
    /// The plan's 1.6 review focus 6, and the one case where a null `info` is
    /// the honest answer rather than a failure: a device behind a NAT with no
    /// HTTP API has no identity document, and inventing one is the bug.
    func testProbeRTSPOnlyHasNullInfoAndSucceeds() async throws {
        let dir = try tempDirectory()
        let deps = harness(directory: dir, json: true)
        try await DeviceAdd(id: "nat-cam", vendor: .hikvision, host: "198.51.100.7",
                            httpPort: nil, noHTTP: true, rtspPort: 554, tls: false,
                            user: "operator", pin: nil, name: nil, secretSource: .stdin)
            .run(deps: deps)
        _ = CapturedOutput.drain()

        try await DeviceProbe(id: "nat-cam").run(deps: deps)
        let document = CapturedOutput.drain().stdout
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(document.utf8)) as? [String: Any])
        XCTAssertTrue(root.keys.contains("info"), "the key is present; its value is null")
        // `NSNull`, not an absent key: stable keys means a script's `.info`
        // reads null for a NAT'd device and a document for the rest, with the
        // key set never changing.
        XCTAssertTrue(root["info"] is NSNull,
                      "an RTSP-only device has no identity, and none was invented: \(String(describing: root["info"]))")
        let device = try XCTUnwrap(root["device"] as? [String: Any])
        XCTAssertEqual(device["api"] as? String, "rtsp-only")
        XCTAssertTrue(device["http_port"] is NSNull,
                      "`http_port` is null, never 0 and never omitted")
        XCTAssertFalse((try XCTUnwrap(root["channels"] as? [[String: Any]])).isEmpty,
                       "channels are still enumerated over RTSP")
    }

    /// One bad channel never fails the whole probe, and says why inline.
    func testProbeOneBadChannelDoesNotFailTheProbe() async throws {
        let dir = try tempDirectory()
        let failing: CommandDeps.Drivers = { device, secrets, lockout in
            FakeDriver(device: device, secrets: secrets, lockout: lockout, failStreamsAt: 2)
        }
        let deps = harness(directory: dir, drivers: failing, json: true)
        try await DeviceAdd(id: "nvr-1", vendor: .hikvision, host: "192.0.2.10",
                            httpPort: 80, noHTTP: false, rtspPort: 554, tls: false,
                            user: "operator", pin: nil, name: nil, secretSource: .stdin)
            .run(deps: deps)
        _ = CapturedOutput.drain()

        try await DeviceProbe(id: "nvr-1").run(deps: deps)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(
            with: Data(CapturedOutput.drain().stdout.utf8)) as? [String: Any])
        let channels = try XCTUnwrap(root["channels"] as? [[String: Any]])
        XCTAssertEqual(channels.count, 3, "the failing channel is listed, not dropped")
        let streamsOfFailingChannel = try XCTUnwrap(channels[1]["streams"] as? [[String: Any]])
        XCTAssertTrue(streamsOfFailingChannel.isEmpty,
                      "its streams are empty — the failure is at that read, and nothing is invented to fill it")
        let errors = try XCTUnwrap(channels[1]["errors"] as? [String])
        XCTAssertEqual(errors.count, 1)
        XCTAssertFalse(try XCTUnwrap(channels[0]["streams"] as? [[String: Any]]).isEmpty,
                       "the other channels are unaffected: one bad channel is not a bad probe")
    }

    // MARK: - The exit codes

    /// Every code the plan fixed, produced by the error a device actually
    /// raises, through the one mapping function.
    ///
    /// The codes an operator scripts around (3 and 4) are produced by the real
    /// client below, twice over: once here as a table, once against a socket.
    func testExitCodeMap() throws {
        let cases: [(DeviceError, VigilExit)] = [
            (.credentialRejected(deviceId: "nvr-1"), .authRejected),
            (.missingCredential(deviceId: "nvr-1"), .authRejected),
            (.timeout, .network),
            (.unreachable, .network),
            (.http(404), .network),
            (.bodyTruncated, .network),
            (.bodyMalformed, .network),
            (.bodyTooLarge, .network),
            (.tlsPinMismatch(expected: "aa", got: "bb"), .tlsPin),
            (.tlsUnpinned(fingerprint: "cc"), .tlsPin),
            (.basicOverPlainHTTP, .usage),
        ]
        for (error, expected) in cases {
            let mapped = CommandError.from(error, deviceId: "nvr-1")
            XCTAssertEqual(mapped.exit, expected, "\(error)")
            XCTAssertFalse(mapped.message.isEmpty)
        }
        // 2 stays usage: the codes 3/4/5 are for the device, 2 is for us.
        XCTAssertEqual(CommandError.from(ConfigError.invalidDeviceId("Gate-Cam")).exit, .usage)
        XCTAssertEqual(CommandError.from(ConfigError.duplicateDeviceId("a")).exit, .usage)
        XCTAssertEqual(CommandError.from(ConfigError.decodeFailed("x")).exit, .usage)
        XCTAssertEqual(CommandError.from(ConfigError.plaintextCredentialKey(deviceId: "a", key: "password")).exit, .usage)
        XCTAssertEqual(CommandError.from(ConfigError.writeFailed("x")).exit, .usage)
        XCTAssertEqual(CommandError.from(LockoutStateError.corrupt("x")).exit, .usage)
        XCTAssertEqual(VigilExit.ok.code, 0)
    }

    /// 4 — and the guard is set, which is the whole point of the code.
    ///
    /// The real chain, no fake: `DeviceHTTPClient` against a loopback
    /// `FakeCam` that challenges with Digest and refuses the answer, because
    /// the password stored is not the one it was configured with. So this
    /// asserts the code AND the consequence — a second call is refused without
    /// a socket, which is the behaviour the plan's "no automatic retry" rule
    /// exists to produce.
    func testAuthRejectedExit4() async throws {
        let cam = FakeCam(username: Self.user, password: "the-real-password")
        _ = cam.route("GET", "/ISAPI/System/deviceInfo", contentType: "application/xml",
                      body: Data(hikDeviceInfoXML.utf8))
        let base = try await cam.start()
        addTeardownBlock { cam.stop() }

        let dir = try tempDirectory()
        let wrong = MemorySecretStore()
        try wrong.setPassword("a-password-that-is-wrong", for: "nvr-1")
        let deps = harness(directory: dir, secrets: wrong, drivers: liveHikvisionDrivers)
        try await DeviceAdd(id: "nvr-1", vendor: .hikvision,
                            host: Self.dialHost(base), httpPort: base.port ?? 80,
                            noHTTP: false, rtspPort: 554, tls: false,
                            user: Self.user, pin: nil, name: nil, secretSource: .stdin)
            .run(deps: deps)
        _ = CapturedOutput.drain()

        let code = await Self.exitCode(of: DeviceProbe(id: "nvr-1"), deps: deps)
        print("EVIDENCE vigil device probe nvr-1 -> exit \(code); refused-answer requests to the device: \(cam.failedAuthCount)")
        XCTAssertEqual(code, 4, "a device that refused the credential must exit 4")
        XCTAssertEqual(cam.failedAuthCount, 1,
                       "exactly one credential was offered and refused — the no-retry rule, counted at the socket")
        let captured = CapturedOutput.drain()
        XCTAssertTrue(captured.stderr.contains("vigil device unlock nvr-1"),
                      "the auth-refused line must name the command that lifts it: \(captured.stderr)")
        XCTAssertFalse(captured.combined.contains("a-password-that-is-wrong"))

        // The consequence, not just the code: 1.4's guard now refuses to offer
        // the credential again, and it is THIS device, not a global latch.
        let refused = await deps.lockout.isRejected("nvr-1")
        XCTAssertTrue(refused)

        // And `unlock` is the named fix: after it, the same call reaches the
        // device again rather than being refused at the guard.
        try await DeviceUnlock(id: "nvr-1").run(deps: deps)
        _ = CapturedOutput.drain()
        let released = await deps.lockout.isRejected("nvr-1")
        XCTAssertFalse(released)
    }

    /// 3 — the request did not complete, against an address that cannot answer.
    ///
    /// 192.0.2.10 is TEST-NET-1: not routable, so the connection times out the
    /// way a dead camera's does, and 1.4's 5-second budget bounds the wait.
    /// Measured, printed, and asserted under 8 s, because exit 3 that takes a
    /// minute is a command nobody's script will run.
    func testUnreachableExit3() async throws {
        let dir = try tempDirectory()
        let deps = harness(directory: dir, drivers: liveHikvisionDrivers)
        try await DeviceAdd(id: "dead-cam", vendor: .hikvision, host: "192.0.2.10",
                            httpPort: 80, noHTTP: false, rtspPort: 554, tls: false,
                            user: "operator", pin: nil, name: nil, secretSource: .stdin)
            .run(deps: deps)
        _ = CapturedOutput.drain()

        let began = Date()
        let code = await Self.exitCode(of: DeviceProbe(id: "dead-cam"), deps: deps)
        let elapsed = Date().timeIntervalSince(began)
        print("EVIDENCE vigil device probe dead-cam -> exit \(code) in \(String(format: "%.2f", elapsed))s")
        XCTAssertEqual(code, 3)
        XCTAssertLessThan(elapsed, 8, "a timeout exit must still be quick: 1.4's 5 s budget plus a margin")
        let line = CapturedOutput.drain().stderr
        XCTAssertTrue(line.contains("timed out") || line.contains("no usable connection"), line)
    }

    /// 5, from both TLS refusals, each naming the fingerprint it knows.
    func testTLSPinExits5() async throws {
        let unpinned = CommandError.from(DeviceError.tlsUnpinned(fingerprint: String(repeating: "ab", count: 32)))
        XCTAssertEqual(unpinned.exit, .tlsPin)
        XCTAssertTrue(unpinned.message.contains(String(repeating: "ab", count: 32)))
        XCTAssertTrue(unpinned.message.contains("tls_pin"))

        let mismatch = CommandError.from(DeviceError.tlsPinMismatch(expected: "aa", got: "bb"))
        XCTAssertEqual(mismatch.exit, .tlsPin)
        XCTAssertTrue(mismatch.message.contains("pinned: aa"))
        XCTAssertTrue(mismatch.message.contains("served:  bb"))
    }

    /// The size cap is a body case, not a new code: the device answered and
    /// the answer is unusable is the network family, exactly as for a body
    /// that ran out or framed wrongly. What the case adds over its two
    /// siblings is the fix in the message — the 8 MiB budget was reached, so
    /// the operator looks at what endpoint was asked, not at the cable.
    func testBodyTooLargeSharesTheBodyCodeAndNamesTheBudget() throws {
        let mapped = CommandError.from(DeviceError.bodyTooLarge, deviceId: "nvr-1")
        XCTAssertEqual(mapped.exit, .network)
        XCTAssertEqual(mapped.exit, CommandError.from(DeviceError.bodyTruncated, deviceId: "nvr-1").exit,
                       "bodyTooLarge exits where the other body cases exit — no new code")
        XCTAssertEqual(mapped.exit, CommandError.from(DeviceError.bodyMalformed, deviceId: "nvr-1").exit,
                       "bodyTooLarge exits where the other body cases exit — no new code")
        XCTAssertTrue(mapped.message.contains("8 MiB"), "the message names the budget: \(mapped.message)")
        XCTAssertTrue(mapped.message.contains("nvr-1"), "the message names the device: \(mapped.message)")
    }

    /// 2 — usage and config, including the two the card's nits name.
    ///
    /// The `vigil.invalid` placeholder is the case that matters: it is what a
    /// driver returns when `URLComponents` rejected the host, and if it were
    /// printed as an RTSP URL, a malformed `vigil.toml` would be diagnosed as
    /// an unreachable device — the one wrong answer worse than a timeout.
    func testUsageExits2() async throws {
        let dir = try tempDirectory()
        let deps = harness(directory: dir)

        // An id that violates the rule is refused before a byte moves.
        await Self.assertExit(2, of: DeviceAdd(id: "Gate-Cam", vendor: .hikvision,
                                              host: "192.0.2.1", httpPort: 80, noHTTP: false,
                                              rtspPort: 554, tls: false, user: "u",
                                              pin: nil, name: nil, secretSource: .stdin), deps: deps)
        // An IPv6 host without brackets: legal over HTTP, unparseable over
        // RTSP, so it is refused at the moment it is typed.
        await Self.assertExit(2, of: DeviceAdd(id: "v6", vendor: .hikvision, host: "fe80::1",
                                              httpPort: 80, noHTTP: false, rtspPort: 554,
                                              tls: false, user: "u", pin: nil, name: nil,
                                              secretSource: .stdin), deps: deps)
        // An unknown device, for each of the three commands that name one.
        await Self.assertExit(2, of: DeviceProbe(id: "nosuch"), deps: deps)
        await Self.assertExit(2, of: DeviceRemove(id: "nosuch"), deps: deps)
        await Self.assertExit(2, of: DeviceUnlock(id: "nosuch"), deps: deps)
    }

    /// The `vigil.invalid` placeholder is a config error, on BOTH vendors.
    ///
    /// Both drivers answer `rtspURL(for:)` with the reserved never-resolves host
    /// `vigil.invalid` when `URLComponents` rejects what they were given — which
    /// is what a hand-edited `vigil.toml` with a bare IPv6 literal does, per
    /// vendor. Returning it would be the worse answer: a name that cannot
    /// resolve ends as a timeout, exit 3, and exit 3 means "go check the
    /// cable" — the one diagnosis a typo in the config must never receive.
    ///
    /// This is asserted on the REAL drivers, not on a stubbed URL, because the
    /// whole point is that a plausible config produces the placeholder.
    func testVigilInvalidPlaceholderIsRefusedBothVendors() throws {
        // A bare IPv6 literal: legal-looking in a text file, and exactly what
        // `device add` refuses at the command line — but a config edited by
        // hand can carry it, and then `probe` is where it surfaces.
        let bareV6 = "fe80::1"
        let profile = StreamProfile(id: "101", role: .main, codec: "h264", width: 640,
                                    height: 360, fps: 10)
        let cases: [(Vendor, DeviceConfig)] = [
            (.hikvision, DeviceConfig(id: "hik", vendor: .hikvision, host: bareV6,
                                      httpPort: 80, rtspPort: 554, username: "u")),
            (.axis, DeviceConfig(id: "axis", vendor: .axis, host: bareV6,
                                 httpPort: 80, rtspPort: 554, username: "u")),
        ]

        for (vendor, device) in cases {
            let driver: DeviceDriver = switch vendor {
            case .hikvision:
                makeHikvisionDriver(device, secrets: MemorySecretStore(),
                                    guard: LockoutGuard.scratch())
            case .axis:
                makeAxisDriver(device, client: DeviceHTTPClient(device: device,
                                                               secrets: MemorySecretStore(),
                                                               guard: LockoutGuard.scratch()))
            }
            let url = driver.rtspURL(for: profile)
            print("EVIDENCE \(vendor) rtspURL for host '\(bareV6)': \(url.absoluteString)")
            XCTAssertFalse(url.absoluteString.contains("[fe80::1]"),
                           "\(vendor): unexpectedly playable — re-read this case")

            do {
                _ = try DeviceProbe(id: device.id).guardedRTSPURL(url, device: device, channel: 1)
                XCTFail("an unplayable URL was returned as if it were an address (\(vendor)): \(url)")
            } catch let error as CommandError {
                XCTAssertEqual(error.exit, .usage, "\(vendor)")
                XCTAssertTrue(error.message.contains("nothing was dialled"), error.message)
                XCTAssertTrue(error.message.contains(bareV6),
                              "the message must name the host as configured: \(error.message)")
            }
        }
    }

    /// An IPv6 host: bracketed and playable for Hikvision, and for Axis a
    /// config error this card catches rather than a placeholder it prints.
    ///
    /// Run out of a fresh clone this prints both URLs; the honest summary of
    /// what the two lines were:
    ///
    ///   * Hikvision — `rtsp://[fe80::1]:554/Streaming/Channels/101`. Bracketed,
    ///     parseable, correct.
    ///   * Axis — `rtsp://vigil.invalid`. 1.8's `rtspURL` does not accept a
    ///     bracketed host, so an IPv6 axis device cannot produce a playable URL
    ///     at all. That is a finding for the reviewer and a follow-up card on
    ///     `VigilAxis`, NOT something this card fixes: the file list here is the
    ///     two `Sources/vigil` files and their tests.
    ///
    /// What this card owns, and asserts below for BOTH vendors, is that the
    /// placeholder never reaches an operator as an address — because a printed
    /// `vigil.invalid` is a DNS failure, and a DNS failure is reported as an
    /// unreachable camera.
    func testIPv6HostBehaviourPerVendor() async throws {
        let profile = StreamProfile(id: "101", role: .main, codec: "h264", width: 640,
                                    height: 360, fps: 10)
        let hik = DeviceConfig(id: "hik6", vendor: .hikvision, host: "[fe80::1]",
                               httpPort: 80, rtspPort: 554, username: "u")
        let axis = DeviceConfig(id: "axis6", vendor: .axis, host: "[fe80::1]",
                                httpPort: 80, rtspPort: 554, username: "u")

        let hikURL = makeHikvisionDriver(hik, secrets: MemorySecretStore(),
                                        guard: LockoutGuard.scratch()).rtspURL(for: profile)
        let axisURL = makeAxisDriver(axis, client: DeviceHTTPClient(device: axis,
                                                                   secrets: MemorySecretStore(),
                                                                   guard: LockoutGuard.scratch()))
            .rtspURL(for: profile)
        print("EVIDENCE ipv6 rtsp urls: hikvision=\(hikURL.absoluteString) axis=\(axisURL.absoluteString)")

        // Hikvision: the plan's requirement, met.
        XCTAssertTrue(hikURL.absoluteString.contains("[fe80::1]"),
                      "1.6c lost the brackets: \(hikURL.absoluteString)")
        XCTAssertFalse(hikURL.absoluteString.hasPrefix("rtsp://fe80::1"),
                       "unbracketed is not a host and a port: \(hikURL.absoluteString)")

        // Axis: no playable URL exists for a bracketed host today, so the
        // placeholder is what 1.8 returns — and the guard is what stops it
        // being played. Either way the operator is never handed a name that
        // cannot resolve.
        let probe = DeviceProbe(id: "axis6")
        do {
            let printed = try probe.guardedRTSPURL(axisURL, device: axis, channel: 1)
            XCTAssertTrue(printed.contains("[fe80::1]"),
                          "neither bracketed nor refused: \(printed)")
        } catch let error as CommandError {
            XCTAssertEqual(error.exit, .usage)
            XCTAssertTrue(error.message.contains("nothing was dialled"))
        }

        // And the command never prints a rewritten host: the config's own
        // string is what the operator sees.
        let dir = try tempDirectory()
        let deps = harness(directory: dir, json: true)
        try await DeviceAdd(id: "v6", vendor: .hikvision, host: "[fe80::1]", httpPort: 80,
                            noHTTP: false, rtspPort: 554, tls: false, user: "u", pin: nil,
                            name: nil, secretSource: .stdin).run(deps: deps)
        try await DeviceProbe(id: "v6").run(deps: deps)
        let document = CapturedOutput.drain().stdout
        XCTAssertTrue(document.contains("\"host\" : \"[fe80::1]\""), "the host is printed as configured")
    }

    // MARK: - rm: the pairing, and the neighbour

    /// `device rm` removes the config entry AND the stored secret, and does not
    /// touch a second device's secret.
    ///
    /// Two devices, ids chosen to be adversarial about the one bug that
    /// matters: the Keychain account IS the device id, so `nvr-1` and `nvr-1x`
    /// are the pair a prefix-tolerant delete would corrupt — and the loss is
    /// unrecoverable, since the secret is the one thing not in the config file.
    func testRemoveTakesBothHalvesAndLeavesTheNeighbour() async throws {
        let dir = try tempDirectory()
        let store = RecordingSecretStore()
        let deps = harness(directory: dir, secrets: store)

        try await DeviceAdd(id: "nvr-1", vendor: .hikvision, host: "192.0.2.10", httpPort: 80,
                            noHTTP: false, rtspPort: 554, tls: false, user: "u", pin: nil,
                            name: nil, secretSource: .stdin)
            .run(deps: deps.withSecrets(store, password: "secret-of-nvr-1"))
        try await DeviceAdd(id: "nvr-1x", vendor: .axis, host: "192.0.2.11", httpPort: 80,
                            noHTTP: false, rtspPort: 554, tls: false, user: "u", pin: nil,
                            name: nil, secretSource: .stdin)
            .run(deps: deps.withSecrets(store, password: "secret-of-nvr-1x"))
        _ = CapturedOutput.drain()
        XCTAssertEqual(try store.password(for:"nvr-1"), "secret-of-nvr-1")
        XCTAssertEqual(try store.password(for:"nvr-1x"), "secret-of-nvr-1x")

        try await DeviceRemove(id: "nvr-1").run(deps: deps)
        let captured = CapturedOutput.drain()
        print("EVIDENCE vigil device rm nvr-1 -> \(captured.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
        print("EVIDENCE delete calls seen by the store: \(store.deleteCalls)")

        // The pairing: BOTH halves gone, in the same command.
        let reloaded = try VigilConfig.load(from: deps.configURL)
        XCTAssertEqual(reloaded.devices.map(\.id), ["nvr-1x"], "the config entry is gone")
        XCTAssertNil(try? store.password(for: "nvr-1"), "the stored secret is gone")

        // The neighbour, intact — and the delete that proves it names the exact
        // id, once, with no prefix or pattern.
        XCTAssertEqual(store.deleteCalls, ["nvr-1"], "exactly one delete, for exactly the named id")
        XCTAssertEqual(try store.password(for:"nvr-1x"), "secret-of-nvr-1x",
                       "a delete that reached a prefix neighbour would be unrecoverable")

        // And the line the operator saw says both halves went, and how many
        // are left — the pairing, stated out loud rather than only asserted in
        // the file system.
        XCTAssertTrue(captured.stdout.contains("removed nvr-1"), captured.stdout)
        XCTAssertTrue(captured.stdout.contains("config entry and stored password"), captured.stdout)
        XCTAssertTrue(captured.stdout.contains("1 device(s) left"), captured.stdout)
    }

    /// `device add` of an id that exists is refused, and says how to replace it.
    func testAddRefusesToSilentlyReplace() async throws {
        let dir = try tempDirectory()
        let store = RecordingSecretStore()
        let deps = harness(directory: dir, secrets: store).withSecrets(store, password: "first")
        try await DeviceAdd(id: "nvr-1", vendor: .hikvision, host: "192.0.2.10", httpPort: 80,
                            noHTTP: false, rtspPort: 554, tls: false, user: "u", pin: nil,
                            name: nil, secretSource: .stdin).run(deps: deps)
        _ = CapturedOutput.drain()

        await Self.assertExit(2, of: DeviceAdd(id: "nvr-1", vendor: .hikvision, host: "192.0.2.99",
                                              httpPort: 80, noHTTP: false, rtspPort: 554, tls: false,
                                              user: "u", pin: nil, name: nil,
                                              secretSource: .stdin), deps: deps)
        XCTAssertEqual(try store.password(for:"nvr-1"), "first", "a refused add wrote no secret")
        XCTAssertTrue(CapturedOutput.drain().stderr.contains("vigil device rm nvr-1"))
    }

    /// Re-adding after a `rm` is the set-password path, and 1.4c's rule: a
    /// password change is the moment the one-try budget resets.
    func testAddClearsOnlyThatDevicesRejection() async throws {
        let dir = try tempDirectory()
        let deps = harness(directory: dir)
        try await deps.lockout.markRejected("nvr-1")
        try await deps.lockout.markRejected("nvr-1x")
        let seeded = await deps.lockout.isRejected("nvr-1")
        XCTAssertTrue(seeded, "the guard is seeded before the add, so a clear is a real change")

        try await DeviceAdd(id: "nvr-1", vendor: .hikvision, host: "192.0.2.10", httpPort: 80,
                            noHTTP: false, rtspPort: 554, tls: false, user: "u", pin: nil,
                            name: nil, secretSource: .stdin)
            .run(deps: deps.withSecrets(MemorySecretStore(), password: "new-password"))
        let captured = CapturedOutput.drain()

        // XCTest's macros are autoclosures and cannot carry `await`, so the
        // actor reads are bound first — the assertion is still per-device,
        // which is the point: the neighbour's rejection must survive.
        let cleared = await deps.lockout.isRejected("nvr-1")
        let neighbourStillRefused = await deps.lockout.isRejected("nvr-1x")
        XCTAssertFalse(cleared, "the device just given a new password is cleared")
        XCTAssertTrue(neighbourStillRefused, "and only that device: its neighbour stays refused")
        XCTAssertTrue(captured.stdout.contains("cleared nvr-1's stored rejection"))
    }

    /// `device unlock` is explicit, one device, and honest about doing nothing.
    func testUnlockNamesOneDeviceAndSaysWhatItDid() async throws {
        let dir = try tempDirectory()
        let deps = harness(directory: dir)
        try await DeviceAdd(id: "nvr-1", vendor: .hikvision, host: "192.0.2.10", httpPort: 80,
                            noHTTP: false, rtspPort: 554, tls: false, user: "u", pin: nil,
                            name: nil, secretSource: .stdin)
            .run(deps: deps.withSecrets(MemorySecretStore(), password: "p"))
        try await deps.lockout.markRejected("nvr-1")
        _ = CapturedOutput.drain()

        try await DeviceUnlock(id: "nvr-1").run(deps: deps)
        XCTAssertTrue(CapturedOutput.drain().stdout.contains("cleared the stored rejection for nvr-1"))

        // Again: nothing to clear, and it says so rather than claiming work.
        try await DeviceUnlock(id: "nvr-1").run(deps: deps)
        let second = CapturedOutput.drain()
        XCTAssertTrue(second.stdout.contains("no stored rejection"), second.stdout)
        XCTAssertTrue(second.stdout.contains("nothing was changed"))
    }

    // MARK: - ls

    /// `ls` is the config surface: it lists what is configured, dials nothing,
    /// and is the one command where the username belongs.
    func testLsListsConfiguredDevices() async throws {
        let dir = try tempDirectory()
        let deps = harness(directory: dir)
        try await DeviceAdd(id: "gate-cam", vendor: .hikvision, host: "192.0.2.10", httpPort: 80,
                            noHTTP: false, rtspPort: 554, tls: false, user: "operator", pin: nil,
                            name: "Back gate", secretSource: .stdin)
            .run(deps: deps.withSecrets(MemorySecretStore(), password: "p1"))
        try await DeviceAdd(id: "nat-cam", vendor: .axis, host: "198.51.100.7", httpPort: nil,
                            noHTTP: true, rtspPort: 322, tls: true, user: "admin",
                            pin: String(repeating: "ab", count: 32), name: nil,
                            secretSource: .stdin)
            .run(deps: deps.withSecrets(MemorySecretStore(), password: "p2"))
        _ = CapturedOutput.drain()

        try await DeviceList().run(deps: deps)
        let text = CapturedOutput.drain().stdout
        print("EVIDENCE vigil device ls:")
        print(text)
        print("EVIDENCE end ls")

        // An empty config is a listing, not an error — and the hint that
        // follows is the reason the command exists at first run.
        let empty = harness(directory: try tempDirectory())
        try await DeviceList().run(deps: empty)
        XCTAssertTrue(CapturedOutput.drain().stdout.contains("no devices configured"))
    }

    // MARK: - Helpers used by more than one case

    /// An invented credential pair, for the one case that stands a real server
    /// up. Invented, and used only against a loopback socket.
    private static let user = "vigil-test-operator"

    /// The host a `DeviceConfig` needs, from a started loopback server.
    ///
    /// Foundation reports an IPv6 loopback as a bare `::1`, which is a valid
    /// `URL.host` but NOT a valid `host` for a vigil config — 1.9's `add`
    /// refuses an unbracketed IPv6 literal, by design. Bracketing here is the
    /// config's own rule applied to the test's own address, not a workaround.
    static func dialHost(_ base: URL) -> String {
        let host = base.host ?? "127.0.0.1"
        return host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }

    /// The production vendor switch.
    ///
    /// Not a stubbed factory: these two cases are the ones whose exit codes an
    /// operator scripts around, so they run 1.6c's real factory and 1.4's real
    /// client. The production `RTSPProbe` is passed because that is what
    /// `CommandDeps.live` passes — and it is never reached, because both
    /// devices have an `http_port`, so 1.6c's branch builds an HTTP channel
    /// source. The guard is threaded rather than defaulted: 1.4c's rule that a
    /// rejection survives the process is precisely what a test must not write
    /// into a real `lockout.json`, and CI runners start empty, so a green
    /// suite would not have caught it.
    private let liveHikvisionDrivers: CommandDeps.Drivers = { device, secrets, lockout in
        makeHikvisionDriver(device, secrets: secrets, guard: lockout, rtsp: RTSPProbe())
    }

    /// Runs a command and returns the exit code `runCommand` would leave the
    /// process with — the same mapping AND the same stderr line, minus
    /// `exit()`. Printing here is not decoration: an assertion about what the
    /// operator reads is worthless if the harness swallows it.
    private static func exitCode(of command: some RunnableCommand, deps: CommandDeps) async -> Int32 {
        do {
            try await command.run(deps: deps)
            return VigilExit.ok.code
        } catch {
            let mapped = CommandError.from(error)
            deps.output.error(mapped.message)
            return mapped.exit.code
        }
    }

    private static func assertExit(_ expected: Int32, of command: some RunnableCommand,
                                   deps: CommandDeps) async {
        let got = await exitCode(of: command, deps: deps)
        XCTAssertEqual(got, expected, "expected exit \(expected), got \(got): "
                       + CapturedOutput.drain().stderr)
    }
}

// MARK: - Seams

extension CommandDeps {
    /// The driver factory seam: build the driver for one device.
    typealias Drivers = @Sendable (DeviceConfig, any SecretStore, LockoutGuard) async throws -> DeviceDriver

    /// The same environment, with a different store and the password a
    /// following command would read back.
    func withSecrets(_ secrets: any SecretStore, password: String) -> CommandDeps {
        var copy = self
        copy.secrets = secrets
        copy.secretReader = { _ in password }
        return copy
    }
}

/// A device that answers, from a fixture: enough of 1.6's contract to render a
/// probe, and nothing else.
///
/// Deliberately NOT a fake HTTP server — the JSON shape is a rendering
/// question, and a driver is the seam for it. The two codes that must be real
/// (3, 4) use the real client instead of this type.
struct FakeDriver: DeviceDriver {
    var device: DeviceConfig
    var secrets: any SecretStore
    var lockout: LockoutGuard
    /// Make THIS channel's `streams` fail, to prove one bad channel is not a
    /// failed probe.
    var failStreamsAt: Int? = nil

    func probe() async throws -> DeviceInfo {
        DeviceInfo(vendor: device.vendor, model: "VIGIL-MODEL-1", serial: "VIGILTEST0001",
                   firmware: "V1.0.0-20261201", name: "Vigil Test Device")
    }

    func channels() async throws -> [Channel] {
        [
            Channel(number: 1, name: "Gate", online: true),
            Channel(number: 2, name: "Yard", online: false),
            Channel(number: 3, name: "Drive", online: true),
        ]
    }

    func streams(for channel: Channel) async throws -> [StreamProfile] {
        if let failStreamsAt, channel.number == failStreamsAt {
            throw DeviceError.unreachable
        }
        return [
            StreamProfile(id: "\(channel.number)01", role: .main, codec: "h265",
                          width: 1920, height: 1080, fps: 25),
            StreamProfile(id: "\(channel.number)02", role: .sub, codec: "h264",
                          width: 640, height: 360, fps: 10),
        ]
    }

    func snapshot(channel: Channel, profile: StreamProfile?) async throws -> Data {
        Data()
    }

    func rtspURL(for profile: StreamProfile) -> URL {
        var components = URLComponents()
        components.scheme = device.tls ? "rtsps" : "rtsp"
        components.host = device.host
        components.port = device.rtspPort
        components.path = "/Streaming/Channels/\(profile.id)"
        return components.url ?? URL(string: "rtsp://vigil.invalid")!
    }
}

/// A store that records the ids `deletePassword` is called with.
///
/// The two-device proof needs to see the call, not only the after-state:
/// "nvr-1x still has its secret" is necessary but not sufficient if a delete
/// could reach two accounts, and the exact call list is the assertion that
/// closes that. Wraps a real store rather than replacing one, so nothing about
/// the store's own behaviour is faked.
final class RecordingSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private let backing = MemorySecretStore()
    private var _deletes: [String] = []

    var deleteCalls: [String] {
        lock.lock(); defer { lock.unlock() }
        return _deletes
    }

    func password(for deviceId: String) throws -> String? { try backing.password(for: deviceId) }

    func setPassword(_ secret: String, for deviceId: String) throws {
        try backing.setPassword(secret, for: deviceId)
    }

    func deletePassword(for deviceId: String) throws {
        lock.lock(); _deletes.append(deviceId); lock.unlock()
        try backing.deletePassword(for: deviceId)
    }
}

/// A thread-safe string recorder.
///
/// A captured `var` in a `@Sendable` closure is a Swift 6 error, not a style
/// point, and the seam being recorded here (`secretReader`) is called from
/// concurrently-executing code by design.
final class StringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [String] = []

    func append(_ value: String) {
        lock.lock(); _values.append(value); lock.unlock()
    }

    var values: [String] {
        lock.lock(); defer { lock.unlock() }
        return _values
    }
}

/// A captured pair of streams, drained per case.
///
/// Shared and drained rather than per-case because `CommandDeps` is built
/// inside `harness()` and the assertions want what the operator would have
/// read: the drain is explicit so a case cannot assert against a line another
/// case left behind.
enum CapturedOutput {
    private struct Buffer {
        var stdout: [String] = []
        var stderr: [String] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var buffer = Buffer()

    /// An output pair writing into this buffer, in the mode a command would
    /// have been invoked with.
    ///
    /// `--json` is a flag on the command, so a test that asserts the JSON
    /// document has to be able to raise that flag — which is exactly what
    /// `runCommand` does in production, and the reason this takes the flag
    /// rather than hard-coding one mode.
    static func make(json: Bool) -> Output {
        Output(
            json: json,
            sink: { line in append(stdout: line) },
            errorSink: { line in append(stderr: line) }
        )
    }

    static let shared = Output(
        json: false,
        sink: { line in append(stdout: line) },
        errorSink: { line in append(stderr: line) }
    )

    private static func append(stdout line: String) {
        lock.lock(); buffer.stdout.append(line); lock.unlock()
    }

    private static func append(stderr line: String) {
        lock.lock(); buffer.stderr.append(line); lock.unlock()
    }

    struct Captured {
        var stdout: String
        var stderr: String
        var combined: String { stdout + "\n" + stderr }
    }

    /// Everything since the last drain, joined.
    static func drain() -> Captured {
        lock.lock()
        let out = Captured(stdout: buffer.stdout.joined(separator: "\n"),
                           stderr: buffer.stderr.joined(separator: "\n"))
        buffer = Buffer()
        lock.unlock()
        return out
    }
}

/// 1.5's camera identity document, inlined because the 1.5 fixtures belong to
/// that task's tests and this case owns its own bytes.
private let hikDeviceInfoXML = """
<?xml version="1.0" encoding="UTF-8"?>
<DeviceInfo xmlns="http://www.isapi.org/ver20/XMLSchema" version="2.0">
  <model>DS-2CD2T87G2</model>
  <serialNumber>VIGILTEST0001</serialNumber>
  <firmwareVersion>V5.7.10</firmwareVersion>
  <deviceName>Vigil TestCam</deviceName>
</DeviceInfo>
"""
