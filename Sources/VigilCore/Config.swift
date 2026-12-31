import Foundation
import TOML

/// Errors raised while loading, validating or saving a config.
///
/// No case ever carries a secret: the config holds usernames and Keychain
/// references, never passwords, and errors name fields, never values.
public enum ConfigError: Error, Equatable, Sendable {
    /// A device id that violates `^[a-z0-9][a-z0-9-]{0,31}$`.
    case invalidDeviceId(String)
    /// A device id used by two devices.
    case duplicateDeviceId(String)
    /// The TOML document could not be parsed or did not match the schema.
    case decodeFailed(String)
    /// A device table carried a plaintext-credential key (`password`,
    /// `passwd`, `secret`). The config format has no place for a
    /// password: one that appears there is IGNORED at best and plaintext
    /// on disk at worst, so it is a hard error. `key` is the offending
    /// key name — the value is never carried, never printed.
    case plaintextCredentialKey(deviceId: String?, key: String)
    /// The config directory could not be created or written.
    case writeFailed(String)
    /// A device table's `tls_pin` can never match a served fingerprint.
    /// A typo'd pin that decodes anyway fails the blind compare at request
    /// time, and the remediation then names the SERVED value — so one
    /// mistyped character would tell the operator to overwrite a correct
    /// pin with an impostor's. It is therefore refused at load, in the
    /// same 64-hex form the `add` path already checks.
    case invalidTlsPin(deviceId: String)
    /// The config file carries a key vigil does not know. A keyed decoder
    /// reads only declared keys, so a misspelled one (`rtsp_prot` for
    /// `rtsp_port`) silently kept the default: the device was dialed at
    /// the wrong port forever with no output saying a key was skipped.
    /// `deviceId` is the device table the key sits in, nil at the top level.
    case unknownConfigKey(key: String, deviceId: String?)
    /// A device table's `max_channels` outside 1...256. A zero decoded
    /// clean and read as "this recorder has no channels" at exit 0 — a
    /// false empty recorder that invites a delete-and-re-add, which
    /// additionally wipes the device's lockout budget.
    case maxChannelsOutOfRange(deviceId: String)
    /// A device table's `http_port` or `rtsp_port` outside 1...65535
    /// (`http_port` may also carry the 0 that means "no HTTP API"). A
    /// port no socket can ever open decoded clean and first failed at
    /// request time as a device fault naming host and port — operators
    /// debugged healthy cameras instead of the typo in their own file.
    case portOutOfRange(deviceId: String, field: String)
}

extension ConfigError: LocalizedError {
    /// Actionable copy for the one case an operator must act on by hand.
    /// The other cases kept the system default before this extension and
    /// keep it now (`nil`): only the plaintext-key message was verified
    /// end-to-end, so only it is written here.
    public var errorDescription: String? {
        switch self {
        case .plaintextCredentialKey(let deviceId, let key):
            let who = deviceId.map { "device '\($0)'" } ?? "a device"
            return "\(who) has \(key) in the config file — a password there is ignored by vigil and readable by anyone with the file. Remove that line and store the secret in the Keychain instead (service io.github.pom11.vigil, account = the device id)."
        case .invalidTlsPin(let deviceId):
            return "device '\(deviceId)' has a tls_pin that is not a SHA-256 fingerprint — it must be 64 hex characters, the form the device prints (spaces, colons, dots and dashes between the pairs are fine). Correct the value yourself; never copy a served fingerprint into the file without checking it against the device out of band. To see what a device serves, remove the tls_pin line and run any command against the device."
        case .unknownConfigKey(let key, let deviceId):
            let who = deviceId.map { "device '\($0)'" } ?? "vigil.toml"
            return "\(who) has the key '\(key)', which vigil does not know — it would be silently ignored and the default used. Fix the spelling or remove the line; `vigil device ls` shows what is actually configured."
        case .maxChannelsOutOfRange(let deviceId):
            return "device '\(deviceId)' has a max_channels outside 1...256 — a recorder has at least one channel, and 0 would make it read as an empty one. Correct the number in vigil.toml; the device itself was not touched."
        case .portOutOfRange(let deviceId, let field):
            return "device '\(deviceId)' has a \(field) outside 1...65535 — no socket can ever open against it. Correct the number in vigil.toml; `http_port = 0` is the way to say 'no HTTP API'."
        default:
            return nil
        }
    }
}

/// The vendor family of a device. Serialized as the lowercase enum name
/// (`vendor = "hikvision"`).
public enum Vendor: String, Codable, Sendable {
    case hikvision
    case axis
}

/// One `[device]` table in `vigil.toml`.
///
/// TOML keys are snake_case (`http_port`, `tls_pin`, `max_channels`).
/// `httpPort` absent or `0` means the device has no HTTP API (RTSP only).
/// `rtspPort` defaults to 554 and `maxChannels` to 16 when the key is absent.
public struct DeviceConfig: Codable, Sendable, Equatable {
    public var id: String
    public var vendor: Vendor
    public var host: String
    public var httpPort: Int?
    public var rtspPort: Int
    public var tls: Bool
    public var username: String
    public var tlsPin: String?
    public var name: String?
    public var maxChannels: Int

    // Key mapping lives with the coders: the symmetric
    // .convertToSnakeCase / .convertFromSnakeCase strategies in
    // VigilConfig.load/save rewrite the Swift property name
    // (`httpPort` -> `http_port`; measured in a probe against
    // swift-toml 2.3.1). A rawValue-based CodingKeys mapping collides
    // with the strategy in the encode direction (measured: the keys
    // vanished from the output entirely), so these keys stay plain
    // Swift property names.
    private enum CodingKeys: String, CodingKey {
        case id, vendor, host, httpPort, rtspPort, tls, username, tlsPin, name, maxChannels
        // Never encoded, never read as a value: listed ONLY so presence
        // can be detected and rejected. A plaintext credential in the
        // config file is inert (this coder ignores it) AND readable by
        // anyone with the file, so it is refused, not honoured.
        // No underscores: .convertFromSnakeCase cannot distort them.
        case password, passwd, secret
    }

    /// The forbidden keys in stable order, so the reported key is the
    /// first one a file carries rather than a dictionary's guess.
    private static let forbiddenCredentialKeys: [CodingKeys] = [.password, .passwd, .secret]

    public init(
        id: String,
        vendor: Vendor,
        host: String,
        httpPort: Int? = nil,
        rtspPort: Int = 554,
        tls: Bool = false,
        username: String,
        tlsPin: String? = nil,
        name: String? = nil,
        maxChannels: Int = 16
    ) {
        self.id = id
        self.vendor = vendor
        self.host = host
        self.httpPort = httpPort
        self.rtspPort = rtspPort
        self.tls = tls
        self.username = username
        self.tlsPin = tlsPin
        self.name = name
        self.maxChannels = maxChannels
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try DeviceConfig.rejectPlaintextCredentialKey(in: c)
        self.id = try c.decode(String.self, forKey: .id)
        self.vendor = try c.decode(Vendor.self, forKey: .vendor)
        self.host = try c.decode(String.self, forKey: .host)
        // `http_port = 0` and an absent key both mean "no HTTP API".
        let http = try c.decodeIfPresent(Int.self, forKey: .httpPort)
        self.httpPort = (http == 0) ? nil : http
        self.rtspPort = try c.decodeIfPresent(Int.self, forKey: .rtspPort) ?? 554
        // 2.2: the range the `add` path already checks, applied to the
        // file too — a port no socket can open must die at load, naming
        // the field, not weeks later as a device fault at request time.
        // `http_port = 0` keeps its meaning: absent-or-zero, no HTTP API.
        if let http = self.httpPort, !(1...65535).contains(http) {
            throw ConfigError.portOutOfRange(deviceId: self.id, field: "http_port")
        }
        guard (1...65535).contains(self.rtspPort) else {
            throw ConfigError.portOutOfRange(deviceId: self.id, field: "rtsp_port")
        }
        self.tls = try c.decodeIfPresent(Bool.self, forKey: .tls) ?? false
        self.username = try c.decode(String.self, forKey: .username)
        self.tlsPin = try c.decodeIfPresent(String.self, forKey: .tlsPin)
        // 2.3: the same 64-hex check the `add` path applies. A pin that
        // can never match decodes as a wrong-answer today: the request-time
        // failure then names the SERVED value as the fix, so a typo'd pin
        // instructs the operator to adopt an impostor's fingerprint.
        if let pin = self.tlsPin {
            let normalized = TLSPin.normalized(pin)
            guard normalized.count == 64, normalized.allSatisfy({ $0.isHexDigit }) else {
                throw ConfigError.invalidTlsPin(deviceId: self.id)
            }
        }
        self.name = try c.decodeIfPresent(String.self, forKey: .name)
        self.maxChannels = try c.decodeIfPresent(Int.self, forKey: .maxChannels) ?? 16
        // 2.4: a channel count has a floor of one and a top that only a
        // typed mistake passes. 0 especially must not decode: it reads as
        // "this recorder has no channels", a wrong answer that invites a
        // delete-and-re-add and wipes the device's lockout budget with it.
        guard (1...256).contains(self.maxChannels) else {
            throw ConfigError.maxChannelsOutOfRange(deviceId: self.id)
        }
        try Config.validate(deviceId: self.id)
    }

    /// Refuse a device table that carries a plaintext-credential key.
    ///
    /// FIRST thing `init(from:)` does, ahead of the required-key decodes:
    /// an operator who wrote a password into the file must hear about the
    /// password, not about the first missing field. Reports the KEY and
    /// never the value — the value is exactly what must not be echoed
    /// into logs, terminals or bug reports.
    private static func rejectPlaintextCredentialKey(
        in c: KeyedDecodingContainer<CodingKeys>) throws {
        for key in forbiddenCredentialKeys where c.contains(key) {
            // The id may itself be absent or malformed; a nil id here is
            // honest, and the follow-up decode reports that separately.
            let deviceId = (try? c.decode(String.self, forKey: .id)) ?? nil
            throw ConfigError.plaintextCredentialKey(deviceId: deviceId,
                                                     key: key.stringValue)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(vendor, forKey: .vendor)
        try c.encode(host, forKey: .host)
        // Absent stays absent (never written as 0); defaults are written
        // explicitly so the file is self-describing.
        try c.encodeIfPresent(httpPort, forKey: .httpPort)
        try c.encode(rtspPort, forKey: .rtspPort)
        try c.encode(tls, forKey: .tls)
        try c.encode(username, forKey: .username)
        try c.encodeIfPresent(tlsPin, forKey: .tlsPin)
        try c.encodeIfPresent(name, forKey: .name)
        try c.encode(maxChannels, forKey: .maxChannels)
    }
}

/// The parsed `vigil.toml`: the device list.
///
/// Layouts are separate documents (`layouts/<name>.toml` next to the config);
/// a layout references devices by id, so it needs no part of this type.
public struct VigilConfig: Codable, Sendable, Equatable {
    public var devices: [DeviceConfig]

    public init(devices: [DeviceConfig] = []) {
        self.devices = devices
    }

    private enum CodingKeys: String, CodingKey {
        // Plain Swift name: the config file uses a single table per device,
        // no renaming needed, and the strategies must not touch it.
        case devices
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.devices = try c.decodeIfPresent([DeviceConfig].self, forKey: .devices) ?? []
        try Config.validate(devices: self.devices)
    }

    /// `~/Library/Application Support/vigil/vigil.toml`,
    /// overridable with `VIGIL_CONFIG`.
    public static var defaultURL: URL {
        if let custom = ProcessInfo.processInfo.environment["VIGIL_CONFIG"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("vigil/vigil.toml")
    }

    /// Parses the TOML at `url` and validates every device id.
    public static func load(from url: URL) throws -> VigilConfig {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ConfigError.decodeFailed("cannot read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        // The TOML decoder is a class used per call, never shared.
        // `init(from:)` errors (invalidDeviceId, duplicateDeviceId) are
        // documented to propagate out of decode, so re-throw ours as-is.
        let decoder = TOMLDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        // 2.5 ahead of the typed decode: a keyed container reads only the
        // keys it declares, so a misspelled one is SKIPPED, silently, and
        // the default applies. One cheap raw pass compares the file's own
        // spellings against what vigil declares; anything else is named
        // and refused before a single value is honoured.
        try Config.rejectUnknownKeys(in: data)
        do {
            return try decoder.decode(VigilConfig.self, from: data)
        } catch let e as ConfigError {
            throw e
        } catch {
            throw ConfigError.decodeFailed(error.localizedDescription)
        }
    }

    /// Validates, encodes as TOML and writes atomically, creating the
    /// parent directory. Passwords are never part of this file: credentials
    /// live in the Keychain, referenced by device id.
    public func save(to url: URL) throws {
        try Config.validate(devices: devices)
        let encoder = TOMLEncoder()
        // Mirror of the decoder's .convertFromSnakeCase: without the pair,
        // Swift names would be written verbatim (`httpPort`, measured in a
        // probe against swift-toml 2.3.1) and snake_case files would
        // silently decode to defaults.
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let data: Data
        do {
            data = try encoder.encode(self)
        } catch {
            throw ConfigError.writeFailed(error.localizedDescription)
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            throw ConfigError.writeFailed(error.localizedDescription)
        }
    }
}

/// Config-level validation helpers, namespaced so they read as
/// `Config.validate(...)` at the call sites above.
enum Config {
    /// The device-id pattern from the plan: `^[a-z0-9][a-z0-9-]{0,31}$`.
    static let deviceIdPattern = "^[a-z0-9][a-z0-9-]{0,31}$"

    /// Device-table keys vigil knows, spelled as a file may write them:
    /// the snake_case file form, and the camelCase form that
    /// `.convertFromSnakeCase` passes through untouched (measured: it
    /// decodes today, so refusing it now would break a working file).
    /// The three credential keys are listed because their OWN check —
    /// plaintextCredentialKey, with the password-shaped message — is the
    /// one that must report them; this gate stays silent on them.
    static let knownDeviceKeys: Set<String> = [
        "id", "vendor", "host", "username", "tls", "name",
        "http_port", "rtsp_port", "tls_pin", "max_channels",
        "httpPort", "rtspPort", "tlsPin", "maxChannels",
        "password", "passwd", "secret",
    ]

    /// Reject keys vigil does not know, before the typed decoder — which
    /// reads only declared keys and would skip anything else without a
    /// word — gets to honour the rest of the file. Sorted key order keeps
    /// the reported key stable for a hand-written file.
    static func rejectUnknownKeys(in data: Data) throws {
        // Raw pass, identity key strategy: these are the file's own
        // spellings being compared. A document this cannot even read is
        // the typed decoder's problem to report, not this gate's.
        let doc: [String: TOMLValue]
        do {
            doc = try TOMLDecoder().decode([String: TOMLValue].self, from: data)
        } catch {
            return
        }
        if let stray = doc.keys.sorted().first(where: { $0 != "devices" }) {
            throw ConfigError.unknownConfigKey(key: stray, deviceId: nil)
        }
        guard case .array(let tables)? = doc["devices"] else { return }
        for table in tables {
            guard case .table(let keys) = table else { continue }  // malformed entries: the typed decode reports
            var deviceId: String?
            if case .string(let id)? = keys["id"] { deviceId = id }
            if let stray = keys.keys.sorted().first(where: { !knownDeviceKeys.contains($0) }) {
                throw ConfigError.unknownConfigKey(key: stray, deviceId: deviceId)
            }
        }
    }

    static func validate(deviceId id: String) throws {
        guard id.range(of: deviceIdPattern, options: .regularExpression) != nil else {
            throw ConfigError.invalidDeviceId(id)
        }
    }

    static func validate(devices: [DeviceConfig]) throws {
        var seen = Set<String>()
        for d in devices {
            try validate(deviceId: d.id)
            if !seen.insert(d.id).inserted {
                throw ConfigError.duplicateDeviceId(d.id)
            }
        }
    }
}
