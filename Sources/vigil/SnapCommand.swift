import ArgumentParser
import Foundation
import VigilCore

// Task 1.10 — `vigil snap <camera> [-o path] [--profile main|sub]`.
//
// One JPEG, written to a file, and one line on stdout saying where. That is the
// whole command; everything below exists because the two things it must never do
// are (a) guess which camera or which stream the operator meant, and (b) put
// anything except that path on standard output.
//
// 1. A reference is parsed, never repaired. `nvr-1/3` is device `nvr-1`,
//    channel 3; a bare `cam` is channel 1 because the plan says so and it is the
//    one default that has a reason (a camera has one input, and 1.6/1.8 both
//    report it as channel 1). Beyond that default there is no default: `a/0`,
//    `nvr-1/`, `nvr-1/x`, `a/b/c` each exit 2 naming the shape that parses. A
//    silently-substituted channel is a snapshot of the wrong camera in a
//    wall-grid script, and the script has no way to know.
//
// 2. `--profile` selects, it does not fall back. A channel with no `sub` stream
//    is an error naming the roles that channel does have; it is never main
//    instead. Same rule as 1.6's driver: an empty or refused answer is an
//    error, not a silent substitute.
//
// 3. stdout carries the path and nothing else, in both modes. `Output.emit` is
//    the one door (1.9), and the text side of it is a single line here, so
//    `vigil snap cam -o /tmp/x.jpg | xargs...` stays pipeable and `--json` stays
//    parseable. Every diagnostic goes to stderr.
//
// Two things this file does NOT have, both on purpose and both in the PR body:
// it does not touch 1.9's files, so the error→exit-code block at the bottom is
// repeated rather than shared (one word in DeviceCommand.swift removes it); and
// it does not register itself in Main.swift, so argv cannot reach `vigil snap`
// yet — the commands and the tests below run in-process, which is what Task
// 1.9's harness made possible and what this card's test rule asks for.

// MARK: - Camera reference

/// `<device>` or `<device>/<channel>` — the operator's one argument, resolved to
/// the two facts a request needs.
///
/// The grammar is closed and small on purpose. A device id is 1.1's pattern,
/// which cannot contain a separator, so a second `/` can only ever be a typo and
/// is reported as one rather than being split on again and reassembled into a
/// guess.
struct CameraRef: Equatable, Sendable {
    /// The device id exactly as the operator typed it (and exactly 1.1's
    /// pattern, which is what makes an exact `ConfigStore.device(id:)` match
    /// possible).
    var deviceId: String
    /// 1-based, as 1.6's `Channel.number` is 1-based.
    var channel: Int

    /// The separator. One character, and the only one a device id may not have.
    static let separator = "/"

    /// The plan's default: a bare device name is channel 1.
    static let defaultChannel = 1

    /// Parses a reference, or says precisely why it is not one.
    ///
    /// Every failure here is a usage error (2): nothing has been dialled,
    /// nothing has been written, and the fix is in what the operator typed.
    static func parse(_ raw: String) throws -> CameraRef {
        guard !raw.isEmpty else {
            throw CommandError(.usage,
                               "no camera given — write <device> or <device>\(separator)<channel>")
        }

        let parts = raw.components(separatedBy: separator)
        guard parts.count <= 2 else {
            throw CommandError(.usage,
                               "camera '\(raw)' has \(parts.count - 1) '\(separator)'s. A reference is "
                               + "<device> or <device>\(separator)<channel>, and a device id can never "
                               + "contain a '\(separator)' — so there is no way to read this one")
        }

        let deviceId = parts[0]
        try requireDeviceId(deviceId, in: raw)

        // No separator at all is the plan's one default. An EMPTY part after a
        // separator is not: `nvr-1/` is a channel position with nothing in it,
        // and defaulting it to 1 would make a truncated reference look like a
        // deliberate one.
        guard parts.count == 2 else {
            return CameraRef(deviceId: deviceId, channel: defaultChannel)
        }
        let channelText = parts[1]
        guard !channelText.isEmpty else {
            throw CommandError(.usage,
                               "camera '\(raw)' has a '\(separator)' but no channel after it. Drop the "
                               + "'\(separator)' for channel \(defaultChannel), or name one: "
                               + "<device>\(separator)1, <device>\(separator)2, ...")
        }

        let channel = try Self.channelNumber(channelText, in: raw)
        return CameraRef(deviceId: deviceId, channel: channel)
    }

    /// The channel part: ASCII digits, and 1 or more.
    ///
    /// Digits are checked as ASCII rather than via `Character.isNumber`, which
    /// is true for a non-ASCII digit a device could never have answered for.
    /// `0` is refused as its own case because it is the one value an operator
    /// reaches for when they mean "the first one", and the answer they need is
    /// that the numbering starts at 1, not a snapshot of nothing.
    private static func channelNumber(_ text: String, in raw: String) throws -> Int {
        guard !text.isEmpty, text.allSatisfy({ $0 >= "0" && $0 <= "9" }) else {
            throw CommandError(.usage,
                               "camera '\(raw)' has channel '\(text)', which is not a channel number. "
                               + "A channel is a positive integer: <device>\(separator)1, <device>\(separator)2, ...")
        }
        guard let number = Int(text) else {
            throw CommandError(.usage,
                               "camera '\(raw)' has a channel number too large to be one")
        }
        guard number >= 1 else {
            throw CommandError(.usage,
                               "camera '\(raw)' asks for channel 0. Channels are numbered from 1: "
                               + "<device>\(separator)1")
        }
        return number
    }

    /// 1.1's device-id rule, applied to the reference's first part.
    ///
    /// Checked here rather than left to the config lookup because a bad id
    /// cannot be in `vigil.toml` at all — 1.1's coder refuses to write one — so
    /// refusing it costs nothing and names the real problem (the id's spelling)
    /// instead of "no device 'Front', it lists: front-cam, gate-cam", which is a
    /// second question the operator did not ask.
    ///
    /// Note the duplication, disclosed in the PR body: the same regex is also
    /// inline in 1.9's `DeviceAdd.validate`, and this card may not edit that
    /// file. One `VigilConfig.isValidDeviceId(_:)` next to the pattern would
    /// own it once.
    private static func requireDeviceId(_ id: String, in raw: String) throws {
        guard id.range(of: "^[a-z0-9][a-z0-9-]{0,31}$", options: .regularExpression) != nil else {
            throw CommandError(.usage,
                               "camera '\(raw)' starts with '\(id)', which is not a device id "
                               + "(\(VigilConfig.deviceIdPatternDescription)): lowercase letters, digits "
                               + "and '-', starting with a letter or digit, 32 characters at most")
        }
    }
}

// MARK: - Where the bytes go

/// The one question `-o` answers: which path gets written, and which path gets
/// printed.
///
/// Both, as one value, so the two cannot drift — "print exactly the path
/// written" is a claim about this pair, and a pair is easier to check than a
/// convention.
struct SnapshotPath: Equatable, Sendable {
    /// What stdout gets, and what `--json` calls `path`: the path as the
    /// operator would write it from where they are standing.
    var printed: String
    /// Where the bytes actually go.
    var url: URL
}

// MARK: - snap

/// `vigil snap <camera> [-o path] [--profile main|sub] [--json]`.
///
/// Two seams beyond 1.9's `CommandDeps`, both about *when* and *where*, neither
/// of which belongs in `CommandDeps` (which is 1.9's type and about *who* and
/// *with what credentials*):
///
///   * `workingDirectory` — the plan's default name is `./<...>.jpg`, relative
///     to the operator's directory. A test that exercised that path through the
///     real `FileManager.default.currentDirectoryURL` would write a JPEG into
///     the package tree it is testing, which is the one thing this card's rules
///     forbid; the seam is how a case gets a temp directory instead without
///     changing what production does.
///   * `now` — same reason, smaller: the plan's `yyyyMMdd-HHmmss` is a
///     wall-clock name, and a test that wants to assert the exact filename needs
///     a fixed clock, while an operator needs the current one.
struct SnapshotCommand: Sendable {
    var camera: String
    /// `-o`: an explicit path. Written over, not refused — the plan says
    /// "overwrites".
    var output: String?
    /// `--profile`: the one role to ask for. Absent means `main`, per the plan.
    var profile: SnapshotProfile?
    var now: @Sendable () -> Date = Date.init
    var workingDirectory: @Sendable () -> URL = {
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    }

    func run(deps: CommandDeps) async throws {
        let ref = try CameraRef.parse(camera)

        // An unusable `-o` is a typo knowable with zero I/O, so it is refused
        // here — before the config is read, before a driver is built, before a
        // device spends a credential on a snapshot that had nowhere to go.
        if let given = output {
            try Self.validateOutputFlag(given)
        }

        // Config first, socket second. An unknown id and a channel beyond this
        // device's own ceiling are both answered from `vigil.toml` alone, so
        // neither opens a connection — and neither spends a device's one-try
        // credential budget (1.4c) on a reference that cannot be right.
        let device = try ConfigStore(url: deps.configURL).device(id: ref.deviceId)
        guard ref.channel <= device.maxChannels else {
            throw CommandError(.usage,
                               "device '\(device.id)' has \(device.maxChannels) channel(s) configured "
                               + "(max_channels), so channel \(ref.channel) is not a question to ask it. "
                               + "Fix the reference, or `max_channels` in \(deps.configURL.path)")
        }

        let driver = try await deps.drivers(device, deps.secrets, deps.lockout)

        // The channel and the stream are both READ, never computed — 1.6's
        // rule, one level up. `channels()` is the only way to get a
        // `Channel` value this protocol will accept, and `streams(for:)` is the
        // only way to get an id the device actually uses.
        let channel = try await selectChannel(ref: ref, device: device, driver: driver)
        let stream = try await selectStream(channel: channel, device: device, driver: driver)

        let bytes: Data
        do {
            bytes = try await driver.snapshot(channel: channel, profile: stream)
        } catch {
            throw CommandError.from(error, deviceId: device.id)
        }
        // An empty answer is not a JPEG and never was. Write nothing in that
        // case — a 0-byte `.jpg` next to a printed path is worse than no file,
        // because it reads like a snapshot that came out small.
        guard !bytes.isEmpty else {
            throw CommandError(.network,
                               "device '\(device.id)' channel \(channel.number) answered its "
                               + "\(stream.role.rawValue) stream with no image bytes — nothing was written")
        }

        let destination = try destination(deviceID: device.id, channel: channel.number)
        // `.atomic` writes into the destination's directory and renames, so a
        // missing directory fails — but with an `NSCocoaErrorDomain` dump that
        // burries the one thing the operator can act on. Ask first, say it plainly.
        // vigil never creates a directory for a snapshot: `-o` naming a folder
        // that does not exist is more likely a typo than an intention.
        let parent = destination.url.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: parent.path) else {
            throw CommandError(.usage,
                               "could not write \(destination.printed): \(parent.path) does not exist. "
                               + "Create it first — vigil does not create directories for a snapshot")
        }
        do {
            try bytes.write(to: destination.url, options: .atomic)
        } catch {
            throw CommandError(.usage,
                               "could not write \(destination.printed): \(Output.sanitised(error))")
        }

        // The path, and only the path. `-o out.jpg` prints `out.jpg`; the
        // default prints the plan's `./<device>-<channel>-<yyyyMMdd-HHmmss>.jpg`.
        deps.output.emit(text: destination.printed,
                         json: SnapPayload(path: destination.printed, bytes: bytes.count))
    }

    // MARK: Selecting

    /// The channel the reference names, as the device itself lists it.
    private func selectChannel(ref: CameraRef, device: DeviceConfig,
                               driver: DeviceDriver) async throws -> Channel {
        let channels: [Channel]
        do {
            channels = try await driver.channels()
        } catch {
            throw CommandError.from(error, deviceId: device.id)
        }
        guard let found = channels.first(where: { $0.number == ref.channel }) else {
            let listed = channels.map { String($0.number) }.joined(separator: ", ")
            throw CommandError(.usage,
                               "device '\(device.id)' has no channel \(ref.channel). It lists: "
                               + (channels.isEmpty ? "none" : listed)
                               + " — nothing was dialled for an image")
        }
        // A channel the device reports DOWN is still selected, and still
        // asked. "Down" is the device's own last answer, not a verdict on this
        // request; refusing it here would be this CLI guessing that a retry is
        // pointless, and an operator scripting a nightly grab needs the retry.
        return found
    }

    /// The one stream this command is allowed to ask for.
    private func selectStream(channel: Channel, device: DeviceConfig,
                              driver: DeviceDriver) async throws -> StreamProfile {
        let streams: [StreamProfile]
        do {
            streams = try await driver.streams(for: channel)
        } catch {
            throw CommandError.from(error, deviceId: device.id)
        }
        let wanted = (profile ?? .main).role
        guard let found = streams.first(where: { $0.role == wanted }) else {
            let roles = streams.map(\.role.rawValue)
            throw CommandError(.usage,
                               "device '\(device.id)' channel \(channel.number) has no \(wanted.rawValue) stream. "
                               + "It offers: " + (roles.isEmpty ? "nothing" : roles.joined(separator: ", "))
                               + (wanted == .sub
                                  ? " — `--profile sub` is never answered with the main stream, so nothing was dialled"
                                  : "")
                               + ". Fix the flag or the device, then ask again")
        }
        return found
    }

    // MARK: Naming

    /// `-o`'s two shapes that cannot name a file.
    ///
    /// Called from `run` (before any I/O) and again from `destination`, so that
    /// neither can be reached with the other's assumption unmet: the checks are
    /// pure, so running them twice costs a `hasSuffix`.
    @discardableResult
    static func validateOutputFlag(_ given: String) throws -> String {
        let trimmed = given.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            throw CommandError(.usage, "-o was given an empty path — name a file")
        }
        guard !trimmed.hasSuffix("/") else {
            throw CommandError(.usage,
                               "-o '\(given)' ends in '/' — a directory is not a file to write. "
                               + "Name the file inside it")
        }
        return trimmed
    }

    /// The plan's two naming rules: `-o` verbatim, otherwise
    /// `./<device>-<channel>-<yyyyMMdd-HHmmss>.jpg` in the working directory.
    func destination(deviceID: String, channel: Int) throws -> SnapshotPath {
        let directory = workingDirectory()
        if let given = output {
            let trimmed = try Self.validateOutputFlag(given)
            // Verbatim out, resolved against the working directory when the
            // operator gave a relative path — which is what a shell does, and
            // the least surprising thing for `-o out.jpg` to mean.
            let url = trimmed.hasPrefix("/")
                ? URL(fileURLWithPath: trimmed).standardizedFileURL
                : directory.appendingPathComponent(trimmed).standardizedFileURL
            return SnapshotPath(printed: trimmed, url: url)
        }

        let name = "\(deviceID)-\(channel)-\(Self.stamp(at: now())).jpg"
        return SnapshotPath(printed: "./\(name)", url: directory.appendingPathComponent(name))
    }

    /// The plan's `yyyyMMdd-HHmmss`, in the operator's own wall clock and
    /// locale-independent digits.
    ///
    /// The locale is pinned, the timezone deliberately is not: a file an
    /// operator names is named for the clock they are looking at, while a
    /// Turkish-locale device returning `1403`-style year digits into a
    /// `ls | sort` is a bug nobody asked for.
    static func stamp(at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}

extension SnapshotCommand: RunnableCommand {}

// MARK: - Payload

/// `snap --json` — exactly `{path, bytes}`, the plan's two keys.
///
/// No device block, no timestamp, no channel: a snapshot's answer is where the
/// file is and how big it is, and every other fact would be a second place for
/// the command to disagree with itself. Stable by construction — both keys are
/// non-optional, so 1.9's "the key set does not vary" rule costs nothing here.
struct SnapPayload: Encodable, Sendable {
    var path: String
    var bytes: Int
}

// MARK: - The `--profile` spelling, as argv sees it

/// 1.9's `VendorFlag` pattern: a local mirror of a core enum, so a bad value is
/// a parse error rather than a switch default, and so ArgumentParser never
/// touches a VigilCore model type.
///
/// `main` and `sub` only — the plan's two. `StreamRole.third` exists in the
/// contract and is deliberately not selectable from this command: a third
/// stream is not a thing either vendor configures the same way, and a flag that
/// promises it is a flag that will be wrong on one of them.
enum SnapshotProfile: String, ExpressibleByArgument {
    case main
    case sub

    var role: StreamRole {
        switch self {
        case .main: .main
        case .sub: .sub
        }
    }
}

// MARK: - Command-line edge

extension VigilCommand {
    /// `vigil snap <camera> [-o path] [--profile main|sub] [--json]`
    ///
    /// Reachable from argv once `Main.swift` lists it, which this card's file
    /// list says it may not do — see the PR body for the one-line change.
    struct Snap: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "snap",
            abstract: "Grab one JPEG from a camera and say where it landed."
        )

        @Argument(help: "Camera reference: <device> or <device>/<channel>") var camera: String
        @Option(name: .shortAndLong, help: "Where to write (default ./<device>-<channel>-<timestamp>.jpg; overwrites)")
        var output: String?
        @Option(help: "Which stream: main|sub (default main)") var profile: SnapshotProfile?
        @Flag(help: "Emit JSON") var json = false

        mutating func run() async throws {
            try await runSnapCommand(
                SnapshotCommand(camera: camera, output: output, profile: profile),
                json: json
            )
        }
    }
}

/// Runs `snap` with production dependencies, and turns an error into the plan's
/// exit code.
///
/// This is 1.9's `runCommand`, four lines, repeated because the one in
/// `DeviceCommand.swift` is file-private and this card may not edit that file.
/// The duplication is the whole reason it is called out: 1.9's own note says a
/// command that maps its own errors is how `4` stops meaning what an operator
/// scripts it to mean, and it is right. Both copies route through the SAME
/// `CommandError.from`, which is where the mapping lives — so what can drift
/// here is only the plumbing (`ExitCode`, and which stream the line goes to),
/// not a code. The fix is one word: drop `private` from `runCommand` and delete
/// this function.
private func runSnapCommand<Command: RunnableCommand>(_ command: Command, json: Bool) async throws {
    var deps = CommandDeps.live
    deps.output = Output(json: json)
    do {
        try await command.run(deps: deps)
    } catch {
        let mapped = CommandError.from(error)
        deps.output.error(mapped.message)
        throw ExitCode(mapped.exit.code)
    }
}
