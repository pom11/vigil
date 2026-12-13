import Foundation

// Task 1.11 — the engine behind `vigil doctor`.
//
// A doctor earns its keep by being honest, not reassuring, and that sentence is
// load-bearing in this file. Every check below answers one of four things, and
// the fourth is the one that keeps appearing in this code:
//
//   ok       — the device confirmed it
//   warn     — a real gap an operator should fix (plain HTTP, a skewed clock)
//   fail     — a real fault that must be acted on (no route, a rejected
//              credential, a pin that no longer matches)
//   unknown  — we could not ask, or asking was refused, and BOTH are results
//
// `unknown` is not a failure dressed up, and a refusal is never a fault. A
// device that answers 403 to a user-list endpoint has said "not for you" —
// that is the endpoint working, and upgrading it to `fail` would teach an
// operator to distrust the table. Equally, this engine never retries a
// question a device refused (a retry is a second attempt where the first was a
// permission answer, not a flake), and once a credential is known-rejected the
// engine dials nothing at all: a doctor that trips the lockout guard would be
// breaking the very thing it reports.
//
// Vendor-blind by rule (`VigilCore never names a vendor`, per Package.swift):
// this file asks six vendor-free questions and takes the two vendor-specific
// ones — the identity probe, and the admin-class read — as injected
// capabilities, wired by `Sources/vigil/DoctorCommand.swift`.

// MARK: - Status and rows

/// What a check concluded. Raw values are the spellings `--json` uses.
public enum DoctorStatus: String, Codable, Sendable, CaseIterable {
    case ok
    case warn
    case fail
    case unknown
}

/// One check's verdict, in the shape a table row and a JSON record share.
public struct DoctorCheck: Codable, Sendable, Equatable {
    public var name: String
    public var status: DoctorStatus
    /// One line, for a human. Carries device facts only — a status code, a
    /// level name, a delta in seconds. Never a password, a user list, a hash.
    public var detail: String

    public init(name: String, status: DoctorStatus, detail: String) {
        self.name = name
        self.status = status
        self.detail = detail
    }
}

/// One device's six checks, plus the row's own summary.
///
/// `Encodable` only: these payloads are a rendering surface, never parsed
/// back — a doctor table is not an input to anything, and declaring a
/// decoder for it would invite exactly the "read a report, act on it" bug
/// this command exists to prevent.
public struct DoctorRow: Encodable, Sendable, Equatable {
    public var device: String
    /// Host EXACTLY as configured — the command layer passes the display host
    /// in, and nothing here resolves a name.
    public var host: String
    public var vendor: String
    public var checks: [DoctorCheck]

    /// The row's summary: `fail` if any check fails, else `warn`, else
    /// `unknown`, else `ok`. Derived, never stored, so it cannot disagree
    /// with its checks.
    public var status: DoctorStatus {
        if checks.contains(where: { $0.status == .fail }) { return .fail }
        if checks.contains(where: { $0.status == .warn }) { return .warn }
        if checks.contains(where: { $0.status == .unknown }) { return .unknown }
        return .ok
    }

    private enum CodingKeys: String, CodingKey {
        case device, host, vendor, checks, status
    }

    /// Stable keys, explicitly, per 1.9's payload rule: the key set is the
    /// contract and does not vary by device.
    public init(device: String, host: String, vendor: String, checks: [DoctorCheck]) {
        self.device = device
        self.host = host
        self.vendor = vendor
        self.checks = checks
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(device, forKey: .device)
        try container.encode(host, forKey: .host)
        try container.encode(vendor, forKey: .vendor)
        try container.encode(checks, forKey: .checks)
        try container.encode(status, forKey: .status)
    }
}

/// The whole table.
public struct DoctorReport: Encodable, Sendable, Equatable {
    public var rows: [DoctorRow]

    public init(rows: [DoctorRow]) {
        self.rows = rows
    }

    /// The plan's exit rule: 1 only when a row is `fail`. A table of nothing
    /// but warnings, or nothing but unknowns, exits 0 — a warn is advice, and
    /// a script must be able to tell "go look" from "stop".
    public var exitCode: Int32 {
        rows.contains(where: { $0.status == .fail }) ? 1 : 0
    }
}

// MARK: - What the engine needs from outside

/// Anything that can GET a path from one device. `DeviceHTTPClient` satisfies
/// this shape exactly; a test hands the engine a recording double instead,
/// which is how "no new attempt on the device" becomes an assertion rather
/// than a hope.
public protocol DoctorTransport: Sendable {
    func get(_ path: String) async throws -> (Data, HTTPURLResponse)
}

/// The production transport: 1.4's client, one per device, guard included.
/// A device's credential lives in that client, nowhere else.
public struct ClientTransport: DoctorTransport {
    let client: DeviceHTTPClient

    public init(client: DeviceHTTPClient) {
        self.client = client
    }

    public func get(_ path: String) async throws -> (Data, HTTPURLResponse) {
        try await client.get(path)
    }
}

// MARK: - The engine

/// Runs the six checks for one device, in one fixed order, sequentially.
///
/// Sequential on purpose: devices answer one request per connection and
/// spend a lockout budget per mistake, so a doctor that fanned out would make
/// every failure N-fold. Nothing here opens a socket of its own — it asks
/// `transport` and the two injected capabilities.
public struct DoctorRunner: Sendable {
    /// One request door per device (production: a fresh 1.4 client each).
    let transport: @Sendable (DeviceConfig) -> any DoctorTransport
    /// "Can the stored credential actually read this device?" Production: the
    /// vendor driver's identity document, which a working credential must be
    /// able to fetch — so a returned `DeviceInfo` IS the auth proof.
    let probeIdentity: @Sendable (DeviceConfig) async throws -> DeviceInfo
    /// The first channel's stream profiles (production: the driver's
    /// `channels()` + `streams(for:)`). Checked is the FIRST channel only:
    /// a doctor triages, it does not survey; an NVR with 32 inputs costs one
    /// stream read, and the row says which channel it spoke for.
    let firstChannelStreams: @Sendable (DeviceConfig) async throws -> [StreamProfile]
    /// The admin-class read — the plan's two vendor endpoints, parsed behind
    /// the command layer's vendor switch. Returns its own `DoctorCheck` so a
    /// 403 can become `unknown` AT the site that knows the vendor's answer
    /// shape, and this engine never has to name a vendor path to judge one.
    let adminCheck: @Sendable (DeviceConfig, any DoctorTransport) async -> DoctorCheck
    /// 1.4c's guard, consulted BEFORE any socket: a device already marked
    /// rejected is reported from the guard, not re-dialled.
    let isGuardRejected: @Sendable (String) async -> Bool
    /// Local clock, injected so a skewed-clock test measures against a fixed
    /// `now` instead of the test runner's wall time.
    let now: @Sendable () -> Date

    public init(transport: @escaping @Sendable (DeviceConfig) -> any DoctorTransport,
                probeIdentity: @escaping @Sendable (DeviceConfig) async throws -> DeviceInfo,
                firstChannelStreams: @escaping @Sendable (DeviceConfig) async throws -> [StreamProfile],
                adminCheck: @escaping @Sendable (DeviceConfig, any DoctorTransport) async -> DoctorCheck,
                isGuardRejected: @escaping @Sendable (String) async -> Bool,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.transport = transport
        self.probeIdentity = probeIdentity
        self.firstChannelStreams = firstChannelStreams
        self.adminCheck = adminCheck
        self.isGuardRejected = isGuardRejected
        self.now = now
    }

    /// The six checks, in the table's order, for one device.
    public func run(device: DeviceConfig) async -> DoctorRow {
        var reachable = DoctorCheck(name: "reachable", status: .unknown,
                                    detail: "not asked")
        var auth = DoctorCheck(name: "auth", status: .unknown, detail: "not asked")
        var admin = DoctorCheck(name: "admin_user", status: .unknown,
                                detail: "not reached: no verdict on auth yet")
        var tls = Self.tlsConfigCheck(device)
        var substream = DoctorCheck(name: "substream", status: .unknown,
                                    detail: "not asked")
        var skew = DoctorCheck(name: "clock_skew", status: .unknown,
                               detail: "not asked")

        let httpPort = (device.httpPort == nil || device.httpPort == 0) ? nil : device.httpPort

        if httpPort == nil {
            // A device configured with no HTTP API: the four HTTP rows are
            // unanswerable by definition, and an empty answer is `unknown`,
            // not `fail` — the config says nothing was ever promised. The
            // stream read is still worth asking, because 1.6c discovers
            // channels for exactly these devices over RTSP.
            reachable = DoctorCheck(name: "reachable", status: .unknown,
                                    detail: "no HTTP API configured — nothing was dialled")
            auth = DoctorCheck(name: "auth", status: .unknown,
                               detail: "no HTTP API configured")
            tls = DoctorCheck(name: "tls", status: .warn,
                              detail: "no HTTP API to pin a certificate on; the RTSP stream is this device's own TLS question")
            admin = DoctorCheck(name: "admin_user", status: .unknown,
                                detail: "no HTTP API to read device users from")
            skew = DoctorCheck(name: "clock_skew", status: .unknown,
                               detail: "no HTTP response to read a Date header from")
            substream = await substreamCheck(device)
            return DoctorRow(device: device.id, host: device.host,
                             vendor: device.vendor.rawValue,
                             checks: [reachable, auth, admin, tls, substream, skew])
        }

        // An https device with no pin: 1.4 refuses to connect at all, so
        // NOTHING can be asked of it and no row pretends otherwise. No
        // socket is opened to "check reachability" — the refusal IS the
        // diagnosis, and it is a warn (a config gap with a named fix) rather
        // than a fail (a fault of the device's).
        if device.tls && device.tlsPin == nil {
            reachable = DoctorCheck(name: "reachable", status: .unknown,
                                    detail: "not asked: vigil refuses any connection to an unpinned https device")
            auth = DoctorCheck(name: "auth", status: .unknown,
                               detail: "not asked: no connection is made to an unpinned https device")
            admin = DoctorCheck(name: "admin_user", status: .unknown,
                                detail: "not asked: no connection is made to an unpinned https device")
            skew = DoctorCheck(name: "clock_skew", status: .unknown,
                               detail: "not asked: no connection is made to an unpinned https device")
            substream = await substreamCheck(device)
            return DoctorRow(device: device.id, host: device.host,
                             vendor: device.vendor.rawValue,
                             checks: [reachable, auth, admin, tls, substream, skew])
        }

        // A device under a stored rejection: the guard answers for it, and
        // the doctor dials NOTHING — zero sockets, zero new attempts. The
        // auth row fails from the guard's own record (that is a fact about
        // this credential), but reachable stays `unknown`, because nothing
        // was asked of the device and the last rejection does not say what
        // is true at the socket today.
        if await isGuardRejected(device.id) {
            reachable = DoctorCheck(name: "reachable", status: .unknown,
                                    detail: "not asked: the stored rejection blocks every request, and a rejection is not a cable")
            auth = DoctorCheck(name: "auth", status: .fail,
                               detail: "vigil holds a stored rejection for this device and will not send anything again until `vigil device unlock \(device.id)` clears it")
            admin = DoctorCheck(name: "admin_user", status: .unknown,
                                detail: "not asked: a rejected credential earns no more attempts")
            skew = DoctorCheck(name: "clock_skew", status: .unknown,
                               detail: "not asked: nothing was dialled")
            substream = DoctorCheck(name: "substream", status: .unknown,
                                    detail: "not asked: nothing was dialled")
            return DoctorRow(device: device.id, host: device.host,
                             vendor: device.vendor.rawValue,
                             checks: [reachable, auth, admin, tls, substream, skew])
        }

        // One plain GET answers two questions and can surface a third. It is
        // the reachability probe because any HTTP answer, of any kind,
        // proves reachability; the client may answer a 401 challenge on the
        // way, which is where a wrong password first surfaces. Only ONE
        // request either way — and when this GET is refused for an
        // auth- or certificate-class reason, the row ENDS there: a
        // credential just refused gets no second request under any name, and
        // a certificate just mismatched gets no second handshake.
        let got: (Data, HTTPURLResponse)?
        // Set when the GET's failure is a reason to ask the device nothing
        // further: a refusal is a verdict, not a flake to retry around.
        var stopAfterGet = false
        do {
            got = try await transport(device).get("/")
        } catch {
            got = nil
            switch error as? DeviceError {
            case .credentialRejected:
                // The device answered (a 401 IS an answer) and then refused.
                reachable = DoctorCheck(name: "reachable", status: .ok,
                                        detail: "the device answered before refusing the credential")
                auth = DoctorCheck(name: "auth", status: .fail,
                                   detail: "the device rejected the stored credential. Nothing else was asked of it; vigil will not send it again until `vigil device unlock \(device.id)`")
                stopAfterGet = true
            case .missingCredential:
                reachable = DoctorCheck(name: "reachable", status: .ok,
                                        detail: "the device answered at the HTTP layer")
                auth = DoctorCheck(name: "auth", status: .fail,
                                   detail: "no password is stored for this device — nothing was sent. Nothing is wrong at the device or the guard")
                stopAfterGet = true
            case .basicOverPlainHTTP:
                // Nothing was sent and nothing was rejected: a transport
                // decision, which is a warn, never a fail — and never an
                // attempt to work around by sending anyway.
                reachable = DoctorCheck(name: "reachable", status: .ok,
                                        detail: "the device answered at the HTTP layer")
                auth = DoctorCheck(name: "auth", status: .warn,
                                   detail: "the device offers Basic over plain HTTP, and vigil never sends a password in the clear — set `tls` + `tls_pin`, or use a Digest-capable account")
                // Every path this device offers crosses the same refusal, so
                // asking more of it prints the same sentence twice.
                stopAfterGet = true
            case .tlsPinMismatch(let expected, let got_):
                reachable = DoctorCheck(name: "reachable", status: .ok,
                                        detail: "a connection was made — reach is not the problem here")
                tls = DoctorCheck(name: "tls", status: .fail,
                                  detail: "served certificate no longer matches the pin. pinned \(expected), served \(got_) — a changed certificate is a possible interception: resolve it before anything else is dialled")
                // A mismatch is a security verdict, not a flake: 1.4's rule
                // ("never downgraded, never retried") applies with more force
                // to a diagnostician, which has every excuse to knock twice.
                stopAfterGet = true
            case .tlsUnpinned:
                // Only a stub can get here: the engine refuses to dial an
                // unpinned https device itself. Honest reading: the client
                // says this endpoint has no pin, config said it did — say
                // both, judge neither.
                reachable = DoctorCheck(name: "reachable", status: .unknown,
                                        detail: "not asked: the client refused the connection — it saw no pin to verify, whatever the config said")
                tls = DoctorCheck(name: "tls", status: .warn,
                                  detail: "the client reports this endpoint as unpinned — config and handshake disagree, and the handshake is the one that decides")
                stopAfterGet = true
            case .timeout:
                reachable = DoctorCheck(name: "reachable", status: .fail,
                                        detail: "timed out answering — nothing of the rest is knowable from here")
            case .unreachable:
                reachable = DoctorCheck(name: "reachable", status: .fail,
                                        detail: "no usable connection — check the host, the port, and that this device answers HTTP")
            case .http(let status):
                // A non-2xx, non-401 answer: reachable (it answered), and the
                // rest of the chain proceeds — the identity probe is a
                // different path and may still say more.
                reachable = DoctorCheck(name: "reachable", status: .ok,
                                        detail: "the device answered HTTP \(status) at /")
            case .bodyTruncated, .bodyMalformed:
                reachable = DoctorCheck(name: "reachable", status: .ok,
                                        detail: "the device answered but framed the answer wrongly — a body problem, not a reach one")
            case .bodyTooLarge:
                // The device ANSWERED — reach is proven — and then sent more
                // than vigil's budget holds. Never "unreachable": that
                // sentence sends someone to check a cable while the real
                // story is an endpoint nobody should be pulling.
                reachable = DoctorCheck(name: "reachable", status: .ok,
                                        detail: "the device sent more than the 8 MiB body budget — a huge answer at '/' is its own diagnosis; nothing of it is kept")
            case nil:
                reachable = DoctorCheck(name: "reachable", status: .fail,
                                        detail: "a failure this engine does not recognise: \(Outputless.describe(error))")
            }
        }

        if let response = got?.1 {
            reachable = DoctorCheck(name: "reachable", status: .ok,
                                    detail: "the device answered HTTP \(response.statusCode) at /")
            skew = Self.skewCheck(deviceDateHeader: Self.header("Date", in: response),
                                  now: now())
        }
        // (The BODY of "/" is never a diagnostic — the head is. Nothing below
        // reads the bytes, and a "/" body is exactly the sort of page with a
        // login form's field names on it.)

        if reachable.status == .fail {
            // Nothing beyond reachability is knowable — every later question
            // travels the same dead socket.
            admin = DoctorCheck(name: "admin_user", status: .unknown,
                                detail: "not reached: the device is not answering")
            substream = DoctorCheck(name: "substream", status: .unknown,
                                    detail: "not reached: the device is not answering")
            return DoctorRow(device: device.id, host: device.host,
                             vendor: device.vendor.rawValue,
                             checks: [reachable, auth, admin, tls, substream, skew])
        }

        if stopAfterGet {
            // The GET was refused for a credential- or certificate-class
            // reason. The row says what it says, and the doctor asks nothing
            // further of this device — no identity read, no user list, no
            // stream sweep, zero further requests.
            if admin.status == .unknown && auth.status != .unknown {
                admin = DoctorCheck(name: "admin_user", status: .unknown,
                                    detail: "not asked: the last request was refused, and a doctor must not spend a second attempt to find out")
            }
            substream = DoctorCheck(name: "substream", status: .unknown,
                                    detail: "not asked: the last request was refused")
            return DoctorRow(device: device.id, host: device.host,
                             vendor: device.vendor.rawValue,
                             checks: [reachable, auth, admin, tls, substream, skew])
        }

        // Auth: the vendor identity document, which a working credential can
        // fetch and a refused one cannot. Exhaustive over `DeviceError` with
        // no default, per the standing rule: a new failure mode must arrive
        // here as a compile error, not borrow a sentence it does not mean.
        if auth.status == .unknown {
            do {
                let info = try await probeIdentity(device)
                auth = DoctorCheck(name: "auth", status: .ok,
                                   detail: "the credential read the device's identity document (\(info.model))")
            } catch {
                auth = Self.identityFailureCheck(error, device: device)
                if case .tlsPinMismatch = error as? DeviceError {
                    // A second handshake refused on the pin: same security
                    // verdict as the first, named on the tls row.
                    tls = DoctorCheck(name: "tls", status: .fail,
                                      detail: "served certificate no longer matches the pin — see the reachable row for the first refusal; nothing was proven about the credential")
                }
            }
        }

        if auth.status == .ok {
            admin = await adminCheck(device, transport(device))
        } else {
            admin = DoctorCheck(name: "admin_user", status: .unknown,
                                detail: "not asked: auth is \(auth.status.rawValue), and reading other accounts with a credential that may not work is exactly what this doctor refuses to do")
        }

        // Streams last: they need the same credential, and after an auth
        // failure the guard has already closed the device for this run.
        substream = await substreamCheck(device)

        return DoctorRow(device: device.id, host: device.host,
                         vendor: device.vendor.rawValue,
                         checks: [reachable, auth, admin, tls, substream, skew])
    }

    // MARK: Individual checks

    /// The TLS row is a config fact first — pinned / unpinned / plain — and
    /// only a pin MISMATCH, which needs a handshake, can override it to
    /// `fail` later.
    static func tlsConfigCheck(_ device: DeviceConfig) -> DoctorCheck {
        if !device.tls {
            return DoctorCheck(name: "tls", status: .warn,
                               detail: "plain HTTP — the Digest exchange crosses an unencrypted link. Set `tls` + `tls_pin` when the device can serve https")
        }
        if device.tlsPin == nil {
            return DoctorCheck(name: "tls", status: .warn,
                               detail: "https with no `tls_pin` — vigil refuses to trust a certificate it has never verified. Re-run add with `--pin <fingerprint>` once the device is reachable to learn it")
        }
        return DoctorCheck(name: "tls", status: .ok,
                           detail: "https with a pinned certificate")
    }

    /// `clock_skew`: device time from a response's `Date` header, minus local
    /// time, in whole seconds, reported with its sign in both directions.
    ///
    /// It is in the plan because of Digest: a stale nonce and a skewed clock
    /// are hard to tell apart from the client side, and a camera 10 minutes
    /// off will be debugged as an auth bug by the next person. That is also
    /// why a skew is a `warn` and never a `fail`: the clock is wrong, yes, but
    /// every auth answer this client gives carries a fresh nonce, so vigil
    /// itself still works — the risk is the NEXT client to complain, and a
    /// fail row would read like a device to take offline.
    ///
    /// Boundary: `> 60 s` is a warn, exactly 60 is not — the plan's number,
    /// honoured as written.
    public static func skewCheck(deviceDateHeader: String?, now: Date) -> DoctorCheck {
        let name = "clock_skew"
        guard let header = deviceDateHeader, !header.isEmpty else {
            return DoctorCheck(name: name, status: .unknown,
                               detail: "the device sent no Date header — a clock we cannot read")
        }
        guard let deviceTime = Self.httpDate(header) else {
            return DoctorCheck(name: name, status: .unknown,
                               detail: "the device's Date header could not be read as an HTTP date")
        }
        let skew = Int(deviceTime.timeIntervalSince(now).rounded())
        let magnitude = abs(skew)
        let signed = skew >= 0 ? "+\(skew)" : "\(skew)"
        if magnitude > 60 {
            let direction = skew > 0 ? "ahead of" : "behind"
            return DoctorCheck(name: name, status: .warn,
                               detail: "device clock is \(signed) s (\(magnitude) s \(direction) local) — over the 60 s plan limit; a skewed clock and a stale Digest nonce look identical from here")
        }
        return DoctorCheck(name: name, status: .ok,
                           detail: "device clock is \(signed) s — within the 60 s limit")
    }

    /// An HTTP-date (`EEE, dd MMM yyyy HH:mm:ss zzz`) to a `Date`.
    ///
    /// `en_US_POSIX` + a fixed format because HTTP dates are protocol tokens,
    /// not user-facing text: a device's `Date` header means the same instant
    /// in every locale, and a `DateFormatter` inheriting the user's locale
    /// would read a camera's clock wrong on some machine's Tuesday.
    public static func httpDate(_ string: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: string)
    }

    /// The substream row: the plan's `substream present`, checked as "the
    /// first channel's stream list contains a `.sub` role".
    func substreamCheck(_ device: DeviceConfig) async -> DoctorCheck {
        do {
            let streams = try await firstChannelStreams(device)
            if streams.isEmpty {
                return DoctorCheck(name: "substream", status: .warn,
                                   detail: "the device listed no streams for its first channel — nothing to pick a sub from")
            }
            if streams.contains(where: { $0.role == .sub }) {
                let sub = streams.first(where: { $0.role == .sub })!
                return DoctorCheck(name: "substream", status: .ok,
                                   detail: "channel 1's sub is \(sub.width)x\(sub.height) \(sub.codec)")
            }
            let roles = Set(streams.map { $0.role.rawValue }).sorted().joined(separator: ", ")
            return DoctorCheck(name: "substream", status: .warn,
                               detail: "channel 1 offers only: \(roles) — no sub. The viewer falls back to the main stream and every wall of these pays its full bitrate")
        } catch {
            // A stream read that failed is not a missing sub — it is an
            // unasked question, same as everywhere else.
            return DoctorCheck(name: "substream", status: .unknown,
                               detail: "streams could not be read: \(Outputless.describe(error))")
        }
    }

    /// The identity-probe failure, named. The inner switch is exhaustive
    /// over `DeviceError` with NO default, on purpose: when the client grows
    /// a new failure mode, this file breaks at compile time rather than
    /// letting it silently borrow a sentence it does not mean. The standing
    /// distinction is plan-level: only a credential REFUSAL fails the auth
    /// row. Every other failure means the identity document could not be
    /// read, which leaves the credential unproven — a warn with the cause
    /// named, never a fail that reads like a bad password.
    static func identityFailureCheck(_ error: Error, device: DeviceConfig) -> DoctorCheck {
        let name = "auth"
        if let deviceError = error as? DeviceError {
            switch deviceError {
            case .credentialRejected:
                return DoctorCheck(name: name, status: .fail,
                                   detail: "the device rejected the stored credential. Nothing else is asked of it; `vigil device unlock \(device.id)` is the only way to try again")
            case .missingCredential:
                return DoctorCheck(name: name, status: .fail,
                                   detail: "no password is stored for this device — nothing was sent")
            case .basicOverPlainHTTP:
                return DoctorCheck(name: name, status: .warn,
                                   detail: "the device offers Basic over plain HTTP, which vigil never answers — the credential was never sent, so it is not disproven")
            case .tlsPinMismatch:
                return DoctorCheck(name: name, status: .unknown,
                                   detail: "not proven: the connection was refused on the certificate before any credential was offered")
            case .tlsUnpinned:
                return DoctorCheck(name: name, status: .unknown,
                                   detail: "not proven: the client refused to connect without a pin, so no credential was ever offered")
            case .timeout:
                return DoctorCheck(name: name, status: .warn,
                                   detail: "the identity read timed out — the credential was not proven either way")
            case .unreachable:
                return DoctorCheck(name: name, status: .warn,
                                   detail: "the identity read found no usable connection, though / answered — a device that serves one path and not another is a device question, not a credential one")
            case .http(let status):
                return DoctorCheck(name: name, status: .warn,
                                   detail: "the device answered HTTP \(status) instead of its identity document — the credential was not proven either way")
            case .bodyTruncated, .bodyMalformed:
                // The device answered — the reach and the challenge round are
                // done — and then produced a body that cannot be used. That
                // is a broken answer, not a refused credential.
                return DoctorCheck(name: name, status: .warn,
                                   detail: "the identity document came back broken (\(Outputless.describe(deviceError))) — the credential was not proven either way")
            case .bodyTooLarge:
                // Same family: an oversized answer, not a credential event.
                // The row says what happened — the device sent more than
                // 8 MiB — and never borrows the word "unreachable".
                return DoctorCheck(name: name, status: .warn,
                                   detail: "the identity document exceeded the 8 MiB body budget — a credential cannot be judged from a body nobody received")
            }
        }
        let mapped = Outputless.describe(error)
        return DoctorCheck(name: name, status: .warn,
                           detail: "the identity document could not be read: \(mapped) — not a device failure this engine knows, and an unknown failure never blames the credential")
    }

    /// One header from a response, case-insensitively — `Date` vs `date` is a
    /// device's spelling, not ours.
    public static func header(_ name: String, in response: HTTPURLResponse) -> String? {
        for (key, value) in response.allHeaderFields {
            if let key = key as? String, key.caseInsensitiveCompare(name) == .orderedSame,
               let value = value as? String {
                return value
            }
        }
        return nil
    }
}

/// Error description with nothing but its own words: `LocalizedError` first,
/// the description flattened to one line. Kept private to this file's purpose
/// (row details) — the CLI's own sanitiser is 1.9's `Output.sanitised`, which
/// this target must not import (Output lives in the executable).
enum Outputless {
    static func describe(_ error: Error) -> String {
        let described = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        return described
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
