import ArgumentParser
import Foundation
import VigilCore

// Task 1.12 — `vigil discover`.
//
// The command half of the discovery card. The probe half (`SADP`, `WSDiscovery`,
// `Bonjour` in `VigilCore/Discovery/`) asks the network the question; this file
// renders the answers as a table and a copyable hint, and nothing else.
//
// ### The two prohibitions, at the edge where they could regress
//
// The parse half proved them by absence (0 refs to `SecretStore`, `ConfigStore`,
// `SecItem`, `Authorization`, `URLSession`; no write call). A command layer is
// where absences regress, because wiring a command in is exactly what tempts a
// config read ("so I can mark which ones are already added") or a device write
// ("and while we're here..."). So the rule here is structural, not habitual:
//
//   1. NO CREDENTIAL. This file does not receive a `CommandDeps` — the struct
//      that carries `secrets`, `lockout`, and the config URL for every other
//      command. There is nothing here to attach to a probe, because there is
//      nothing here at all: discovery runs with no config loaded, no secret
//      store constructed, no guard touched. A discovered host is by definition
//      unauthenticated, and everything printed is what the network volunteered.
//
//   2. NOTHING IS WRITTEN. No `ConfigStore`, no `VigilConfig`, no file write,
//      no Keychain call — the command reads nothing from disk and returns an
//      exit code. The `vigil device add …` line is a string for a human to
//      copy, and copying is the operator's decision, made later, in a
//      different command, with a password this run never sees.
//
// ### Exit codes
//
// An empty scan is the NORMAL outcome, not an error: exit 0 with one line
// saying nothing answered. The only non-zero path is a bad `--timeout` (1.9's
// `2` — usage the operator fixes). Probe failures cannot throw: the VigilCore
// path returns what heard, and a network that heard nothing returns nothing.

// MARK: - The runner

/// Asks the network, renders, and returns the rows.
///
/// `probe` is the one seam. Production is `VigilCore.discover` — the real
/// multicast/mDNS path, exercised by hand against the binary (the card's
/// empty-result run is exactly that). Tests inject a fixed array so the
/// RENDERING and the exit-code rule are testable with no wire and no clock:
/// the parse/dedup surface was tested offline in 1.12's first half, and this
/// half's job is only "given rows, print them right; given none, print the
/// quiet line and stay at 0".
struct DiscoveryRunner: Sendable {
    var probe: @Sendable (Duration) async -> [DiscoveredDevice] = { timeout in
        await VigilCore.discover(timeout: timeout)
    }

    @discardableResult
    func run(seconds: Double, output: Output) async -> [DiscoveredDevice] {
        let devices = await probe(Duration.seconds(seconds))
        output.emit(text: DiscoverTable.text(devices, secondsLabel: DiscoverTable.secondsLabel(seconds)),
                    json: DiscoverPayload(devices: devices.map(DiscoverDevicePayload.init)))
        return devices
    }
}

// MARK: - The hint

/// The one line this command exists to produce per device: a complete
/// `vigil device add …` for a human to copy.
///
/// It is a hint and nothing more — never executed, never partially executed,
/// never checked against the config. The two values a human must supply
/// (`--user <user>`, the password via `--password-stdin`) stay literal
/// placeholders: this run has no user and must not want a password.
enum DiscoverHint {
    /// The full suggested command line for one row.
    ///
    /// SECURITY (the #29 review): this string exists to be PASTED, and a
    /// pasted line runs. Every value in it below the command name is
    /// device-influenced — an id drawn from the advertised serial, a host
    /// from the wire — so nothing is emitted raw. Each argument passes
    /// through `posixSingleQuoted`, and the host additionally through
    /// `hostToken`'s address-or-placeholder gate. Inside single quotes no
    /// escape character exists and no substitution happens: `$(...)`,
    /// backticks, `;`, `|`, newlines — all of it is data to the shell,
    /// which is exactly the property a copy-me line needs.
    static func addCommand(for device: DiscoveredDevice) -> String {
        let id = posixSingleQuoted(suggestedID(for: device))
        let vendor = posixSingleQuoted(device.vendor.map(\.rawValue) ?? "<hikvision|axis>")
        let host = posixSingleQuoted(hostToken(device.host))
        return "vigil device add \(id) --vendor \(vendor) --host \(host) "
            + "--user \(posixSingleQuoted("<user>")) --password-stdin"
    }

    /// A device id drawn from the serial (or the host, for a device that
    /// advertised no serial), sanitised into 1.9's `VigilConfig.deviceIdPattern`
    /// (`^[a-z0-9][a-z0-9-]{0,31}$`). Empty-after-sanitising yields the literal
    /// `<id>` placeholder — a hint is allowed to name its own blanks.
    static func suggestedID(for device: DiscoveredDevice) -> String {
        let raw = device.serial ?? device.host
        var out = ""
        for ch in raw.lowercased() {
            if ch.isASCII, ch.isLetter || ch.isNumber { out.append(ch) }
            else if out.last != "-" { out.append("-") }
        }
        while out.hasPrefix("-") { out.removeFirst() }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > 32 { out = String(out.prefix(32)) }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "<id>" : out
    }

    /// The host as a shell token — a GATE, not a quoter.
    ///
    /// The real host is emitted ONLY when it can be nothing but an
    /// address: an IPv4/IPv6 literal (`isAddressLiteral`) or a strict
    /// hostname (`isStrictHostname`). Everything else — command
    /// substitutions, pipes, `;`, newlines, ESC sequences, over-long
    /// labels — collapses to the literal placeholder `<host>`: inert in a
    /// shell, and honest about a wire that spelled its address as code.
    /// Ports are never part of this token; nothing here puts one in.
    ///
    /// The surviving token is still single-quoted by the caller — belt and
    /// braces: the gate decides WHAT may be named, the quoting decides how.
    static func hostToken(_ host: String) -> String {
        (isAddressLiteral(host) || isStrictHostname(host)) ? host : "<host>"
    }

    /// True only for a bare IPv4 or IPv6 literal. `inet_pton` is strict by
    /// design: it rejects spaces, `;`, brackets, `%zone` suffixes — every
    /// character a presentation address cannot contain.
    static func isAddressLiteral(_ host: String) -> Bool {
        // A NUL scalar would trap the String→C-string bridge before
        // inet_pton could reject it. No address has one; refuse first.
        guard host.utf8.firstIndex(of: 0) == nil else { return false }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return true }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, host, &v6) == 1
    }

    /// `^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$` checked by hand
    /// over UTF-8 bytes rather than by regex, deliberately: this gate is
    /// the exact line between a safe hint and a shell command, and a regex
    /// engine's `$` has line-terminator subtleties no paste-able line
    /// should ever lean on. Byte-wise the rule is identical — every byte
    /// ASCII alnum, `.` or `-`, first and last byte alnum, at most 253
    /// bytes. Any non-ASCII byte fails outright.
    static func isStrictHostname(_ host: String) -> Bool {
        func alnum(_ b: UInt8) -> Bool {
            (0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b)
        }
        guard let first = host.utf8.first, let last = host.utf8.last,
              host.utf8.count <= 253, alnum(first), alnum(last) else { return false }
        return host.utf8.allSatisfy { alnum($0) || $0 == 0x2E || $0 == 0x2D }
    }

    /// POSIX single-quoting — the only shell quoting that is inert by
    /// construction. Inside `'...'` there is no escape character and no
    /// substitution, so the single operation needed is: close, emit an
    /// escaped quote, reopen — an embedded `'` becomes 'backslash-quote'
    /// spliced between two quote pairs (see the pinned test for the exact
    /// byte pattern). Double-quoting is never used here, and never should
    /// be: `$`, backticks and backslash are all LIVE inside double quotes,
    /// which is precisely how PR #29's hint could become a command.
    static func posixSingleQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - The table

/// The human rendering: five columns, one indented `add with:` line per row,
/// one footer. Same facts as the payload, shaped twice (1.9's rule).
enum DiscoverTable {
    /// Device-advertised text is not allowed to move the operator's cursor.
    ///
    /// C0 (U+0000…U+001F), DEL (U+007F) and C1 (U+0080…U+009F) — the
    /// Unicode `Cc` category spelled as the scalar-value ranges it
    /// literally is, no Unicode-property table between the rule and the
    /// check — are what a terminal ACTS on (clear screen, set title, move
    /// cursor), not what it prints, and every field below is
    /// unauthenticated advertisement text, the `bonjour(<serviceType>)`
    /// source key included. They are stripped, not escaped-visible: a
    /// stripped field looks odd, which is honest, and the `add with:` line
    /// under the row names the host through its own gate regardless.
    ///
    /// The `--json` path is deliberately NOT sanitized — JSON encoding
    /// already makes control text inert there, and a downstream parser
    /// owns the value. Kept in this file per the review card: hoisting a
    /// shared helper into Output.swift is a separate call for the first
    /// other command that needs one.
    static func printable(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.filter { scalar in
            !(scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value))
        }))
    }

    static func text(_ devices: [DiscoveredDevice], secondsLabel: String) -> String {
        if devices.isEmpty {
            return "no device answered within \(secondsLabel) s — a normal outcome on a quiet network. "
                + "Nothing was added, written, or changed."
        }
        let header = ["HOST", "VENDOR", "MODEL", "SERIAL", "SOURCE"]
        let rows: [[String]] = devices.map {
            [printable($0.host), printable($0.vendor?.rawValue ?? "—"),
             printable($0.model ?? "—"), printable($0.serial ?? "—"),
             printable($0.source.key)]
        }
        var widths = header.map(\.count)
        for row in rows {
            for (i, cell) in row.enumerated() { widths[i] = max(widths[i], cell.count) }
        }
        func line(_ cells: [String]) -> String {
            var parts: [String] = []
            for (i, cell) in cells.enumerated() {
                if i == cells.count - 1 { parts.append(cell) }
                else { parts.append(cell + String(repeating: " ", count: widths[i] - cell.count + 2)) }
            }
            return parts.joined()
        }
        var lines = [line(header)]
        for (device, cells) in zip(devices, rows) {
            lines.append(line(cells))
            lines.append("    add with: \(DiscoverHint.addCommand(for: device))")
        }
        lines.append("")
        lines.append("\(devices.count) device(s) answered — vigil added nothing; run an `add with:` line "
                     + "to configure one, in your own shell, with your own password.")
        return lines.joined(separator: "\n")
    }

    /// "3.0" for a 3-second scan — the label is text-only, so one decimal is
    /// honest about the flag's Double without pretending sub-0.1 s precision.
    static func secondsLabel(_ seconds: Double) -> String {
        String(format: "%.1f", seconds)
    }
}

// MARK: - The payload

/// The `--json` document: `{"devices":[...]}`, one entry per row, in the
/// table's order.
struct DiscoverPayload: Encodable, Sendable {
    var devices: [DiscoverDevicePayload]
}

/// One table row as data.
///
/// `source` is the plan's spec spelled as JSON: a STRING key (`"sadp"`), not
/// the internal `DiscoverySource` shape — the `vendorSpecific` flag is the
/// dedup rule's input, not a fact an operator consumes.
///
/// The explicit `encode(to:)` is load-bearing, and it is 1.9's fix repeated:
/// a synthesized conformance uses `encodeIfPresent`, so a device with no
/// serial would emit a DIFFERENT key set than one with a serial, and every
/// consumer would need two shapes. These rows always carry all six keys;
/// absent facts are explicit `null`.
struct DiscoverDevicePayload: Encodable, Sendable {
    let vendor: String?
    let host: String
    let model: String?
    let serial: String?
    let source: String
    let addCommand: String

    private enum CodingKeys: String, CodingKey {
        case vendor, host, model, serial, source, addCommand = "add_command"
    }

    init(_ device: DiscoveredDevice) {
        vendor = device.vendor?.rawValue
        host = device.host
        model = device.model
        serial = device.serial
        source = device.source.key
        addCommand = DiscoverHint.addCommand(for: device)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(vendor, forKey: .vendor)        // `encode` on an Optional
        try c.encode(host, forKey: .host)            // emits null; `encodeIfPresent`
        try c.encode(model, forKey: .model)          // would omit the key, which
        try c.encode(serial, forKey: .serial)        // is the 1.9 stable-key bug
        try c.encode(source, forKey: .source)
        try c.encode(addCommand, forKey: .addCommand)
    }
}

// MARK: - Command-line edge

extension VigilCommand {
    /// `vigil discover [--timeout <s>] [--json]`
    ///
    /// The only subcommand in the CLI that takes no `CommandDeps`: there is no
    /// config to load for a question asked of the network at large, and no
    /// credential to have on hand for a device nobody has chosen yet.
    struct Discover: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "discover",
            abstract: "Ask the local network for cameras and recorders. Read-only: nothing is added, written, or dialled with credentials."
        )

        @Option(help: "Seconds to listen for replies (default 3.0)") var timeout: Double = 3.0
        @Flag(help: "Emit JSON") var json = false

        /// The timeout guard as a pure function — the range pinned offline.
        /// (Reading `@Option` values off a hand-made, unparsed command
        /// ABORTS the process, a trap this card's first test attempt sprang
        /// the hard way; exit codes themselves are proven from the real
        /// binary, as they were for 1.9.)
        static func timeoutError(_ timeout: Double) -> String? {
            guard timeout > 0, timeout <= 60 else {
                return "vigil discover: --timeout must be greater than 0 and at most 60 seconds"
            }
            return nil
        }

        mutating func run() async throws {
            let output = Output(json: json)
            if let usageError = Self.timeoutError(timeout) {
                output.error(usageError)
                throw ExitCode(VigilExit.usage.code)
            }
            // No do/catch: the probe path cannot throw, so there is no error to
            // map, and an empty scan is the normal path — not an error — which
            // is exactly why it stays here and leaves 0 behind it.
            _ = await DiscoveryRunner().run(seconds: timeout, output: output)
        }
    }
}
