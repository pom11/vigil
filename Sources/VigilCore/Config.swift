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
