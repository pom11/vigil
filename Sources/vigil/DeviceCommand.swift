import ArgumentParser
import Darwin
import Foundation
import VigilAxis
import VigilCore
import VigilHikvision
import VigilStream

// The `vigil device` commands: add, ls, rm, probe, unlock.
//
// Three rules hold this file together, and every odd-looking choice below is one
// of them.
//
// 1. A password never enters a config file, a payload, or a printed line. It is
//    read once (`readSecret`, echo off), written once (`SecretStore`), and
//    dropped. Nothing in this file names a password as a `let` that outlives the
//    write, and no payload type below has a credential field — see
//    `Output.emit`, whose whole reason to exist is that there is one printing
//    path to audit.
//
// 2. An exit code is a CLI's API. `VigilExit` is the plan's five codes and no
//    more, and every error that can leave a command is mapped here, explicitly,
//    rather than falling through to a default. `authRejected` (4) means one
//    thing: THIS device said NO to a credential we actually sent. Nothing else
//    may use it, because it is the one code an operator scripts around — "stop
//    dialling, and do not dial again until `vigil device unlock` says so".
//
// 3. A malformed config is never diagnosed as a dead device. `unreachable` (3)
//    sends someone outside to check a cable; a bad host string, a foreign stream
//    id, or a URL vigil could not name is the operator's own typo and must exit
//    2 with the fix spelled out. This is why `guardedRTSPURL` refuses the
//    `vigil.invalid` placeholder instead of returning it, and why an IPv6 host is
//    demanded in brackets at `add` time.

// MARK: - Exit codes

/// The CLI's exit-code API. Fixed by the plan; nothing maps to a code that is
/// not listed here, and no two meanings share a code.
enum VigilExit: Int32 {
    /// The command did what was asked.
    case ok = 0
    /// Usage or configuration the operator must fix: a bad flag, an unknown
    /// device id, a malformed config line, a missing stored password.
    case usage = 2
    /// The request did not complete against the device: no connection, a
    /// timeout, an HTTP status this client cannot answer, a body that ran out.
    case network = 3
    /// THIS device rejected a credential we sent. Retrying is refused until
    /// `vigil device unlock` clears the guard — which is why this code is never
    /// reused for a problem a retry could fix, or for one it cannot.
    case authRejected = 4
    /// TLS pin trouble: a pin that no longer matches, or an https device with
    /// no pin at all.
    case tlsPin = 5

    /// The code to leave a process with.
    var code: Int32 { rawValue }
}

/// A failure this CLI understands, with the code that reports it and the line an
/// operator reads.
///
/// Carries identifiers only — a device id, a host string as configured, a
/// channel number, a fingerprint. Never a credential value, and the message
/// builder for each `DeviceError` keeps to that: the cases whose payload could
/// in principle be sensitive (`tlsPinMismatch`, `tlsUnpinned`) carry certificate
/// hashes, which are public facts about a public key.
struct CommandError: Error, LocalizedError {
    let exit: VigilExit
    let message: String

    var errorDescription: String? { message }

    init(_ exit: VigilExit, _ message: String) {
        self.exit = exit
        self.message = message
    }
}

extension CommandError {
    /// The one error → exit-code mapping in this CLI.
    ///
    /// Exhaustive over `DeviceError` and `ConfigError` on purpose: a new case in
    /// either enum is a compile error here rather than a runtime default, so a
    /// new failure mode cannot silently borrow a code it does not mean. A
    /// failure of any other type is reported as `network` (3) — it came from
    /// below this CLI, from a socket or a device, which is the honest guess —
    /// and the message names the type so it can be filed, never swallowed.
    static func from(_ error: Error, deviceId: String? = nil) -> CommandError {
        switch error {
        case let rejected as DeviceError:
            return fromDeviceError(rejected, deviceId: deviceId)
        case let broken as ConfigError:
            return fromConfigError(broken)
        case let broken as LockoutStateError:
            // The guard's own file is unreadable and the guard refuses every
            // device until it is repaired. Repairing it is a human edit to a
            // file, so it is a config problem (2), not a network one — and
            // 1.4c's rule that nothing but an explicit clear lifts a
            // rejection is exactly why this cannot be 4 either.
            return CommandError(.usage, "vigil's lockout state is unreadable, so every device is refused: \(Output.sanitised(broken))")
        case let command as CommandError:
            return command
        default:
            return CommandError(.network, "\(deviceId.map { "device '\($0)': " } ?? "")\(Output.sanitised(error))")
        }
    }

    /// `DeviceError` → the plan's codes, one case at a time.
    ///
    /// The two judgements worth defending:
    ///
    /// - `missingCredential` is **4**, not 3. Nothing was sent and nothing was
    ///   rejected, but the plan's 4 is the operator's "a credential is the
    ///   problem" code, and 3 would send them to check a cable. The message
    ///   says plainly that nothing reached the device, so a script that treats
    ///   4 as "dial again" is already wrong for a reason unrelated to this
    ///   case. See the PR note: `unlock` is NOT the fix for this one.
    /// - `basicOverPlainHTTP` is **2**. The client refused to send; the device
    ///   never saw a credential, so 4 would blame a password for a transport
    ///   decision. The fix is in `vigil.toml` (add `tls`), which is usage.
    private static func fromDeviceError(_ error: DeviceError, deviceId: String?) -> CommandError {
        switch error {
        case .credentialRejected(let id):
            return CommandError(.authRejected,
                                "device '\(id)' rejected the stored credential, and vigil will not send it again until it is cleared. "
                                + "Set the password again if it changed, then run: vigil device unlock \(id)")
        case .missingCredential(let id):
            return CommandError(.authRejected,
                                "no password is stored for device '\(id)' — nothing was sent to it. "
                                + "Store one: vigil device add \(id) ... --password-stdin (the guard does not need clearing: no credential was ever rejected)")
        case .basicOverPlainHTTP:
            return CommandError(.usage,
                                "\(deviceId.map { "device '\($0)' " } ?? "the device ")offers Basic over plain HTTP, which vigil never answers. "
                                + "Set `tls = true` and a `tls_pin` for this device, or use a device that offers Digest")
        case .tlsPinMismatch(let expected, let got):
            return CommandError(.tlsPin,
                                "served certificate does not match the configured tls_pin. "
                                + "pinned: \(expected)\nserved:  \(got)\n"
                                + "If the device reissued its certificate, update `tls_pin` to the served value; otherwise stop and find out why")
        case .tlsUnpinned(let fingerprint):
            return CommandError(.tlsPin,
                                "this https device has no `tls_pin`, and vigil does not trust a certificate it has never verified. "
                                + "served fingerprint: \(fingerprint)\nSet it as `tls_pin` for this device (or re-run `vigil device add --pin \(fingerprint)`)")
        case .timeout:
            return CommandError(.network, "\(deviceId.map { "device '\($0)': " } ?? "")timed out")
        case .unreachable:
            return CommandError(.network,
                                "\(deviceId.map { "device '\($0)': " } ?? "")no usable connection. Check the host, the port, and that this device has an HTTP API")
        case .http(let status):
            return CommandError(.network, "\(deviceId.map { "device '\($0)': " } ?? "")answered HTTP \(status)")
        case .bodyTruncated:
            return CommandError(.network,
                                "\(deviceId.map { "device '\($0)' " } ?? "the device ")ended a chunked response early; nothing of that answer is used")
        case .bodyMalformed:
            return CommandError(.network,
                                "\(deviceId.map { "device '\($0)' " } ?? "the device ")framed a chunked response wrongly; nothing of that answer is used")
        case .bodyTooLarge:
            return CommandError(.network,
                                "\(deviceId.map { "device '\($0)' " } ?? "the device ")sent a body over the 8 MiB budget vigil holds; nothing of that answer is used")
        }
    }

    /// `ConfigError` → 2. Every one of these is a line in a file the operator
    /// owns, which is the definition of usage here.
    private static func fromConfigError(_ error: ConfigError) -> CommandError {
        switch error {
        case .invalidDeviceId(let id):
            return CommandError(.usage, "device id '\(id)' does not match \(VigilConfig.deviceIdPatternDescription)")
        case .duplicateDeviceId(let id):
            return CommandError(.usage, "two devices are both named '\(id)' — give one of them a different id")
        case .decodeFailed(let detail):
            return CommandError(.usage, "vigil.toml could not be read: \(detail)")
        case .plaintextCredentialKey(let deviceId, let key):
            return CommandError(.usage, (error as LocalizedError).errorDescription
                                ?? "device \(deviceId.map { "'\($0)'" } ?? "an entry") carries a `\(key)` key; vigil never reads a password from the config file")
        case .writeFailed(let detail):
            return CommandError(.usage, "vigil.toml could not be written: \(detail)")
        case .invalidTlsPin:
            return CommandError(.usage, (error as LocalizedError).errorDescription
                                ?? "a tls_pin is not a SHA-256 fingerprint — 64 hex characters, the form the device prints")
        case .unknownConfigKey:
            return CommandError(.usage, (error as LocalizedError).errorDescription
                                ?? "the config file carries a key vigil does not know")
        case .maxChannelsOutOfRange:
            return CommandError(.usage, (error as LocalizedError).errorDescription
                                ?? "max_channels must be a channel count: 1...256")
        case .portOutOfRange:
            return CommandError(.usage, (error as LocalizedError).errorDescription
                                ?? "a configured port is outside 1...65535")
        }
    }
}

// MARK: - Device-id validation, owned by the command layer

extension VigilConfig {
    /// The device-id rule, spelled once.
    ///
    /// `VigilCore.Config` holds the regex but is internal, and an operator who
    /// types `vigil device add FrontDoor ...` has to be told the rule in words.
    /// The pattern string is therefore re-declared only as prose here; the
    /// machine check stays where it is — `DeviceConfig.init(from:)` and
    /// `VigilConfig.save(to:)` both validate, so a command that skipped this
    /// would still not be able to write a bad id.
    static let deviceIdPatternDescription = "^[a-z0-9][a-z0-9-]{0,31}$"
}

// MARK: - Command dependencies
//
// Every command is a plain struct with a `run(deps:)`. ArgumentParser appears
// only at the bottom of this file, as the thin layer that turns argv into one of
// these structs. That split is what lets Task 1.9's tests run the commands
// in-process — a temp `VIGIL_CONFIG`, a `MemorySecretStore`, a guard on a scratch
// file, a driver factory that never opens a socket — instead of spawning a
// subprocess and reading its exit status, which would leave the password path
// untestable and the Keychain half mandatory.

/// How a command reaches one device's API.
///
/// Production is the one `switch device.vendor` in the project: the vendor
/// modules expose `makeHikvisionDriver` and `makeAxisDriver` (1.6 and 1.8 left
/// them vendor-qualified, and identical free-function signatures from two modules
/// are ambiguous the moment one file imports both), and this is the one file that
/// imports both.
typealias DriverFactory = @Sendable (_ device: DeviceConfig, _ secrets: any SecretStore,
                                      _ lockout: LockoutGuard) async throws -> DeviceDriver

/// Everything a command touches outside its own arguments.
struct CommandDeps: Sendable {
    var configURL: URL
    var secrets: any SecretStore
    var lockout: LockoutGuard
    var output: Output
    var drivers: DriverFactory
    /// Reads the operator's password. Production prompts with echo off, or
    /// drains one line of stdin when `--password-stdin` is given; a test hands
    /// back a value it invented.
    var secretReader: @Sendable (SecretSource) throws -> String
    /// Learns an https device's served fingerprint. Production opens one
    /// unauthenticated request and reads the refusal; a test returns a hex
    /// string it made up.
    var pinLearner: @Sendable (DeviceConfig) async throws -> String
    /// Asks the operator a yes/no question.
    var confirmer: @Sendable (String) throws -> Bool

    /// Production wiring.
    ///
    /// `lockout` is `.shared` here and only here: the executable is the process
    /// that talks to real devices, and 1.4c's rule that a rejection survives the
    /// process is the point of that file existing.
    static var live: CommandDeps {
        CommandDeps(
            configURL: VigilConfig.defaultURL,
            secrets: EnvSecretStore(wrapping: KeychainSecretStore()),
            lockout: .shared,
            output: Output(),
            drivers: productionDrivers,
            secretReader: liveSecretReader,
            pinLearner: livePinLearner,
            confirmer: liveConfirmer
        )
    }

    /// The one vendor switch.
    ///
    /// Hikvision routes through `makeHikvisionDriver`, which is 1.6c's
    /// branch-aware factory: it is the only way a device with no `http_port`
    /// gets an RTSP-swept channel source instead of an HTTP client pointed at
    /// nothing. Axis has no RTSP-only path yet, so an axis entry without an
    /// HTTP port is refused as a config error rather than dialled.
    static let productionDrivers: DriverFactory = { device, secrets, lockout in
        // The one `switch device.vendor` in the project, per 1.6's and 1.8's
        // note that the executable owns it.
        switch device.vendor {
        case .hikvision:
            return makeHikvisionDriver(device, secrets: secrets, guard: lockout, rtsp: RTSPProbe())
        case .axis:
            guard let port = device.httpPort, port > 0 else {
                throw CommandError(.usage,
                                   "device '\(device.id)' is axis with no `http_port`. An axis device with no HTTP API cannot be enumerated yet: VAPIX has no RTSP-only channel discovery, so set `http_port`")
            }
            return makeAxisDriver(device, client: DeviceHTTPClient(device: device, secrets: secrets,
                                                                  guard: lockout))
        }
    }
}

// MARK: - Where a password comes from

/// The two ways `device add` obtains a password. Both are read once, used once,
/// and never printed — including by the prompt itself, which writes the question
/// to stderr and turns terminal echo OFF before waiting.
enum SecretSource: Sendable {
    /// One line of standard input, trailing newline stripped.
    case stdin
    /// A prompt on the terminal, echo disabled for the read.
    case prompt
}

// MARK: - Config file

/// Reads and writes the device list.
///
/// A missing file is not an error: the first `device add` on a fresh machine has
/// nothing to read, and `VigilConfig.save(to:)` creates the parent directory.
struct ConfigStore: Sendable {
    let url: URL

    /// The devices on disk, in file order.
    func load() throws -> [DeviceConfig] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try VigilConfig.load(from: url).devices
    }

    /// Validates and writes the whole list, atomically (1.1's `save`).
    func save(_ devices: [DeviceConfig]) throws {
        try VigilConfig(devices: devices).save(to: url)
    }

    /// One device by exact id.
    ///
    /// Exact match, and only exact: `rm` and `unlock` have side effects on the
    /// operator's machine, and a prefix match would name the wrong device.
    func device(id: String) throws -> DeviceConfig {
        let devices = try load()
        guard let found = devices.first(where: { $0.id == id }) else {
            let known = devices.map(\.id)
            throw CommandError(.usage,
                               "no device '\(id)' in \(url.path)"
                               + (known.isEmpty ? " — the config lists no devices yet"
                                               : " — it lists: \(known.sorted().joined(separator: ", "))"))
        }
        return found
    }

    /// The host as it goes on screen: the string the operator typed, verbatim.
    ///
    /// Identity, on purpose. The rule this card was written for is "print the
    /// host as the operator configured it — never a resolved address they did
    /// not type", and the way to guarantee that is to have ONE host-printing
    /// function and to make it a no-op. Nothing in this CLI resolves a name,
    /// follows a CNAME, or rewrites a host for display; the only place a host is
    /// transformed at all is 1.4's `hostAuthority`, on the way to a socket.
    static func displayHost(_ host: String) -> String { host }
}

// MARK: - device add

/// `vigil device add <id> --vendor --host --user [--http-port|--no-http]
/// [--rtsp-port] [--tls] [--password-stdin] [--pin <hex>] [--name]`
///
/// Writes two things, on purpose, in that order: the secret (Keychain,
/// account = device id), then the config entry (no password field, ever). The
/// reason for the order is failure: a Keychain write can be refused by the
/// operator, and a secret stored for a device that is not in the config is a
/// harmless orphan that `device rm` and a re-`add` both clean up — whereas a
/// config entry with no secret behind it is a device that answers with
/// `missingCredential` forever and reads like a broken password.
struct DeviceAdd: Sendable {
    var id: String
    var vendor: Vendor
    var host: String
    var httpPort: Int?
    var noHTTP: Bool
    var rtspPort: Int
    var tls: Bool
    var user: String
    var pin: String?
    var name: String?
    var secretSource: SecretSource

    func run(deps: CommandDeps) async throws {
        let store = ConfigStore(url: deps.configURL)
        try Self.validate(id: id, host: host, rtspPort: rtspPort, httpPort: effectiveHTTPPort,
                          tls: tls, pin: pin, user: user)
        let existing = try store.load()
        guard !existing.contains(where: { $0.id == id }) else {
            throw CommandError(.usage,
                               "device '\(id)' is already configured. Replace it with `vigil device rm \(id) && vigil device add ...`, or re-run this command after removing it")
        }

        // The password is read last-but-one and written first: the only
        // network step (learning a fingerprint) happens BEFORE anything is
        // stored, so a device nobody can reach leaves no partial state.
        var storedPin: String?
        if tls {
            storedPin = try await pinFlow(deviceID: id, device: DeviceConfig(
                id: id, vendor: vendor, host: host, httpPort: effectiveHTTPPort,
                rtspPort: rtspPort, tls: true, username: user, tlsPin: nil, name: name), deps: deps)
        }

        // Read last, write first, use once. There is no second reference to
        // this value anywhere below: it goes into `setPassword` and nowhere
        // else, and no line of this file prints it.
        let password = try deps.secretReader(secretSource)
        guard !password.isEmpty else {
            throw CommandError(.usage, "a password must not be empty — nothing was written")
        }

        let device = DeviceConfig(id: id, vendor: vendor, host: host,
                                  httpPort: effectiveHTTPPort, rtspPort: rtspPort,
                                  tls: tls, username: user, tlsPin: storedPin,
                                  name: name ?? nil)
        do {
            try deps.secrets.setPassword(password, for: id)
        } catch {
            throw CommandError(.usage, "the password could not be stored for '\(id)': \(Output.sanitised(error))")
        }
        do {
            try store.save(existing + [device])
        } catch {
            // Roll the secret back rather than leave the pair half-written. If
            // the rollback itself fails, say so — an orphan Keychain item is a
            // fact the operator is owed, not a detail.
            var note = "nothing was added to \(deps.configURL.path): \(Output.sanitised(error))"
            do {
                try deps.secrets.deletePassword(for: id)
            } catch {
                note += " — and the password stored for '\(id)' could not be removed: \(Output.sanitised(error))"
            }
            throw CommandError(.usage, note)
        }

        // 1.4c, item 1: a password change is exactly the moment the one-try
        // budget resets. Nothing else clears a rejection.
        //
        // 3.3: but the reset is a bonus this add grants, never a condition
        // of it. Everything the command was asked to write is already on
        // disk at this point — a clear() that fails (a corrupt guard file
        // rethrows .corrupt) must not turn a COMPLETED add into an exit 2
        // whose re-run says "already configured". It lands in the output
        // as a warning and the exit code stays honest.
        let wasRejected = await deps.lockout.isRejected(id)
        var rejectionNote = ""
        if wasRejected {
            do {
                try await deps.lockout.clear(id)
            } catch {
                rejectionNote = "; WARNING: \(id) still carries a stored rejection this command "
                    + "could not clear: \(Output.sanitised(error)). The device IS added. "
                    + "Repair or remove the lockout state file, then run `vigil device unlock \(id)`"
            }
        }

        let served = "\(ConfigStore.displayHost(device.host)):"
            + (device.httpPort.map(String.init) ?? "no HTTP API")
        deps.output.emit(
            text: "added \(id): \(vendor.rawValue) \(served) "
                + "user \(device.username), password stored in the Keychain"
                + (wasRejected && rejectionNote.isEmpty
                    ? "; cleared \(id)'s stored rejection because a new password was written"
                    : "")
                + rejectionNote,
            json: AddedPayload(device: .init(device), rejectionsCleared: wasRejected && rejectionNote.isEmpty)
        )
    }

    /// `--no-http` and an absent `--http-port` both mean "no HTTP API"; the
    /// config's own encoding keeps absent absent (never 0).
    var effectiveHTTPPort: Int? {
        noHTTP ? nil : httpPort
    }

    /// Everything checkable without a device or a disk, before anything moves.
    ///
    /// The IPv6 rule belongs here: a bare `fe80::1` in `host` is reachable over
    /// HTTP (1.4c brackets the HTTP authority) but produces a URL that no RTSP
    /// player can parse, so vigil asks for the bracketed spelling at the one
    /// moment the operator is typing it. Both drivers then compose
    /// `rtsp://[fe80::1]:554/...` correctly, and `Output` prints the host as
    /// configured.
    static func validate(id: String, host: String, rtspPort: Int, httpPort: Int?,
                         tls: Bool, pin: String?, user: String) throws {
        if id.range(of: "^[a-z0-9][a-z0-9-]{0,31}$", options: .regularExpression) == nil {
            throw CommandError(.usage,
                               "device id '\(id)' does not match \(VigilConfig.deviceIdPatternDescription) — lowercase letters, digits and '-', starting with a letter or digit, 32 characters at most")
        }
        guard !user.isEmpty else {
            throw CommandError(.usage, "--user must not be empty")
        }
        guard !host.isEmpty else {
            throw CommandError(.usage, "--host must not be empty")
        }
        if host.contains(" ") || host.contains("/") || host.contains("@") {
            throw CommandError(.usage,
                               "host '\(host)' is not a hostname — no space, path, or '@'. A credential in a host string is never accepted: the credential belongs in the request, not the address")
        }
        if host.contains(":") && !host.hasPrefix("[") {
            throw CommandError(.usage,
                               "host '\(host)' is an IPv6 literal without brackets — write it as `[\(host)]`. Unbracketed, `rtsp://\(host):554/...` is not a host and a port, it is nothing, and every RTSP client will refuse it")
        }
        guard rtspPort > 0, rtspPort <= 65535 else {
            throw CommandError(.usage, "rtsp port \(rtspPort) is out of range 1...65535")
        }
        if let port = httpPort, !(1...65535).contains(port) {
            throw CommandError(.usage, "http port \(port) is out of range 1...65535")
        }
        if pin != nil, !tls {
            throw CommandError(.usage, "--pin without --tls: a pin is only checked on a TLS connection")
        }
        if let pin {
            let normalized = TLSPin.normalized(pin)
            guard normalized.count == 64, normalized.allSatisfy({ $0.isHexDigit }) else {
                throw CommandError(.usage, "pin '\(pin)' is not a SHA-256 fingerprint — 64 hex characters, the form the device prints")
            }
        }
    }

    /// The TLS pin decision, at add time.
    ///
    /// `--pin` is taken as the answer to "which certificate do you trust",
    /// verified against the served one by the first real request — vigil has no
    /// silent re-pin anywhere (1.4). Without `--pin`, one request is opened to
    /// LEARN the fingerprint: 1.4's client verifies the pin during the handshake,
    /// before any request byte, and refuses an unpinned https device with
    /// `tlsUnpinned(fingerprint:)`. So the very first request to a new https
    /// device is how the fingerprint is obtained, and it carries no credential:
    /// the client never sends one to an unpinned host.
    private func pinFlow(deviceID: String, device: DeviceConfig,
                         deps: CommandDeps) async throws -> String? {
        let given = pin.map { TLSPin.normalized($0) }
        guard given == nil else { return given }
        guard device.httpPort != nil else {
            throw CommandError(.usage,
                               "device '\(deviceID)' has --tls and no HTTP API to open a connection against. Pin it explicitly with `--pin <hex>` once you know the fingerprint")
        }
        let learned: String
        do {
            learned = try await deps.pinLearner(device)
        } catch {
            let mapped = CommandError.from(error, deviceId: deviceID)
            throw CommandError(mapped.exit,
                               "could not learn a fingerprint for '\(deviceID)': \(mapped.message). "
                               + "Add it anyway with `--pin <hex>`, or once the device is reachable")
        }
        deps.output.error("device '\(deviceID)' served fingerprint \(learned)")
        let accept: Bool
        do {
            accept = try deps.confirmer("pin \(learned) as this device's tls_pin?")
        } catch {
            throw CommandError(.usage, "no terminal to ask on — pin it explicitly with `--pin <hex>`")
        }
        guard accept else {
            throw CommandError(.usage,
                               "nothing written for '\(deviceID)': an https device with no pin is refused by design, so a half-added entry would only fail later with the same question")
        }
        return learned
    }
}

// MARK: - Production dependency wiring
//
// The four functions below are the ONLY production I/O in this file. Each is a
// `static let`/`static func` reached only from `CommandDeps.live`, so a test
// substituting all four leaves a command with no terminal, no Keychain, no
// socket and no `exit()` — which is what "run the command structs in-process"
// has to mean for the password path to be testable at all.

extension CommandDeps {
    /// Reads a password, once, and returns it. Never echoes it, never asks for
    /// confirmation of it, never prints it.
    ///
    /// `--password-stdin` drains standard input, which is what a shell pipeline
    /// and a `systemd` credential unit both want. Otherwise the prompt goes to
    /// standard error with terminal ECHO cleared for the duration of the read —
    /// a shoulder-survivable read, restored on every exit path including a
    /// throw, because leaving a terminal with echo off is a worse bug than the
    /// password.
    static let liveSecretReader: @Sendable (SecretSource) throws -> String = { source in
        switch source {
        case .stdin:
            guard let line = readLine(strippingNewline: true) else {
                throw CommandError(.usage, "--password-stdin was given but standard input is empty")
            }
            return line
        case .prompt:
            return try TerminalSecret().read("Password: ")
        }
    }

    /// One unauthenticated request to a TLS device with no pin, to LEARN the
    /// served fingerprint.
    ///
    /// This is not a bypass of 1.4's TOFU rule, it IS that rule used as the
    /// prompt: the client refuses any unpinned https device with
    /// `DeviceError.tlsUnpinned(fingerprint: _)` before it sends a credential,
    /// so the refusal is the answer. No credential is ever offered to an
    /// unpinned host, which is why a brand-new TLS device can be added without
    /// the operator already knowing a hex string.
    static let livePinLearner: @Sendable (DeviceConfig) async throws -> String = { device in
        let client = DeviceHTTPClient(device: device,
                                      secrets: EmptySecretStore(),
                                      guard: LockoutGuard())   // the shared guard: this IS production
        do {
            _ = try await client.get("/")
        } catch let error as DeviceError {
            if case .tlsUnpinned(let fingerprint) = error { return fingerprint }
            throw error
        }
        // No refusal means the device answered without pinning trouble — which
        // a pinned-never-configured client should never allow. Say so rather
        // than invent a fingerprint.
        throw CommandError(.network,
                           "the device answered without reporting a certificate, so there is no fingerprint to pin")
    }

    /// Asks a yes/no question on a terminal.
    static let liveConfirmer: @Sendable (String) throws -> Bool = { question in
        FileHandle.standardError.write(Data("\(question) [y/N] ".utf8))
        guard let answer = readLine() else {
            throw CommandError(.usage, "no answer read")
        }
        return ["y", "yes"].contains(answer.trimmingCharacters(in: .whitespaces).lowercased())
    }
}

/// A password read from a terminal with echo cleared.
struct TerminalSecret: Sendable {
    /// Reads one line from standard input with terminal ECHO OFF.
    ///
    /// `tcsetattr` is restored in a `defer`, so a throw between clear and read
    /// still hands the operator back a working terminal. The value is returned
    /// and nothing else: it is not written to a log, not echoed, not compared
    /// against a re-typed copy.
    func read(_ prompt: String) throws -> String {
        FileHandle.standardError.write(Data(prompt.utf8))
        let fd = FileHandle.standardInput.fileDescriptor
        var original = termios()
        guard tcgetattr(fd, &original) == 0 else {
            throw CommandError(.usage, "standard input is not a terminal — pass the password on standard input with --password-stdin")
        }
        var quiet = original
        quiet.c_lflag &= ~UInt(ECHO)
        guard tcsetattr(fd, TCSAFLUSH, &quiet) == 0 else {
            throw CommandError(.usage, "could not turn terminal echo off — refusing to prompt for a password that would be visible")
        }
        defer {
            var restore = original
            tcsetattr(fd, TCSAFLUSH, &restore)
            FileHandle.standardError.write(Data("\n".utf8))
        }
        return readLine(strippingNewline: true) ?? ""
    }
}

/// A secret store that holds nothing, used ONLY while learning a TLS
/// fingerprint.
///
/// The client asked for a password would be a password SENT, and an unpinned TLS
/// device has not earned one yet. `nil` from this store makes 1.4's client throw
/// `missingCredential` if it ever reached that line — but it cannot: the pin
/// check runs during the handshake, before a credential is needed. This type is
/// the proof of that ordering, and an assertion that the ordering is real.
struct EmptySecretStore: SecretStore {
    func password(for deviceId: String) throws -> String? { nil }
    func setPassword(_ secret: String, for deviceId: String) throws {
        throw CommandError(.usage, "no password is stored while a TLS fingerprint is being learned")
    }

    func deletePassword(for deviceId: String) throws {}
}


// MARK: - device ls

/// `vigil device ls` — the config file, read back.
///
/// Lists what is configured; dials nothing. A device that is down is still
/// listed, because "what do I have configured" and "what is answering" are
/// different questions, and mixing them is how `ls` becomes `doctor` badly.
struct DeviceList: Sendable {
    func run(deps: CommandDeps) async throws {
        let devices = try ConfigStore(url: deps.configURL).load()
        let payload = ListPayload(devices: devices.map(ListPayload.Entry.init))
        if devices.isEmpty {
            deps.output.emit(text: "no devices configured. Add one with `vigil device add <id> --vendor hikvision|axis --host H --user U`",
                             json: payload)
            return
        }
        var lines = ["ID\tVENDOR\tHOST\tHTTP\tRTSP\tTLS\tUSER"]
        for device in devices {
            lines.append([device.id, device.vendor.rawValue, ConfigStore.displayHost(device.host),
                          device.httpPort.map(String.init) ?? "none", String(device.rtspPort),
                          device.tls ? (device.tlsPin == nil ? "unpinned" : "pinned") : "off",
                          device.username].joined(separator: "\t"))
        }
        deps.output.emit(text: lines.joined(separator: "\n"), json: payload)
    }
}

// MARK: - device rm

/// `vigil device rm <id>` — deletes the config entry AND the stored secret.
///
/// Both halves, in one command, because a device that is gone from the config
/// but keeps its Keychain item is a secret with no owner on the operator's
/// machine. The pairing is also why the id is matched exactly (see
/// `ConfigStore.device(id:)`): the Keychain account IS the device id, so a
/// prefix-tolerant lookup here would delete a neighbour's secret — a real,
/// unrecoverable side effect, which is why 1.9's tests carry a two-device case.
struct DeviceRemove: Sendable {
    var id: String

    func run(deps: CommandDeps) async throws {
        let store = ConfigStore(url: deps.configURL)
        let devices = try store.load()
        guard devices.contains(where: { $0.id == id }) else {
            throw CommandError(.usage,
                               "no device '\(id)' in \(deps.configURL.path) — nothing was removed, and nothing was deleted from the Keychain")
        }
        let remaining = devices.filter { $0.id != id }
        try store.save(remaining)
        // The secret goes after the config entry: if the Keychain refuses, the
        // state left behind is an orphan secret (harmless, nameable, and
        // reported) rather than a config entry pointing at nothing.
        do {
            try deps.secrets.deletePassword(for: id)
        } catch {
            throw CommandError(.usage,
                               "removed '\(id)' from \(deps.configURL.path), but its stored password could NOT be removed: \(Output.sanitised(error)). "
                               + "Delete it by hand: service \(KeychainSecretStore.service), account \(id)")
        }
        deps.output.emit(
            text: "removed \(id): config entry and stored password (\(remaining.count) device(s) left)",
            json: RemovedPayload(removed: id, remaining: remaining.map(\.id))
        )
    }
}

// MARK: - device unlock

/// `vigil device unlock <id>` — the one, explicit way to allow a refused device
/// to be dialled again.
///
/// Deliberately boring, per 1.4c: it names ONE device, resets THAT device only,
/// and says whether it did anything. No `--all`, no `--force`, no timeout that
/// does it behind the operator's back. A stale rejection is annoying; an
/// accidental unlock is how a bad credential gets re-sent to a camera that
/// locks its accounts.
///
/// The device must be configured. The guard file is keyed by id, so unlocking an
/// id that is not in the config would be either a typo or a request to edit a
/// file by hand, and `vigil` does not do either silently.
struct DeviceUnlock: Sendable {
    var id: String

    func run(deps: CommandDeps) async throws {
        let store = ConfigStore(url: deps.configURL)
        guard try store.load().contains(where: { $0.id == id }) else {
            throw CommandError(.usage,
                               "no device '\(id)' in \(deps.configURL.path) — unlock only clears a rejection for a configured device, by its exact id")
        }
        let wasRejected = await deps.lockout.isRejected(id)
        let errorBefore = await deps.lockout.stateError()
        try await deps.lockout.clear(id)
        let errorAfter = await deps.lockout.stateError()
        deps.output.emit(
            text: wasRejected
                ? "cleared the stored rejection for \(id) — vigil may send its credential again"
                : "\(id) has no stored rejection — nothing was changed",
            json: UnlockPayload(device: id, wasRejected: wasRejected,
                                stateErrorBefore: errorBefore.map { "\($0)" },
                                stateErrorAfter: errorAfter.map { "\($0)" })
        )
    }
}

// MARK: - device probe

/// `vigil device probe <id> [--json]` — one device, answered live.
///
/// The first command in the project that sends an operator's credential to a
/// device, so the shape of the answer is a security surface:
///
///   * The payload has no credential field, and cannot: it is assembled from
///     `DeviceConfig` addressing facts plus `DeviceInfo`/`Channel`/`StreamProfile`
///     — 1.6's contract types, which carry no user, no Authorization header, and
///     no digest. `username` is a config fact and appears in `ls`, which is the
///     config surface; in `probe` it is left out, because a probe document is
///     what an operator pipes into other tools and pastes into a bug report.
///   * The host is printed EXACTLY as configured (`ConfigStore.displayHost` is
///     identity for everything except an already-bracketed literal, which it
///     prints as typed too). Nothing here resolves a name, and an address the
///     operator did not type is never shown as if they had typed it.
///   * One channel failing never fails the probe (1.6's contract, honoured
///     here): that channel comes back with an empty `streams` and an `error`
///     naming why, and the rest of the list is still returned. The probe's exit
///     code is the DEVICE's verdict, not the worst per-channel one — except
///     when the failure is `authRejected`, which is device-wide by definition
///     and is what the operator must be able to script around.
struct DeviceProbe: Sendable {
    var id: String

    func run(deps: CommandDeps) async throws {
        let store = ConfigStore(url: deps.configURL)
        let device = try store.device(id: id)
        // 1.6's carried decision: `DeviceInfo` keeps its settled five fields, so
        // "this device has no HTTP API" is derived from config here rather than
        // added as a field every vendor driver would have to fill.
        let rtspOnly = device.httpPort == nil || device.httpPort == 0
        let driver = try await deps.drivers(device, deps.secrets, deps.lockout)

        // Identity: only a device with an HTTP API has a document to answer
        // from. An RTSP-only gap is absent information, never a guess.
        var info: DeviceInfo?

        if !rtspOnly {
            do {
                info = try await driver.probe()
            } catch {
                let mapped = CommandError.from(error, deviceId: id)
                // Which failures stop the probe and which do not — the
                // distinction is the whole point:
                //
                //   * refused credential — exit 4, immediately. A probe that
                //     printed a partial answer would look healthy while the
                //     device was locking its accounts.
                //   * no connection at all — exit 3, immediately. `channels()`
                //     would time out on the same socket, five seconds later,
                //     with the same diagnosis: a probe that takes twice as long
                //     to say the same thing is worse, not more thorough.
                //   * a certificate that is not yet pinned, a config we cannot
                //     dial — exit 5 / 2, immediately, for the same reason as
                //     the timeout: every later request meets the identical
                //     wall, so continuing prints the same sentence twice and
                //     buries the one action that fixes it.
                //   * a document that is missing or unparseable — the ONLY
                //     category that continues, and 1.6's rule honoured at the
                //     command: a device with no identity document still has
                //     channels, and listing them is the useful answer.
                switch error as? DeviceError {
                case .http, .bodyMalformed, .bodyTruncated:
                    deps.output.error("device '\(id)': no identity: \(mapped.message)")
                default:
                    throw mapped
                }
            }
        }

        let channels: [Channel]
        do {
            channels = try await driver.channels()
        } catch {
            throw CommandError.from(error, deviceId: id)
        }

        var rows: [ProbePayload.Channel] = []
        rows.reserveCapacity(channels.count)
        for channel in channels {
            var errors: [String] = []
            var streams: [StreamProfile] = []
            do {
                streams = try await driver.streams(for: channel)
            } catch let error {
                let mapped = CommandError.from(error, deviceId: id)
                if mapped.exit == .authRejected { throw mapped }
                errors.append(mapped.message)
            }

            var streamViews: [ProbePayload.Stream] = []
            for stream in streams {
                let url: String
                do {
                    url = try guardedRTSPURL(driver.rtspURL(for: stream), device: device,
                                             channel: channel.number)
                } catch let error as CommandError {
                    // A URL vigil could not name is a config fact, and one bad
                    // profile does not make the channel's other profiles wrong.
                    errors.append(error.message)
                    continue
                }
                streamViews.append(ProbePayload.Stream(stream, rtsp: url))
            }
            rows.append(ProbePayload.Channel(channel, streams: streamViews, errors: errors))
        }

        let payload = ProbePayload(
            device: .init(device),
            info: info.map(ProbePayload.Info.init),
            channels: rows,
        )
        deps.output.emit(text: Self.textReport(device: device, info: info, rows: rows,
                                               rtspOnly: rtspOnly),
                         json: payload)
    }

    /// The RTSP URL, or a config error — never a placeholder.
    ///
    /// Both drivers answer `rtspURL(for:)` with the reserved never-resolves host
    /// `vigil.invalid` when `URLComponents` rejects what they were given (1.6c
    /// for Hikvision, 1.8 for Axis): a host that is not a host, or an id that is
    /// not that driver's. Returning it would be the worse answer — playing a
    /// name that cannot resolve ends as a timeout, and a timeout is reported as
    /// an unreachable device, which is the single most misleading thing this
    /// command could print about a typo in vigil.toml.
    ///
    /// This is the guard the reviewer asked for, on BOTH paths, and it is in
    /// this file rather than in either driver because the driver's protocol
    /// member is non-throwing by contract (1.6) while the command's is not.
    func guardedRTSPURL(_ url: URL, device: DeviceConfig, channel: Int) throws -> String {
        let host = url.host ?? ""
        let escapedHost = url.host(percentEncoded: true) ?? ""
        let playableScheme = url.scheme == "rtsp" || url.scheme == "rtsps"
        // A host carrying a percent-escape is not a host: it is what comes back
        // when `URLComponents` is handed something it cannot treat as an
        // authority and escapes the colons instead. It looks like a URL, and no
        // RTSP player will open it.
        let escaped = escapedHost.contains("%")
        guard !host.isEmpty, !escaped, host != "vigil.invalid", playableScheme else {
            throw CommandError(.usage,
                               "device '\(device.id)' channel \(channel): vigil could not name the RTSP address for this stream "
                               + "(host '\(device.host)' as configured). "
                               + "Write the `host` in `vigil.toml` as a hostname, an IPv4 address, or an IPv6 literal in brackets"
                               + (device.host.contains(":") ? " — `[\(device.host)]`" : "")
                               + "; nothing was dialled")
        }
        return url.absoluteString
    }

    /// The human report. One channel per line, offline flagged, per-channel
    /// errors inline.
    static func textReport(device: DeviceConfig, info: DeviceInfo?,
                           rows: [ProbePayload.Channel], rtspOnly: Bool) -> String {
        var lines: [String] = []
        lines.append("\(device.id)  \(device.vendor.rawValue)  \(ConfigStore.displayHost(device.host))  "
                     + "http_port: \(device.httpPort.map(String.init) ?? "none")  "
                     + "rtsp_port: \(device.rtspPort)  api: \(rtspOnly ? "rtsp-only" : "http")")
        if let info {
            lines.append("model: \(info.model)  serial: \(info.serial)  firmware: \(info.firmware)  name: \(info.name)")
        } else {
            lines.append(rtspOnly
                ? "identity: unavailable (no HTTP API — a device with no http_port has no identity document)"
                : "identity: no answer from the device")
        }
        if rows.isEmpty {
            lines.append("channels: the device listed none")
        }
        for row in rows {
            let state = row.online ? "up" : "down"
            let streamText = row.streams.isEmpty
                ? "no streams"
                : row.streams.map { "\($0.role) \($0.width)x\($0.height)@\($0.fps)" }.joined(separator: ", ")
            var line = "ch\(row.number)  \(row.name)  [\(state)]  \(streamText)"
            if let first = row.errors.first { line += "  — \(first)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Payloads
//
// Every payload is snake_case by explicit `CodingKeys` (see `Output`), carries
// addressing and device facts only, and is `Encodable` — which is the whole
// reason the credential rule is checkable: to leak a password into `--json` you
// would have to add a field to one of these types, in this section, where it is
// one grep away.

/// A device's addressing, in the shape both `ls` and `probe` want.
///
/// `username` is here because `ls` is the config surface and an operator
/// checking what they configured needs it; `probe` uses the same type, which is
/// a deliberate trade — see the note on `DeviceProbe`. What is never here is a
/// password, a Keychain reference, or a token.
struct DeviceView: Codable, Sendable {
    var id: String
    var vendor: String
    /// EXACTLY as configured — never a resolved address.
    var host: String
    var httpPort: Int?
    var rtspPort: Int
    var tls: Bool
    var tlsPin: String?
    var name: String?
    var username: String
    /// `http`, or `rtsp-only` for a device with no HTTP API.
    ///
    /// 1.6's carried decision: `DeviceInfo` keeps its settled five fields, so
    /// the fact "this device has no HTTP API" is derived from config here, at
    /// the rendering edge, rather than added to the contract every vendor
    /// driver would have to fill. It is config, not something a device said.
    var api: String

    private enum CodingKeys: String, CodingKey {
        case id, vendor, host, username, tls, api, name
        case httpPort = "http_port"
        case rtspPort = "rtsp_port"
        case tlsPin = "tls_pin"
    }

    init(_ device: DeviceConfig) {
        id = device.id
        vendor = device.vendor.rawValue
        host = ConfigStore.displayHost(device.host)
        httpPort = device.httpPort
        rtspPort = device.rtspPort
        tls = device.tls
        tlsPin = device.tlsPin
        name = device.name
        username = device.username
        api = Self.api(device)
    }

    /// The one place the plan's `api = "rtsp-only"` is derived, so `ls`, `add`
    /// and `probe` cannot disagree about a fact that is one `if` deep.
    static func api(_ device: DeviceConfig) -> String {
        (device.httpPort == nil || device.httpPort == 0) ? "rtsp-only" : "http"
    }
}

/// `device add` — what was written, with the same field names `ls` uses.
struct AddedPayload: Encodable, Sendable {
    var device: DeviceView
    var rejectionsCleared: Bool

    private enum CodingKeys: String, CodingKey {
        case device
        case rejectionsCleared = "rejections_cleared"
    }
}

/// `device ls` — every configured device, in file order.
struct ListPayload: Encodable, Sendable {
    var devices: [Entry]

    struct Entry: Encodable, Sendable {
        var id: String
        var vendor: String
        var host: String
        var httpPort: Int?
        var rtspPort: Int
        var tls: Bool
        var tlsPinned: Bool
        var name: String?
        var username: String

        private enum CodingKeys: String, CodingKey {
            case id, vendor, host, username, tls, name
            case httpPort = "http_port"
            case rtspPort = "rtsp_port"
            case tlsPinned = "tls_pinned"
        }

        init(_ device: DeviceConfig) {
            id = device.id
            vendor = device.vendor.rawValue
            host = ConfigStore.displayHost(device.host)
            httpPort = device.httpPort
            rtspPort = device.rtspPort
            tls = device.tls
            tlsPinned = device.tlsPin != nil
            name = device.name
            username = device.username
        }
    }
}

/// `device rm` — the pairing, proven in the document: the id removed, and every
/// id that is still there.
struct RemovedPayload: Encodable, Sendable {
    var removed: String
    var remaining: [String]
}

/// `device unlock` — one device, one verdict, and whether anything moved.
struct UnlockPayload: Encodable, Sendable {
    var device: String
    var wasRejected: Bool
    var stateErrorBefore: String?
    var stateErrorAfter: String?

    private enum CodingKeys: String, CodingKey {
        case device
        case wasRejected = "was_rejected"
        case stateErrorBefore = "state_error_before"
        case stateErrorAfter = "state_error_after"
    }
}

/// `device probe` — the plan's shape: `device`, `info`, `channels[].streams[]`.
struct ProbePayload: Encodable, Sendable {
    /// The config facts behind this answer — addressing only.
    ///
    /// The one deliberate difference from `DeviceView`, and the reason it is a
    /// separate type instead of a shared one: `probe` is the document an
    /// operator pipes into another tool, pastes into a bug report, or asks an
    /// assistant to read. `username` is not a secret — it is plaintext in
    /// `vigil.toml` by design, and 1.1's decoder refuses only *password*-shaped
    /// keys — but it is a login name, and `ls` is the command for "what did I
    /// configure". A probe answer is about the device.
    struct Device: Encodable, Sendable {
        var id: String
        var vendor: String
        /// EXACTLY as configured — never a resolved address.
        var host: String
        var httpPort: Int?
        var rtspPort: Int
        var tls: Bool
        var tlsPinned: Bool
        var api: String

        private enum CodingKeys: String, CodingKey {
            case id, vendor, host, tls, api
            case httpPort = "http_port"
            case rtspPort = "rtsp_port"
            case tlsPinned = "tls_pinned"
        }

        /// Stable keys: a device with no HTTP API emits `"http_port": null`, not
        /// an absent key — the same rule as `ProbePayload.info`, for the same
        /// reason. `0` is never written: the plan's 1.6c gate is that "no HTTP
        /// API" is an absent-or-null port, and 1.1 encodes absent as absent.
        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(vendor, forKey: .vendor)
            try container.encode(host, forKey: .host)
            try container.encodeIfPresent(httpPort, forKey: .httpPort)
            if httpPort == nil { try container.encodeNil(forKey: .httpPort) }
            try container.encode(rtspPort, forKey: .rtspPort)
            try container.encode(tls, forKey: .tls)
            try container.encode(tlsPinned, forKey: .tlsPinned)
            try container.encode(api, forKey: .api)
        }

        init(_ device: DeviceConfig) {
            id = device.id
            vendor = device.vendor.rawValue
            host = ConfigStore.displayHost(device.host)
            httpPort = device.httpPort
            rtspPort = device.rtspPort
            tls = device.tls
            tlsPinned = device.tlsPin != nil
            api = DeviceView.api(device)
        }
    }

    var device: Device
    /// Null for an RTSP-only device: it has no identity document, and a
    /// synthesized serial is a fabricated device identity.
    var info: Info?
    var channels: [Channel]
    /// Set when the identity read failed, so a caller does not read a null
    /// `info` as "the device says nothing" when it means "we could not ask".

    private enum CodingKeys: String, CodingKey {
        case device, info, channels
    }

    /// Stable keys, explicitly — including the ones that are null.
    ///
    /// `JSONEncoder`'s synthesized conformance uses `encodeIfPresent` for an
    /// optional, which DROPS the key when the value is nil. That would make
    /// `probe --json` a document whose key set depends on the device: `info`
    /// present for a camera with an HTTP API, absent for one behind a NAT. The
    /// plan asks for stable keys, and a script's `jq '.info'` should not have to
    /// know which kind of device answered — so the key is always written, and
    /// null is a value rather than an absence.
    ///
    /// The same rule holds for every payload in this file: the key set is the
    /// contract, and it does not vary by device.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(device, forKey: .device)
        try container.encodeIfPresent(info, forKey: .info)
        try container.encode(channels, forKey: .channels)
        // Explicit null, not omission: the difference a script can rely on.
        if info == nil {
            try container.encodeNil(forKey: .info)
        }
    }

    struct Info: Encodable, Sendable {
        var vendor: String
        var model: String
        var serial: String
        var firmware: String
        var name: String

        init(_ info: DeviceInfo) {
            vendor = info.vendor.rawValue
            model = info.model
            serial = info.serial
            firmware = info.firmware
            name = info.name
        }
    }

    struct Channel: Encodable, Sendable {
        var number: Int
        var name: String
        var online: Bool
        var streams: [Stream]
        /// Per-channel failures, so one bad channel is visible without failing
        /// the probe (1.6's contract, honoured at the rendering edge).
        var errors: [String]

        private enum CodingKeys: String, CodingKey {
            case number, name, online, streams, errors
        }

        init(_ channel: VigilCore.Channel, streams: [Stream], errors: [String]) {
            number = channel.number
            name = channel.name
            online = channel.online
            self.streams = streams
            self.errors = errors
        }
    }

    struct Stream: Encodable, Sendable {
        var id: String
        var role: String
        var codec: String
        var width: Int
        var height: Int
        var fps: Int
        var rtsp: String

        private enum CodingKeys: String, CodingKey {
            case id, role, codec, width, height, fps, rtsp
        }

        init(_ profile: VigilCore.StreamProfile, rtsp: String) {
            id = profile.id
            role = profile.role.rawValue
            codec = profile.codec
            width = profile.width
            height = profile.height
            fps = profile.fps
            self.rtsp = rtsp
        }
    }
}

// MARK: - Command-line edge
//
// ArgumentParser lives ONLY in this section. Every type above it is a plain
// struct with `run(deps:)`, which is what makes the plan's test rule —
// "run the command structs in-process with a temp VIGIL_CONFIG and
// MemorySecretStore" — true rather than aspirational: argv is parsed by
// ArgumentParser, and the parsed values are copied into a struct that knows
// nothing about argv, stdout, or `exit()`.
//
// The exit-code rule lives HERE, in one function (`runCommand`), because a CLI
// with five meaningful codes has to have exactly one place where an error
// becomes a number. A command that caught its own errors and printed its own
// code is how `4` stops meaning what the operator scripts it to mean.

/// The `--vendor` spelling, as argv sees it.
///
/// A local mirror of `VigilCore.Vendor`, not a conformance of it: teaching a
/// VigilCore type `ExpressibleByArgument` from the executable would put an
/// ArgumentParser conformance on a core model type, and 1.13+'s iOS/SwiftUI
/// surface imports `Vendor` without ArgumentParser anywhere near it. `init?`
/// means a bad value is ArgumentParser's own usage error — the plan's `2`,
/// produced by the framework rather than re-implemented here.
enum VendorFlag: String, ExpressibleByArgument {
    case hikvision
    case axis

    /// The core model this spelling names.
    var vendor: Vendor {
        switch self {
        case .hikvision: .hikvision
        case .axis: .axis
        }
    }
}

extension VigilCommand {
    /// `vigil device ...`
    struct Device: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "device",
            abstract: "Configure and inspect the cameras and recorders in vigil.toml.",
            subcommands: [Add.self, List.self, Remove.self, Probe.self, Unlock.self]
        )
    }
}

extension VigilCommand.Device {
    /// `vigil device add <id> --vendor --host --user [...]`
    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "add",
            abstract: "Add a device: the config entry, and its password in the Keychain."
        )

        @Argument(help: "Device id: \(VigilConfig.deviceIdPatternDescription)")
        var id: String

        @Option(help: "hikvision|axis") var vendor: VendorFlag
        @Option(help: "Host or address as you type it into a browser; an IPv6 literal in brackets") var host: String
        @Option(help: "HTTP API port. Omit, or use --no-http, for a device with no HTTP API") var httpPort: Int?
        @Flag(help: "This device has no HTTP API — channels are discovered over RTSP") var noHTTP = false
        @Option(help: "RTSP port (default 554)") var rtspPort: Int = 554
        @Flag(name: .customLong("tls"), help: "Reach the HTTP API over https") var tls = false
        @Option(help: "Device username") var user: String
        @Flag(help: "Read the password from standard input instead of prompting") var passwordStdin = false
        @Option(help: "tls_pin: the 64-hex SHA-256 of the served certificate (https only)") var pin: String?
        @Option(help: "A name for this device") var name: String?
        @Flag(help: "Emit JSON") var json = false

        mutating func run() async throws {
            if httpPort != nil, noHTTP {
                throw CommandError(.usage, "--http-port and --no-http are mutually exclusive: a device either has an HTTP API or it does not")
            }
            let command = DeviceAdd(
                id: id, vendor: vendor.vendor, host: host, httpPort: httpPort, noHTTP: noHTTP,
                rtspPort: rtspPort, tls: tls, user: user, pin: pin, name: name,
                secretSource: passwordStdin ? .stdin : .prompt
            )
            try await runCommand(command, json: json)
        }
    }

    /// `vigil device ls`
    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "ls",
                                                       abstract: "List the configured devices.")
        @Flag(help: "Emit JSON") var json = false

        mutating func run() async throws {
            try await runCommand(DeviceList(), json: json)
        }
    }

    /// `vigil device rm <id>`
    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "rm",
            abstract: "Remove a device: its config entry AND its stored password."
        )

        @Argument(help: "Device id, exactly as configured") var id: String
        @Flag(help: "Emit JSON") var json = false

        mutating func run() async throws {
            try await runCommand(DeviceRemove(id: id), json: json)
        }
    }

    /// `vigil device probe <id>`
    struct Probe: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "probe",
            abstract: "Ask one device for itself: identity, channels, streams."
        )

        @Argument(help: "Device id, exactly as configured") var id: String
        @Flag(help: "Emit JSON") var json = false

        mutating func run() async throws {
            try await runCommand(DeviceProbe(id: id), json: json)
        }
    }

    /// `vigil device unlock <id>`
    struct Unlock: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "unlock",
            abstract: "Allow ONE device vigil has refused to be dialled again."
        )

        @Argument(help: "Device id, exactly as configured") var id: String
        @Flag(help: "Emit JSON") var json = false

        mutating func run() async throws {
            try await runCommand(DeviceUnlock(id: id), json: json)
        }
    }
}

/// Runs one command with production dependencies and turns an error into the
/// plan's exit code.
///
/// Everything a command needs is either a flag or a `CommandDeps.live` field;
/// nothing here knows a device, a password, or `exit()` beyond the code it
/// returns.
private func runCommand<Command: RunnableCommand>(_ command: Command, json: Bool) async throws {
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

/// Anything with a `run(deps:)`. The protocol exists so `runCommand` is one
/// function rather than five copies of the same error-to-exit-code block — the
/// block whose drift would be the bug.
protocol RunnableCommand: Sendable {
    func run(deps: CommandDeps) async throws
}

extension DeviceAdd: RunnableCommand {}
extension DeviceList: RunnableCommand {}
extension DeviceRemove: RunnableCommand {}
extension DeviceProbe: RunnableCommand {}
extension DeviceUnlock: RunnableCommand {}
