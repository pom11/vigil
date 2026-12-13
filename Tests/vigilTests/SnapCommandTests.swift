import ArgumentParser
import Foundation
import XCTest
@testable import vigil
import VigilCore
import VigilHikvision
import VigilStream
import VigilTestKit

// Task 1.10 — `vigil snap`.
//
// In-process, on 1.9's harness: a temp `VIGIL_CONFIG` in this file's own temp
// directory, a `MemorySecretStore`, a `LockoutGuard.scratch()`, and a driver
// factory. The plan's rule for this task — "the bytes come from a driver against
// FakeCam" — is honoured by the two cases that write a real file: they run
// 1.6c's real factory and 1.4's real HTTP client over a loopback Digest server.
// Everything else — which reference parses to what, which stream gets asked for,
// which exit code a malformed input lands on — is a rendering-and-routing
// question, and a stub driver is the honest seam for it: no route exists that a
// stub could pass while the real driver failed, because the stub is only ever
// asked to answer, never to decide.
//
// Two numbers this file keeps honest:
//   * `driverBuilds` — 0 for every rejected reference. A usage error must not
//     cost a device a connection, let alone a credential attempt (1.4c).
//   * `cam.failedAuthCount` — 0 on both FakeCam cases. The credential we send is
//     the one the fake was configured with, exactly once per challenge.
final class SnapCommandTests: XCTestCase {

    // Synthetic, invented for this file — like every host and name in it.
    private static let user = "synth-operator"
    private static let password = "synth-device-secret"

    // MARK: - Harness

    /// A command environment that writes nothing outside `directory` and opens
    /// no socket unless the case asks for one.
    private func deps(directory: URL,
                      secrets: any SecretStore = MemorySecretStore(),
                      json: Bool = false,
                      drivers: @escaping CommandDeps.Drivers) -> CommandDeps {
        CommandDeps(
            configURL: directory.appendingPathComponent("vigil.toml"),
            secrets: secrets,
            lockout: LockoutGuard.scratch(),   // never process-wide, never the real state file
            output: CapturedOutput.make(json: json),
            drivers: drivers,
            secretReader: { _ in Self.password },
            pinLearner: { _ in "" },
            confirmer: { _ in true }
        )
    }

    private func tempDirectory(tag: String) throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("vigil-1.10-\(tag)-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? fm.removeItem(at: dir) }
        return dir
    }

    /// The device list, written the way the command reads it — through
    /// `ConfigStore`, so a config this file writes is a config 1.1's coder
    /// accepted.
    private func configure(_ deps: CommandDeps, _ devices: [DeviceConfig]) throws {
        try ConfigStore(url: deps.configURL).save(devices)
    }

    private func device(_ id: String, maxChannels: Int = 128) -> DeviceConfig {
        DeviceConfig(id: id, vendor: .hikvision, host: "192.0.2.10", httpPort: 80,
                     rtspPort: 554, tls: false, username: Self.user, maxChannels: maxChannels)
    }

    /// Runs a command and returns the exit code the CLI would leave the process
    /// with — the same `CommandError.from` mapping 1.9's runner uses, minus
    /// `exit()`, and it still writes the operator's line to the captured stderr.
    private func exitCode(of command: some RunnableCommand, deps: CommandDeps) async -> Int32 {
        do {
            try await command.run(deps: deps)
            return VigilExit.ok.code
        } catch {
            let mapped = CommandError.from(error)
            deps.output.error(mapped.message)
            return mapped.exit.code
        }
    }

    /// Asserts the exit code and hands back what the operator saw.
    ///
    /// Returns rather than being followed by a second drain because the drain is
    /// destructive: a second call sees nothing, and a case that asserted on the
    /// result of that second call passed on an empty string.
    @discardableResult
    private func captured(_ expectedExit: Int32, _ code: Int32, _ context: String) -> CapturedOutput.Captured {
        let got = CapturedOutput.drain()
        XCTAssertEqual(code, expectedExit, "exit \(expectedExit) expected, got \(code). \(context)\n"
                       + "stderr: \(got.stderr)")
        return got
    }

    // MARK: - The reference table

    /// The plan names three: `nvr-1/3`, a bare `cam`, and `a/0`. Everything here
    /// follows from those three shapes, and every row runs the WHOLE command —
    /// parse, config lookup, driver, write — so the exit code is the one an
    /// operator would get, not the one a unit of parsing reports.
    ///
    /// Two invariants hold across all of them:
    ///   * a rejected reference leaves `driverBuilds` at 0: no socket, no
    ///     credential attempt, for an input vigil cannot read;
    ///   * an accepted reference asks the driver for exactly the channel and the
    ///     profile shown, and writes exactly one file.
    func testCameraRefParsing() async throws {
        let dir = try tempDirectory(tag: "refs")

        // Accepted: reference → (device id, channel).
        let accepted: [(ref: String, deviceId: String, channel: Int)] = [
            ("nvr-1/3", "nvr-1", 3),          // the plan's first case
            ("cam", "cam", 1),                // the plan's second: a bare name is channel 1
            ("nvr-1/1", "nvr-1", 1),          // explicit, and the same answer
            ("nvr-1/2", "nvr-1", 2),
            ("cam-2/12", "cam-2", 12),        // '-' in the id, two digits in the channel
            ("gate01/100", "gate01", 100),    // large but a number: the per-device ceiling is a separate check
        ]

        // Rejected: each is a shape, and the comment is the shape's name.
        let rejected: [(ref: String, why: String)] = [
            ("a/0", "the plan's third case — channel 0 does not exist"),
            ("nvr-1/", "a trailing separator with nothing after it"),
            ("nvr-1/x", "a channel that is not a number"),
            ("nvr-1/-2", "a negative channel"),
            ("nvr-1/1.5", "a fractional channel"),
            ("a/b/c", "two separators — a device id can never contain one"),
            ("nvr-1/3/", "a trailing separator after a valid channel"),
            ("/3", "no device before the separator"),
            ("", "nothing at all"),
            ("Front/2", "an uppercase device id"),
            ("front cam/2", "a space inside the device id"),
            ("_cam/2", "a device id starting with '_'"),
            ("cam/٣", "a non-ASCII digit — a device could never have answered for it"),
            ("nosuch/2", "a well-formed reference to a device that is not configured"),
            ("nosuch", "a bare name that is not configured"),
        ]

        let ids = Set(accepted.map(\.deviceId) + ["a"] + rejected.compactMap {
            $0.ref.hasPrefix("a/0") ? "a" : nil
        })
        let config = deps(directory: dir, drivers: { _, _, _ in StubDriver.empty })
        try configure(config, ids.sorted().map { device($0) })
        _ = CapturedOutput.drain()

        for row in accepted {
            let log = DriverLog()
            let caseDeps = deps(directory: dir, json: false) { _, _, _ in
                log.driverBuilt()
                return StubDriver(channels: (1...200).map { Channel(number: $0, name: "ch\($0)", online: true) },
                                  streams: [StubDriver.main, StubDriver.sub],
                                  bytes: StubDriver.jpeg, log: log)
            }
            let target = dir.appendingPathComponent("refs-\(row.deviceId)-\(row.channel).jpg").path
            let code = await exitCode(of: SnapshotCommand(camera: row.ref, output: target), deps: caseDeps)
            let out = captured(VigilExit.ok.code, code, "for accepted reference '\(row.ref)'")
            XCTAssertEqual(log.snapshotCalls, [SnapCall(channel: row.channel, profile: "main")],
                           "reference '\(row.ref)' asked for the wrong channel or stream")
            XCTAssertEqual(log.driverBuilds, 1)
            XCTAssertEqual(out.stdout, target, "stdout must be the path written, and nothing else")
            XCTAssertEqual(out.stderr, "", "a successful snap wrote to stderr: \(out.stderr)")
            let asked = log.snapshotCalls.first
            print("EVIDENCE accepted '\(row.ref)' → device '\(row.deviceId)', channel \(row.channel); "
                  + "driver asked for \(asked.map { "channel \($0.channel), \($0.profile) stream" } ?? "nothing"); "
                  + "exit \(code); stdout was the path alone")
        }

        for row in rejected {
            let log = DriverLog()
            let caseDeps = deps(directory: dir, json: false) { _, _, _ in
                log.driverBuilt()
                return StubDriver(channels: (1...200).map { Channel(number: $0, name: "ch\($0)", online: true) },
                                  streams: [StubDriver.main, StubDriver.sub],
                                  bytes: StubDriver.jpeg, log: log)
            }
            let code = await exitCode(of: SnapshotCommand(camera: row.ref,
                                                          output: dir.appendingPathComponent("should-not-exist.jpg").path),
                                      deps: caseDeps)
            XCTAssertEqual(code, VigilExit.usage.code, "'\(row.ref)' — \(row.why)")
            let out = CapturedOutput.drain()
            XCTAssertFalse(out.stderr.isEmpty, "'\(row.ref)' was rejected without saying why")
            XCTAssertFalse(out.stdout.contains("should-not-exist"),
                           "'\(row.ref)' printed a path on stdout while exiting \(code)")
            XCTAssertEqual(log.driverBuilds, 0,
                           "'\(row.ref)' \(row.why), and yet a driver was built — a socket was opened for an unreadable reference")
            print("EVIDENCE rejected '\(row.ref)' — \(row.why); exit \(code), no driver built, "
                  + "first stderr line: \(out.stderr.split(separator: "\n").first ?? "")")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("should-not-exist.jpg").path),
                       "a rejected reference wrote a file")
    }

    // MARK: - The JPEG, on disk, from a real driver

    /// The plan's case: the file as written starts with `FF D8`.
    ///
    /// Nothing about this is stubbed on the byte path: the bytes come from a
    /// `FakeCam` route over loopback, through 1.4's real `DeviceHTTPClient` and
    /// 1.6's real ISAPI driver, and the assertion reads the file back off disk.
    /// A buffer assertion would pass with a writer that never flushed.
    func testWritesJPEGMagic() async throws {
        let dir = try tempDirectory(tag: "magic")
        let jpeg = SnapFixtures.jpeg
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/System/deviceInfo", contentType: "application/xml",
                      body: try SnapFixtures.hikCameraDeviceInfo())
        _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannels", status: 404,
                      contentType: "application/xml", body: Data("<ResponseStatus/>".utf8))
        _ = cam.route("GET", "/ISAPI/Streaming/channels", contentType: "application/xml",
                      body: try SnapFixtures.hikStreamingChannelsCamera())
        _ = cam.route("GET", "/ISAPI/Streaming/channels/101/picture",
                      contentType: "image/jpeg", body: jpeg)
        let base = try await cam.start()
        defer { cam.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword(Self.password, for: "synth-cam")
        let deps = deps(directory: dir, secrets: secrets) { device, secrets, lockout in
            makeHikvisionDriver(device, secrets: secrets, guard: lockout, rtsp: RTSPProbe())
        }
        try configure(deps, [DeviceConfig(id: "synth-cam", vendor: .hikvision,
                                          host: base.host ?? "127.0.0.1", httpPort: base.port ?? 80,
                                          rtspPort: 554, tls: false, username: Self.user)])
        _ = CapturedOutput.drain()

        let target = dir.appendingPathComponent("snap.jpg")
        let code = await exitCode(of: SnapshotCommand(camera: "synth-cam",
                                                      output: target.path,
                                                      now: { SnapFixtures.fixedDate }), deps: deps)
        let out = CapturedOutput.drain()
        XCTAssertEqual(code, VigilExit.ok.code, "a real-driver snap failed. stderr: \(out.stderr)")

        let onDisk = try XCTUnwrap(FileManager.default.contents(atPath: target.path),
                                   "nothing was written to \(target.path)")
        let head = Array(onDisk.prefix(2))
        print("EVIDENCE testWritesJPEGMagic — first two bytes as written to disk: "
              + head.map { String(format: "%02X", $0) }.joined(separator: " ")
              + " (of \(onDisk.count) bytes; \(jpeg.count) served by FakeCam)")
        print("EVIDENCE file as written: \(target.lastPathComponent) (\(onDisk.count) bytes), stdout printed: \(out.stdout)")
        XCTAssertEqual(head, [0xFF, 0xD8], "the file on disk does not start with the JPEG magic")
        XCTAssertEqual(onDisk, jpeg, "the bytes on disk are not the bytes the device served")

        XCTAssertEqual(out.stdout, target.path, "stdout is not the path written")
        XCTAssertEqual(out.stderr, "", "a successful snap wrote to stderr")
        XCTAssertEqual(cam.requests.map(\.path), [
            "/ISAPI/System/deviceInfo",              // channels: camera or NVR?
            "/ISAPI/ContentInput/inputProxyChannels", // ...answered 404, so: a camera
            "/ISAPI/Streaming/channels",              // the device's own stream ids
            "/ISAPI/Streaming/channels/101/picture",  // the main one, asked once
        ], "the command asked the device for more than it was told to")
        XCTAssertEqual(cam.failedAuthCount, 0, "the credential offered was refused at least once")
    }

    // MARK: - The default name

    /// No `-o` means the plan's `./<device>-<channel>-<yyyyMMdd-HHmmss>.jpg`, in
    /// the working directory, printed with the `./` that names it.
    ///
    /// `workingDirectory` is a seam, and the seam is the point: a test that let
    /// this resolve through `FileManager` would drop a JPEG into the package tree
    /// it is testing. The last assertion here checks exactly that — that this
    /// run left no such file behind in the repo.
    func testDefaultNameIsDeviceChannelTimestamp() async throws {
        let dir = try tempDirectory(tag: "default-name")
        let log = DriverLog()
        let deps = deps(directory: dir, drivers: { _, _, _ in
            log.driverBuilt()
            return StubDriver(channels: [Channel(number: 1, name: "Gate", online: true)],
                              streams: [StubDriver.main, StubDriver.sub],
                              bytes: StubDriver.jpeg, log: log)
        })
        try configure(deps, [device("gate-cam")])
        _ = CapturedOutput.drain()

        let command = SnapshotCommand(camera: "gate-cam",
                                      now: { SnapFixtures.fixedDate },
                                      workingDirectory: { dir })
        let code = await exitCode(of: command, deps: deps)
        let out = captured(VigilExit.ok.code, code, "for a default-named snap")
        let lines = out.stdout.split(separator: "\n")
        XCTAssertEqual(lines.count, 1, "stdout carried more than the path: \(out.stdout)")
        let printed = String(lines.first ?? "")
        print("EVIDENCE testDefaultName — filename as produced: \(printed)")
        XCTAssertTrue(printed.hasPrefix("./gate-cam-1-"), "not the plan's shape: \(printed)")
        XCTAssertTrue(printed.hasSuffix(".jpg"), "not a .jpg: \(printed)")

        // The timestamp, verified by round-tripping it rather than by trusting
        // the same formatter twice: an 8-digit run of anything would otherwise
        // pass, including a `HHmmss-yyyyMMdd` transposition.
        let stamp = printed.dropFirst("./gate-cam-1-".count).dropLast(".jpg".count)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let roundTripped = try XCTUnwrap(formatter.date(from: String(stamp)),
                                         "'\(stamp)' is not yyyyMMdd-HHmmss in the operator's clock")
        XCTAssertEqual(roundTripped.timeIntervalSince1970,
                       SnapFixtures.fixedDate.timeIntervalSince1970, accuracy: 1,
                       "the name does not carry the clock it was given")

        let written = dir.appendingPathComponent(String(printed.dropFirst(2)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: written.path),
                      "the printed path is not where the bytes went")

        // ...and the tree this test suite is running in is still clean.
        let repo = SnapFixtures.packageRoot()
        let strays = try FileManager.default.contentsOfDirectory(atPath: repo.path)
            .filter { $0.hasSuffix(".jpg") || $0.hasPrefix("gate-cam-1-") }
        XCTAssertEqual(strays, [], "a snapshot landed in the package root: \(strays)")
    }

    /// `-o` is printed verbatim, not made absolute: the plan says "prints the
    /// path", and the path the operator typed is the path they can use from
    /// where they typed it.
    func testRelativeDashOIsPrintedAsTyped() async throws {
        let dir = try tempDirectory(tag: "relative-o")
        let deps = deps(directory: dir, drivers: { _, _, _ in
            StubDriver(channels: [Channel(number: 1, name: "Gate", online: true)],
                       streams: [StubDriver.main], bytes: StubDriver.jpeg, log: DriverLog())
        })
        try configure(deps, [device("cam")])
        _ = CapturedOutput.drain()

        let code = await exitCode(of: SnapshotCommand(camera: "cam", output: "shot.jpg",
                                                      workingDirectory: { dir }), deps: deps)
        let out = captured(VigilExit.ok.code, code, "for a relative -o")
        XCTAssertEqual(out.stdout, "shot.jpg", "a relative -o was rewritten on its way to stdout")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("shot.jpg").path),
                      "the relative path was not resolved against the working directory")
    }

    // MARK: - --json

    /// The plan's `{path, bytes}` — two keys, no more, and byte-identical to
    /// what 1.9's single encoder produces for that payload.
    func testJSONIsPathAndBytes() async throws {
        let dir = try tempDirectory(tag: "json")
        let deps = deps(directory: dir, json: true, drivers: { _, _, _ in
            StubDriver(channels: [Channel(number: 1, name: "Gate", online: true)],
                       streams: [StubDriver.main], bytes: StubDriver.jpeg, log: DriverLog())
        })
        try configure(deps, [device("cam")])
        _ = CapturedOutput.drain()

        let target = "shot.jpg"
        let code = await exitCode(of: SnapshotCommand(camera: "cam", output: target,
                                                      workingDirectory: { dir }), deps: deps)
        let out = captured(VigilExit.ok.code, code, "for snap --json")

        let document = out.stdout
        print("EVIDENCE the --json output exactly as printed:")
        print(document)
        XCTAssertEqual(document,
                       Output.encodeJSON(SnapPayload(path: target, bytes: StubDriver.jpeg.count)),
                       "the document is not what the one encoder produces")

        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(document.utf8)) as? [String: Any])
        XCTAssertEqual(Set(parsed.keys), ["path", "bytes"], "the plan fixed two keys and got: \(parsed.keys)")
        XCTAssertEqual(parsed["path"] as? String, target)
        XCTAssertEqual(parsed["bytes"] as? Int, StubDriver.jpeg.count)
        XCTAssertEqual(out.stderr, "")

        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(target).path)[.size] as? Int)
        XCTAssertEqual(size, StubDriver.jpeg.count, "`bytes` is not the size of the file written")
    }

    // MARK: - Overwriting

    /// The card's rule: `-o` overwrites. The old bytes are gone, not appended to,
    /// and the new file is the device's answer.
    func testDashOOverwrites() async throws {
        let dir = try tempDirectory(tag: "overwrite")
        let target = dir.appendingPathComponent("shot.jpg")
        try Data("stale-bytes-from-a-previous-run".utf8).write(to: target)

        let deps = deps(directory: dir, drivers: { _, _, _ in
            StubDriver(channels: [Channel(number: 1, name: "Gate", online: true)],
                       streams: [StubDriver.main], bytes: StubDriver.jpeg, log: DriverLog())
        })
        try configure(deps, [device("cam")])
        _ = CapturedOutput.drain()

        let code = await exitCode(of: SnapshotCommand(camera: "cam", output: target.path,
                                                      workingDirectory: { dir }), deps: deps)
        captured(VigilExit.ok.code, code, "for -o over an existing file")
        _ = CapturedOutput.drain()
        let written = try Data(contentsOf: target)
        XCTAssertEqual(written, StubDriver.jpeg, "the old file survived the new snapshot")
    }

    // MARK: - Which stream gets asked for

    /// `--profile sub` selects sub, and nothing else. When a channel has no sub
    /// stream the command exits 2 naming what IS there — it does not ask the
    /// device for the main one, which is the fallback this card forbids.
    func testProfileSelectsAndNeverFallsBack() async throws {
        let dir = try tempDirectory(tag: "profile")
        let log = DriverLog()
        let deps = deps(directory: dir, drivers: { _, _, _ in
            log.driverBuilt()
            return StubDriver(channels: [Channel(number: 2, name: "Yard", online: true)],
                              streams: [StubDriver.main],   // no sub on this channel, at all
                              bytes: StubDriver.jpeg, log: log)
        })
        try configure(deps, [device("cam")])
        _ = CapturedOutput.drain()

        let asked = SnapshotCommand(camera: "cam/2",
                                    output: dir.appendingPathComponent("sub.jpg").path,
                                    profile: .sub)
        let code = await exitCode(of: asked, deps: deps)
        XCTAssertEqual(code, VigilExit.usage.code)
        let out = CapturedOutput.drain()
        print("EVIDENCE no-sub-stream stderr: \(out.stderr)")
        XCTAssertTrue(out.stderr.contains("no sub stream"), "the message does not name the missing role: \(out.stderr)")
        XCTAssertTrue(out.stderr.contains("main"), "the message does not say what the channel does offer: \(out.stderr)")
        XCTAssertFalse(out.stderr.contains("sub stream is answered"), "the message reads as an apology, not a fix")
        XCTAssertEqual(log.snapshotCalls, [], "a stream the device does not have was still asked for")

        // The same command, with the stream that IS there, works — so the case
        // above is a routing decision, not a broken harness.
        let ok = SnapshotCommand(camera: "cam/2",
                                 output: dir.appendingPathComponent("main.jpg").path,
                                 profile: .main)
        let okCode = await exitCode(of: ok, deps: deps)
        captured(VigilExit.ok.code, okCode, "for --profile main on a channel that has one")
        _ = CapturedOutput.drain()
        XCTAssertEqual(log.snapshotCalls, [SnapCall(channel: 2, profile: "main")])
    }

    /// The same rule at the wire level, where it costs something: a device whose
    /// main picture 404s is answered with exit 3 and a real diagnosis, never
    /// with the sub picture nobody asked for.
    func testNoSilentFallbackToTheOtherProfile() async throws {
        let dir = try tempDirectory(tag: "fallback")
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/System/deviceInfo", contentType: "application/xml",
                      body: try SnapFixtures.hikCameraDeviceInfo())
        _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannels", status: 404,
                      contentType: "application/xml", body: Data("<ResponseStatus/>".utf8))
        _ = cam.route("GET", "/ISAPI/Streaming/channels", contentType: "application/xml",
                      body: try SnapFixtures.hikStreamingChannelsCamera())
        _ = cam.route("GET", "/ISAPI/Streaming/channels/101/picture", status: 404,
                      contentType: "application/xml", body: Data("<ResponseStatus/>".utf8))
        _ = cam.route("GET", "/ISAPI/Streaming/channels/102/picture", contentType: "image/jpeg",
                      body: SnapFixtures.jpeg)
        let base = try await cam.start()
        defer { cam.stop() }

        let secrets = MemorySecretStore()
        try secrets.setPassword(Self.password, for: "synth-cam")
        let deps = deps(directory: dir, secrets: secrets) { device, secrets, lockout in
            makeHikvisionDriver(device, secrets: secrets, guard: lockout, rtsp: RTSPProbe())
        }
        try configure(deps, [DeviceConfig(id: "synth-cam", vendor: .hikvision,
                                          host: base.host ?? "127.0.0.1", httpPort: base.port ?? 80,
                                          rtspPort: 554, tls: false, username: Self.user)])
        _ = CapturedOutput.drain()

        // Asked for main, the device says 404: exit 3, and the sub picture is
        // never requested.
        let mainPath = dir.appendingPathComponent("main.jpg")
        let code = await exitCode(of: SnapshotCommand(camera: "synth-cam", output: mainPath.path), deps: deps)
        XCTAssertEqual(code, VigilExit.network.code)
        let out = CapturedOutput.drain()
        print("EVIDENCE main-picture-404 stderr: \(out.stderr)")
        XCTAssertTrue(out.stderr.contains("404"), "the exit 3 does not name the status: \(out.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: mainPath.path), "a file was written for a 404")
        XCTAssertFalse(cam.requests.map(\.path).contains("/ISAPI/Streaming/channels/102/picture"),
                       "the sub picture was fetched after the main one failed — a silent fallback")

        // Asked for sub, it works, and the main picture is not re-asked.
        let before = cam.requests.count
        let subPath = dir.appendingPathComponent("sub.jpg")
        let subCode = await exitCode(of: SnapshotCommand(camera: "synth-cam", output: subPath.path,
                                                         profile: .sub), deps: deps)
        captured(VigilExit.ok.code, subCode, "for --profile sub against a device that has one")
        _ = CapturedOutput.drain()
        let asked = cam.requests.dropFirst(before).map(\.path)
        XCTAssertEqual(asked, [
            "/ISAPI/System/deviceInfo",               // which kind of device is this?
            "/ISAPI/ContentInput/inputProxyChannels", // ...a camera: it 404s the NVR list
            "/ISAPI/Streaming/channels",              // the channel's own stream ids
            "/ISAPI/Streaming/channels/102/picture",  // the sub one — the only picture asked for
        ], "a --profile sub run asked for more than it was told to")
        XCTAssertFalse(asked.contains("/ISAPI/Streaming/channels/101/picture"),
                       "the main picture was fetched on a --profile sub run")
    }

    // MARK: - Where it refuses to write

    /// `-o` naming a directory that does not exist is an operator fix (2), not a
    /// dead device (3), and it is said before the socket opens.
    func testDashOIntoAMissingDirectoryIsUsage() async throws {
        let dir = try tempDirectory(tag: "missing-dir")
        let log = DriverLog()
        let deps = deps(directory: dir, drivers: { _, _, _ in
            log.driverBuilt()
            return StubDriver(channels: [Channel(number: 1, name: "Gate", online: true)],
                              streams: [StubDriver.main], bytes: StubDriver.jpeg, log: log)
        })
        try configure(deps, [device("cam")])
        _ = CapturedOutput.drain()

        let code = await exitCode(of: SnapshotCommand(camera: "cam",
                                                      output: dir.appendingPathComponent("nope/shot.jpg").path),
                                  deps: deps)
        XCTAssertEqual(code, VigilExit.usage.code)
        let out = CapturedOutput.drain()
        print("EVIDENCE missing-directory stderr: \(out.stderr)")
        XCTAssertTrue(out.stderr.contains("nope/shot.jpg"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("nope").path))
    }

    /// A trailing separator in `-o` is the same class of typo as the reference
    /// one, and gets the same answer: name a file.
    func testDashOEndingInASeparatorIsUsage() async throws {
        let dir = try tempDirectory(tag: "o-separator")
        let deps = deps(directory: dir, drivers: { _, _, _ in StubDriver.empty })
        try configure(deps, [device("cam")])
        _ = CapturedOutput.drain()
        let code = await exitCode(of: SnapshotCommand(camera: "cam", output: "out/"), deps: deps)
        XCTAssertEqual(code, VigilExit.usage.code)
        let out = CapturedOutput.drain()
        XCTAssertTrue(out.stderr.contains("directory"), "the message does not say what a directory is: \(out.stderr)")
    }

    // MARK: - Exit codes from the device's answers

    /// An empty answer is not a small snapshot: exit 3, and no file.
    func testEmptyAnswerWritesNoFile() async throws {
        let dir = try tempDirectory(tag: "empty")
        let target = dir.appendingPathComponent("shot.jpg")
        let log = DriverLog()
        let deps = deps(directory: dir, drivers: { _, _, _ in
            StubDriver(channels: [Channel(number: 1, name: "Gate", online: true)],
                       streams: [StubDriver.main], bytes: Data(), log: log)
        })
        try configure(deps, [device("cam")])
        _ = CapturedOutput.drain()

        let code = await exitCode(of: SnapshotCommand(camera: "cam", output: target.path), deps: deps)
        XCTAssertEqual(code, VigilExit.network.code)
        let out = CapturedOutput.drain()
        print("EVIDENCE empty-answer stderr: \(out.stderr)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path),
                       "a 0-byte .jpg was written next to a printed path")
    }

    /// 1.9's codes, at the moment a snapshot fails, unchanged by this command:
    /// a refused credential is 4, a timeout is 3, a TLS pin is 5. No code is
    /// invented here, and no error is retried into a second request.
    func testSnapshotErrorsKeepThePlannedCodes() async throws {
        let cases: [(Error, VigilExit, String)] = [
            (DeviceError.credentialRejected(deviceId: "cam"), .authRejected, "rejected credential"),
            (DeviceError.timeout, .network, "timeout"),
            (DeviceError.unreachable, .network, "no connection"),
            (DeviceError.http(403), .network, "HTTP 403"),
            (DeviceError.tlsUnpinned(fingerprint: String(repeating: "ab", count: 32)), .tlsPin, "unpinned TLS"),
        ]
        for item in cases {
            let dir = try tempDirectory(tag: "codes")
            let log = DriverLog()
            let deps = deps(directory: dir, drivers: { _, _, _ in
                StubDriver(channels: [Channel(number: 1, name: "Gate", online: true)],
                           streams: [StubDriver.main], bytes: StubDriver.jpeg,
                           snapshotError: item.0, log: log)
            })
            try configure(deps, [device("cam")])
            _ = CapturedOutput.drain()

            let code = await exitCode(of: SnapshotCommand(camera: "cam",
                                                          output: dir.appendingPathComponent("s.jpg").path),
                                      deps: deps)
            XCTAssertEqual(code, item.1.code, "for \(item.2)")
            let out = CapturedOutput.drain()
            XCTAssertFalse(out.stderr.isEmpty, "\(item.2) exited \(code) with nothing to say")
            XCTAssertFalse(out.stdout.contains("s.jpg"), "\(item.2) printed a path on stdout")
            XCTAssertEqual(log.snapshotCalls.count, 1, "\(item.2) was retried")
        }
    }

    /// A channel beyond the device's own `max_channels` is refused from the
    /// config alone. This is the one case whose whole point is the request that
    /// never happens.
    func testChannelAboveMaxChannelsOpensNoSocket() async throws {
        let dir = try tempDirectory(tag: "max-channels")
        let log = DriverLog()
        let deps = deps(directory: dir, drivers: { _, _, _ in
            log.driverBuilt()
            return StubDriver(channels: [Channel(number: 1, name: "Gate", online: true)],
                              streams: [StubDriver.main], bytes: StubDriver.jpeg, log: log)
        })
        try configure(deps, [device("nvr-1", maxChannels: 4)])
        _ = CapturedOutput.drain()

        let code = await exitCode(of: SnapshotCommand(camera: "nvr-1/5",
                                                      output: dir.appendingPathComponent("s.jpg").path),
                                  deps: deps)
        XCTAssertEqual(code, VigilExit.usage.code)
        let out = CapturedOutput.drain()
        print("EVIDENCE max_channels stderr: \(out.stderr)")
        XCTAssertTrue(out.stderr.contains("4"), "the message does not name the configured ceiling: \(out.stderr)")
        XCTAssertEqual(log.driverBuilds, 0, "a channel the config already rules out still built a driver")
    }

    /// A channel inside the ceiling but not on the device is answered by the
    /// device itself — the one case here that dials before it says no, because
    /// only the device knows which inputs it has.
    func testChannelTheDeviceDoesNotListIsUsage() async throws {
        let dir = try tempDirectory(tag: "not-listed")
        let log = DriverLog()
        let deps = deps(directory: dir, drivers: { _, _, _ in
            StubDriver(channels: [Channel(number: 1, name: "Gate", online: true),
                                  Channel(number: 2, name: "Yard", online: false)],
                       streams: [StubDriver.main], bytes: StubDriver.jpeg, log: log)
        })
        try configure(deps, [device("nvr-1", maxChannels: 16)])
        _ = CapturedOutput.drain()

        let code = await exitCode(of: SnapshotCommand(camera: "nvr-1/7",
                                                      output: dir.appendingPathComponent("s.jpg").path),
                                  deps: deps)
        XCTAssertEqual(code, VigilExit.usage.code)
        let out = CapturedOutput.drain()
        print("EVIDENCE channel-not-listed stderr: \(out.stderr)")
        XCTAssertTrue(out.stderr.contains("1, 2"), "the message does not list what the device has: \(out.stderr)")
        XCTAssertEqual(log.snapshotCalls, [], "a picture was fetched for a channel the device does not have")
    }

    /// A down channel is still a channel: it is asked, and what comes back is
    /// the device's answer. Refusing it here would be this CLI deciding that a
    /// retry is pointless.
    func testDownChannelIsStillAsked() async throws {
        let dir = try tempDirectory(tag: "down")
        let log = DriverLog()
        let deps = deps(directory: dir, drivers: { _, _, _ in
            StubDriver(channels: [Channel(number: 1, name: "Gate", online: false)],
                       streams: [StubDriver.main], bytes: StubDriver.jpeg, log: log)
        })
        try configure(deps, [device("cam")])
        _ = CapturedOutput.drain()

        let code = await exitCode(of: SnapshotCommand(camera: "cam",
                                                      output: dir.appendingPathComponent("s.jpg").path),
                                  deps: deps)
        captured(VigilExit.ok.code, code, "for a channel the device reports down")
        _ = CapturedOutput.drain()
        XCTAssertEqual(log.snapshotCalls, [SnapCall(channel: 1, profile: "main")])
    }

    // MARK: - The argv edge (parse only)

    /// The flags, as argv shapes them. Nothing here calls `run()` — 1.9's
    /// `CommandDeps.live` reads the operator's real `vigil.toml` and writes to
    /// the real working directory, and a usage case that reached it would have
    /// been a leak, not a test.
    func testFlagParsing() throws {
        let parsed = try XCTUnwrap(try? VigilCommand.Snap.parse(["nvr-1/3", "-o", "x.jpg", "--profile", "sub"]))
        XCTAssertEqual(parsed.camera, "nvr-1/3")
        XCTAssertEqual(parsed.output, "x.jpg")
        XCTAssertEqual(parsed.profile, .sub)
        XCTAssertFalse(parsed.json)

        let withJSON = try XCTUnwrap(try? VigilCommand.Snap.parse(["cam", "--json"]))
        XCTAssertTrue(withJSON.json)
        XCTAssertNil(withJSON.output)
        XCTAssertNil(withJSON.profile, "an absent --profile must stay absent — `main` is the command's default, not a flag default")

        // Measured, not assumed: swift-argument-parser refuses a bad value with
        // its own code, which is 64 (EX_USAGE), not the plan's 2. Recorded in
        // the PR body as a fact about 1.9's surface — remapping it is a
        // root-command decision, and the root is not this card's file.
        var thrown: Error?
        XCTAssertThrowsError(try VigilCommand.Snap.parse(["cam", "--profile", "third"])) { error in
            thrown = error
        }
        print("EVIDENCE an invalid --profile value is a parse error of type \(type(of: thrown as Any)) — "
              + "it never reaches SnapshotCommand. The same class of argv mistake, measured on the built "
              + "binary (`device add` with a missing required option, a bad --vendor value), leaves the "
              + "process with exit 64 — swift-argument-parser's own usage code, not the plan's 2.")
    }
}

// MARK: - Stubs and fixtures

struct SnapCall: Equatable, Sendable {
    var channel: Int
    var profile: String
}

/// What one stub driver did, in order.
///
/// A class, not a `var`: a `@Sendable` factory closure cannot capture mutable
/// value state in Swift 6, and the assertion this serves — "nothing was asked" —
/// has to be readable from outside the closure.
private final class DriverLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _driverBuilds = 0
    private var _snapshotCalls: [SnapCall] = []

    func driverBuilt() {
        lock.lock(); _driverBuilds += 1; lock.unlock()
    }

    var driverBuilds: Int {
        lock.lock(); defer { lock.unlock() }
        return _driverBuilds
    }

    func snapshot(channel: Int, profile: String) {
        lock.lock(); _snapshotCalls.append(SnapCall(channel: channel, profile: profile)); lock.unlock()
    }

    var snapshotCalls: [SnapCall] {
        lock.lock(); defer { lock.unlock() }
        return _snapshotCalls
    }
}

/// A device that answers, from a fixture.
///
/// Not a fake HTTP server: which channel and which stream this command asks for
/// is a routing question, and the assertion is about the call the driver
/// received. Where a real wire matters — the JPEG's bytes, the 404 that must not
/// be answered with a different picture — the case uses `FakeCam` instead.
private struct StubDriver: DeviceDriver {
    var channelsList: [Channel]
    var streamsList: [StreamProfile]
    var bytes: Data
    var snapshotError: Error?
    var log: DriverLog

    static let main = StreamProfile(id: "101", role: .main, codec: "h265",
                                    width: 1920, height: 1080, fps: 25)
    static let sub = StreamProfile(id: "102", role: .sub, codec: "h264",
                                   width: 640, height: 360, fps: 10)
    static let jpeg = SnapFixtures.jpeg

    init(channels: [Channel], streams: [StreamProfile], bytes: Data,
         snapshotError: Error? = nil, log: DriverLog) {
        channelsList = channels
        streamsList = streams
        self.bytes = bytes
        self.snapshotError = snapshotError
        self.log = log
    }

    /// For the cases that assert nothing is asked: any call is already a
    /// failure, so every answer is empty.
    static var empty: StubDriver {
        StubDriver(channels: [], streams: [], bytes: Data(), log: DriverLog())
    }

    func probe() async throws -> DeviceInfo {
        DeviceInfo(vendor: .hikvision, model: "VIGIL-MODEL-1", serial: "VIGILTEST0001",
                   firmware: "V1.0.0-20261201", name: "Vigil Test Device")
    }

    func channels() async throws -> [Channel] { channelsList }

    func streams(for channel: Channel) async throws -> [StreamProfile] { streamsList }

    func snapshot(channel: Channel, profile: StreamProfile?) async throws -> Data {
        log.snapshot(channel: channel.number, profile: profile.map { $0.role.rawValue } ?? "nil")
        if let snapshotError { throw snapshotError }
        return bytes
    }

    func rtspURL(for profile: StreamProfile) -> URL {
        URL(string: "rtsp://192.0.2.10:554/Streaming/Channels/\(profile.id)")!
    }
}

/// Bytes and documents this file owns. Synthetic, invented here.
enum SnapFixtures {
    /// Not a decodable photograph — the plan's assertion is about the first two
    /// bytes, and a header plus a tail is what a camera's answer looks like at
    /// that level.
    static let jpeg: Data = {
        var data = Data([0xFF, 0xD8, 0xFF, 0xE0])
        data.append(contentsOf: Array("synthetic-jpeg-payload-for-task-1.10".utf8))
        data.append(contentsOf: [0xFF, 0xD9])
        return data
    }()

    /// A fixed wall clock, so a default filename can be asserted exactly.
    static let fixedDate: Date = {
        var components = DateComponents()
        components.year = 2026; components.month = 12; components.day = 13
        components.hour = 21; components.minute = 4; components.second = 9
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: components)!
    }()

    /// 1.5's synthetic ISAPI documents, read from the package's own fixtures —
    /// read, never rewritten: a fixture is 1.5's test data and this card may not
    /// touch it.
    static func hikCameraDeviceInfo() throws -> Data {
        try fixture("deviceInfo.xml")
    }

    static func hikStreamingChannelsCamera() throws -> Data {
        try fixture("streamingChannels_camera.xml")
    }

    private static func fixture(_ name: String) throws -> Data {
        let path = packageRoot().appendingPathComponent("Tests/Fixtures/hikvision")
            .appendingPathComponent(name)
        guard let data = FileManager.default.contents(atPath: path.path) else {
            preconditionFailure("missing 1.5 fixture \(path.path)")
        }
        return data
    }

    /// The package root, found by walking up from this source file, so a re-run
    /// from a fresh clone works at any path.
    static func packageRoot() -> URL {
        let fm = FileManager.default
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while url.pathComponents.count > 1 {
            if fm.fileExists(atPath: url.appendingPathComponent("Package.swift").path) { break }
            url = url.deletingLastPathComponent()
        }
        return url
    }
}
