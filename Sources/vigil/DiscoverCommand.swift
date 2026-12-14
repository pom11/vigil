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
    static func addCommand(for device: DiscoveredDevice) -> String {
        let host = hostToken(device.host)
        let vendor = device.vendor.map(\.rawValue) ?? "<hikvision|axis>"
        return "vigil device add \(suggestedID(for: device)) --vendor \(vendor) "
            + "--host \(host) --user <user> --password-stdin"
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

    /// The host as a shell token. Wire addresses never contain spaces, but an
    /// mDNS instance name can, and a hint that breaks quoting is a hint that
    /// mis-adds a device.
    static func hostToken(_ host: String) -> String {
        host.contains(" ") || host.contains("'") ? "\"\(host)\"" : host
    }
}

// MARK: - The table

/// The human rendering: five columns, one indented `add with:` line per row,
/// one footer. Same facts as the payload, shaped twice (1.9's rule).
enum DiscoverTable {
    static func text(_ devices: [DiscoveredDevice], secondsLabel: String) -> String {
        if devices.isEmpty {
            return "no device answered within \(secondsLabel) s — a normal outcome on a quiet network. "
                + "Nothing was added, written, or changed."
        }
        let header = ["HOST", "VENDOR", "MODEL", "SERIAL", "SOURCE"]
        let rows: [[String]] = devices.map {
            [$0.host, $0.vendor?.rawValue ?? "—", $0.model ?? "—", $0.serial ?? "—", $0.source.key]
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
