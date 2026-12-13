import ArgumentParser
import Foundation
import VigilCore

// Task 1.11 — `vigil doctor`.
//
// The command layer for 1.11. The engine (`VigilCore.DoctorRunner`) asks six
// vendor-blind questions per device; this file supplies the two things
// VigilCore may never hold, because `Package.swift` is explicit that
// "VigilCore never names a vendor":
//
//   * the vendor-backed capabilities — identity probe and stream reads, both
//     through 1.9's single `deps.drivers` switch, and
//   * the admin-class read, whose two endpoints ARE vendor facts: Hikvision's
//     `/ISAPI/Security/users` (`userLevel`), and Axis's `pwdgrp` (the admin
//     group).
//
// ### The rule this file exists to hold
//
// The admin-class check reads OTHER users' entries. Three rules follow, and
// they are mechanical, not aspirational:
//
//   1. the parsers return at most one fact — the level/group of the
//      CONFIGURED user — and drop the rest of the document on the floor;
//   2. no string from that document other than the configured username
//      itself can reach a row, a table line, or a payload (the parsers
//      cannot even express "the second user's name" — they never store it);
//   3. a refusal is a RESULT. 403 → `unknown`. Unparseable → `unknown`.
//      Empty → `unknown`. NONE of them is `fail`, and nothing is retried —
//      a doctor that knocked twice on a permission door would spend a
//      device's lockout budget to re-ask a question that was already
//      answered.
//
// ### Exit codes, and why 1 is not in 1.9's enum
//
// 1.9's `VigilExit` is the map from "the command went wrong" to codes 2/3/4/5
// — an error API. Doctor's `1` is not an error: the command succeeded, the
// table rendered, and the table said a row failed. It is emitted at the
// ArgumentParser edge below (`ExitCode(report.exitCode)`) and nowhere else,
// so 2/3/4/5 keep their meanings untouched, and 1 means exactly "a row says
// stop" for any script that checks it.

// MARK: - The command

/// `vigil doctor` — every configured device, six checks, one row each.
///
/// Reads nothing but the config, and writes nothing at all. It is the most
/// read-only command in the project: no config write, no Keychain write, no
/// guard clear. It DIALS, though, which `device ls` pointedly does not —
/// doctor is the command that answers "what is true RIGHT NOW", and pays for
/// that with one honest request-chain per reachable device.
struct DeviceDoctor: Sendable {
    /// Per-device transport, injected so a test can drive the whole command
    /// without a socket — and so the request-count assertions ("after a
    /// refusal, ZERO more requests") are observable rather than hoped for.
    /// Production is 1.4's real client, one per device, guard included.
    var makeTransport: @Sendable (DeviceConfig, CommandDeps) -> any DoctorTransport

    init(
        makeTransport: @escaping @Sendable (DeviceConfig, CommandDeps) -> any DoctorTransport =
            { device, deps in
                ClientTransport(client: DeviceHTTPClient(device: device, secrets: deps.secrets,
                                                         guard: deps.lockout))
            }
    ) {
        self.makeTransport = makeTransport
    }

    /// Runs the table, renders it through 1.9's single door, and returns the
    /// report (the exit code is the ARGUMENT edge's call — see the header).
    @discardableResult
    func run(deps: CommandDeps) async throws -> DoctorReport {
        let devices = try ConfigStore(url: deps.configURL).load()
        let runner = DoctorRunner(
            transport: { device in makeTransport(device, deps) },
            probeIdentity: { device in
                try await deps.drivers(device, deps.secrets, deps.lockout).probe()
            },
            firstChannelStreams: { device in
                let driver = try await deps.drivers(device, deps.secrets, deps.lockout)
                guard let first = try await driver.channels().first else { return [] }
                return try await driver.streams(for: first)
            },
            adminCheck: { device, transport in
                await DoctorAdmin.read(device: device, transport: transport)
            },
            isGuardRejected: { id in await deps.lockout.isRejected(id) }
        )
        // Sequential, per the engine's rule: devices spend a lockout budget,
        // and a doctor that fanned out would multiply every mistake.
        var rows: [DoctorRow] = []
        rows.reserveCapacity(devices.count)
        for device in devices {
            rows.append(await runner.run(device: device))
        }
        let report = DoctorReport(rows: rows)
        deps.output.emit(text: DoctorTable.text(report), json: report)
        return report
    }
}

// MARK: - The admin-class read (the one vendor-knowledgeable edge)

/// The plan's two endpoints, their two parsers, and the one fact they are
/// allowed to yield: the configured user's level, or none.
enum DoctorAdmin {
    static func read(device: DeviceConfig, transport: any DoctorTransport) async -> DoctorCheck {
        switch device.vendor {
        case .hikvision:
            do {
                let (data, _) = try await transport.get("/ISAPI/Security/users")
                return hikCheck(device.username, usersXML: data)
            } catch {
                return refusal(error)
            }
        case .axis:
            do {
                let (data, _) = try await transport.get("/etc/pwdgrp")
                return axisCheck(device.username,
                                 pwdgrp: String(decoding: data, as: UTF8.self))
            } catch {
                return refusal(error)
            }
        }
    }

    /// Every failure of the user-list read, in one place, because they all
    /// answer the SAME row the same way: `unknown`.
    ///
    /// This function has no `.fail` — by review as much as by design: the
    /// battery checks "any row where a refusal or a permission problem has
    /// been upgraded to fail" is absent, and the way to guarantee that for
    /// every current AND future `DeviceError` is to make the catch-all
    /// unable to produce one. That is also why the shape is a single
    /// classify-not-exhaustive here while the ENGINE's switches are forced
    /// exhaustive: the engine must never let a new failure mode silently
    /// pick a reachable/auth sentence; the admin row's answer to ANYTHING it
    /// does not understand is, and stays, `unknown`.
    static func refusal(_ error: Error) -> DoctorCheck {
        let detail: String
        switch error as? DeviceError {
        case .http(let status):
            detail = status == 403
                ? "the device refused the user list (HTTP 403). That is the endpoint working — a permission answer, not a fault; the level stays unknown"
                : "the user list answered HTTP \(status) — level unknown"
        case .credentialRejected:
            // Auth was ok a moment ago, so this is the endpoint spending the
            // rejection budget — the honest statement of it, and NOTHING
            // further is asked.
            detail = "reading the user list met a credential refusal — nothing else is asked of this device; level unknown"
        default:
            detail = "the user list could not be read: \((error as? LocalizedError)?.errorDescription ?? String(describing: error)) — level unknown"
        }
        return DoctorCheck(name: "admin_user", status: .unknown, detail: detail)
    }

    /// Hikvision's `UserLevel` document: the level of `user`, or nothing.
    ///
    /// The delegate is a machine with one question and one answer — it keeps
    /// a per-user pair only while a `<user>` element is open, compares the
    /// name against the configured user, and KEEPS nothing else: no other
    /// name, no ids, and no level for a user nobody asked about is even
    /// retained, so none can be printed by a future edit to this file.
    static func hikCheck(_ user: String, usersXML data: Data) -> DoctorCheck {
        let name = "admin_user"
        let finder = HikUserLevelFinder(target: user)
        let parser = XMLParser(data: data)
        parser.delegate = finder
        // `parse()`'s own verdict is not the question: a MATCH aborts the
        // parse on purpose (returning false), and a document that parses
        // fully without the user is the same unknown as one that will not
        // parse at all. The only signal that matters is `found`.
        _ = parser.parse()
        guard let level = finder.found else {
            return DoctorCheck(name: name, status: .unknown,
                               detail: "the user list was empty, unreadable, or held no entry for '\(user)' — level unknown")
        }
        if level.lowercased() == "administrator" {
            return DoctorCheck(name: name, status: .ok,
                               detail: "the device reports '\(user)' as an Administrator")
        }
        return DoctorCheck(name: name, status: .warn,
                           detail: "the device reports '\(user)' at level '\(level)' — fine for viewing, not for device changes; the plan's admin-class means Administrator")
    }

    /// Axis's `pwdgrp`: `name:hash:uid:groups:gecos:home:shell` lines, of
    /// which this parser may retain exactly the fourth field of ONE line.
    ///
    /// The second field is a password hash. It is never compared, never
    /// stored, never concatenated — and this function cannot print it,
    /// because it drops every field except the two it names.
    static func axisCheck(_ user: String, pwdgrp: String) -> DoctorCheck {
        let name = "admin_user"
        var sawAnyLine = false
        for line in pwdgrp.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ":", omittingEmptySubsequences: false)
            guard fields.count >= 4 else { continue }
            sawAnyLine = true
            guard String(fields[0]) == user else { continue }   // the only name compared
            let uid = String(fields[2])
            let gid = String(fields[3])
            if uid == "0" || gid == "0" {
                return DoctorCheck(name: name, status: .ok,
                                   detail: "the device reports '\(user)' in the admin group")
            }
            return DoctorCheck(name: name, status: .warn,
                               detail: "the device reports '\(user)' outside the admin group — fine for viewing, not for device changes")
        }
        if !sawAnyLine {
            return DoctorCheck(name: name, status: .unknown,
                               detail: "pwdgrp was empty or unreadable — level unknown")
        }
        return DoctorCheck(name: name, status: .unknown,
                           detail: "pwdgrp holds no entry for '\(user)' — level unknown")
    }
}

/// The XMLParser delegate behind `hikCheck`. Deliberately dumber than the
/// document: it tracks "inside a <user>", that user's level, that user's
/// name, and nothing else — and stops caring the moment it has the one
/// answer it came for.
private final class HikUserLevelFinder: NSObject, XMLParserDelegate {
    private let target: String
    private var openUserName: String?
    private var levelOfOpenUser: String?
    private var capturing = false
    private var capture = ""
    var found: String?

    init(target: String) {
        self.target = target
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch elementName {
        case "user":
            // Which user this <user> block describes, and its level, come
            // apart in Hikvision's shape: the NAME is an attribute on a
            // child <strUser>, the LEVEL is the text of <userLevel>.
            openUserName = attributeDict["name"]
            levelOfOpenUser = nil
        case "userLevel":
            capturing = true
            capture = ""
        case "strUser":
            if let n = attributeDict["name"], n == target {
                openUserName = n
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if capturing { capture += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        switch elementName {
        case "userLevel":
            capturing = false
            levelOfOpenUser = capture.trimmingCharacters(in: .whitespacesAndNewlines)
        case "user":
            if let n = openUserName, n == target, let level = levelOfOpenUser, !level.isEmpty {
                found = level
                parser.abortParsing()          // the one answer; nothing else is wanted
            }
            openUserName = nil
            levelOfOpenUser = nil
        default:
            break
        }
    }
}

// MARK: - The table

/// The human rendering of a report. Column-stable, one device block per
/// device, and nothing in it that the payload does not also carry — 1.9's
/// rule from `Output`: text and payload are the same facts, shaped twice.
enum DoctorTable {
    static func text(_ report: DoctorReport) -> String {
        if report.rows.isEmpty {
            return "no devices configured — nothing to check. Add one with `vigil device add`"
        }
        var lines: [String] = []
        for row in report.rows {
            lines.append("\(row.device)  \(row.vendor)  \(row.host)  [\(row.status.rawValue)]")
            for check in row.checks {
                let padding = String(repeating: " ", count: max(0, 12 - check.name.count))
                let statusPadding = String(repeating: " ", count: max(0, 7 - check.status.rawValue.count))
                lines.append("  \(check.name)\(padding)\(check.status.rawValue)\(statusPadding)\(check.detail)")
            }
            lines.append("")
        }
        let fails = report.rows.filter { $0.status == .fail }.count
        let warns = report.rows.filter { $0.status == .warn }.count
        let unknowns = report.rows.filter { $0.status == .unknown }.count
        let oks = report.rows.filter { $0.status == .ok }.count
        lines.append("\(report.rows.count) device(s): \(oks) ok, \(warns) warn, \(fails) fail, \(unknowns) unknown"
                     + (report.exitCode == 1 ? " — a fail row: exit 1" : ""))
        return lines.joined(separator: "\n")
    }
}

// MARK: - Command-line edge

extension VigilCommand {
    /// `vigil doctor [--json]`
    struct Doctor: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "doctor",
            abstract: "Per-device diagnostics: reachable, auth, admin-class user, TLS, substream, clock skew."
        )

        @Flag(help: "Emit JSON") var json = false

        mutating func run() async throws {
            var deps = CommandDeps.live
            deps.output = Output(json: json)
            do {
                let report = try await DeviceDoctor().run(deps: deps)
                // 1 is the PLAN's doctor code — "a row says fail" — and it
                // is produced only here. It is not in 1.9's `VigilExit`
                // because it is not an error code: the command did its job.
                if report.exitCode != 0 {
                    throw ExitCode(report.exitCode)
                }
            } catch let code as ExitCode {
                throw code          // the 1 above, re-raised untouched
            } catch {
                // The six-line error-to-code block, IDENTICAL to
                // DeviceCommand.swift's private `runCommand`, which this
                // file may not import and 1.9's files may not be edited
                // for. Duplication disclosed in the PR body; 1.13+ should
                // promote one shared home. If they drift, the code map
                // drifts — which is exactly why 1.9 said so.
                let mapped = CommandError.from(error)
                deps.output.error(mapped.message)
                throw ExitCode(mapped.exit.code)
            }
        }
    }
}
