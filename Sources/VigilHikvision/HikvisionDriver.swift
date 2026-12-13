import Foundation
import VigilCore
import VigilStream

// The Hikvision ISAPI driver: it reads the three documents Task 1.5 parses and
// answers the shared `DeviceDriver` contract. Everything device-facing goes
// through the injected `DeviceHTTPClient`, which owns the credential, the
// timeout and the lockout guard — so this file never sees a password, never
// opens a socket, and has no retry path of its own to get wrong.

// MARK: - Endpoints

/// Every ISAPI path this driver reads, in one place.
///
/// The paths are deliberately NOT shared with the tests: a test that routes a
/// path the driver never asks for fails, which is what keeps a typo in one of
/// these strings from becoming a silent 404 in the field.
enum ISAPI {
    static let deviceInfo = "/ISAPI/System/deviceInfo"
    static let streamingChannels = "/ISAPI/Streaming/channels"
    static let inputProxyChannels = "/ISAPI/ContentInput/inputProxyChannels"
    static let inputProxyChannelsStatus = "/ISAPI/ContentInput/inputProxyChannelsStatus"

    /// The snapshot endpoint is addressed by stream id, not channel number.
    static func picture(streamID: String) -> String {
        "/ISAPI/Streaming/channels/\(streamID)/picture"
    }
}

// MARK: - Errors

/// What can go wrong in this driver that a device response cannot explain.
///
/// Payloads are identifiers only (a channel number, a stream id) — never a
/// credential, a challenge string or a response body, in line with
/// `DeviceError`.
public enum HikvisionDriverError: Error, Equatable, Sendable {
    /// `snapshot(channel:profile:)` was called with no profile and this
    /// channel reports no main stream, so there is no id to address.
    ///
    /// The alternative — asking for `<channel>01` anyway — is the one thing
    /// this driver may not do: NVR stream numbering differs by model and
    /// firmware, so a computed id is a guess about someone's camera.
    case noMainStream(channel: Int)
    /// A `StreamProfile` whose id is not an ISAPI stream id was handed to this
    /// driver — the shape of a bug where two drivers share a decoded profile.
    /// Refusing is better than building a picture URL out of another vendor's
    /// identifier.
    case unexpectedStreamID(id: String)
}

extension HikvisionDriverError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .noMainStream(let channel):
            return "channel \(channel) reports no main stream; a snapshot needs a stream id from the device"
        case .unexpectedStreamID:
            return "stream profile is not an ISAPI stream id"
        }
    }
}

// MARK: - The channel source (Task 1.6b's seam)

/// Where a Hikvision driver gets its channels and their stream profiles.
///
/// This is the one seam a second channel path plugs into.
/// `ISAPIChannelSource` reads the HTTP API and is installed by default.
/// `RTSPChannelSource` (1.6c) discovers channels by authenticated RTSP
/// DESCRIBE instead, which is what a device with no HTTP API leaves available —
/// the HTTP source can only ever answer `unreachable` to it — and
/// `HikvisionDriver.make` installs it for exactly that config, with no further
/// change to the driver's callers.
///
/// Implementations keep the two rules the contract exists for: an offline
/// input is reported, flagged, never dropped, and a stream id comes from the
/// device rather than from arithmetic.
public protocol HikChannelSource: Sendable {
    func channels() async throws -> [Channel]
    func streams(for channel: Channel) async throws -> [StreamProfile]
}

// MARK: - The decision

/// Which shape the device turned out to be — and which signal said so, because
/// "how did it decide" is the first question when a device maps wrong.
enum HikDeviceKind: Equatable, Sendable {
    /// `deviceType` contained `NVR`.
    case nvrByDeviceType
    /// `deviceType` did not, but the InputProxy endpoint answered 200 — an NVR
    /// whose firmware labels it as something else.
    case nvrByInputProxy
    /// Neither signal: no `NVR` in `deviceType`, no InputProxy answer.
    case camera
}

/// The channel list plus the signal that produced it, computed in one pass.
///
/// One pass matters: deciding and then re-reading the InputProxy document
/// would ask the device the same question twice, and this client's
/// plain-then-answer shape makes every GET a 401 exchange plus a request.
struct HikDeviceLayout {
    var kind: HikDeviceKind
    var channels: [Channel]
}

// MARK: - ISAPI channel source

/// The HTTP-API source: channels from `/ISAPI/ContentInput/inputProxyChannels`
/// (NVR) or the single channel of a camera, stream profiles from
/// `/ISAPI/Streaming/channels`.
public struct ISAPIChannelSource: HikChannelSource {
    private let client: DeviceHTTPClient

    public init(client: DeviceHTTPClient) {
        self.client = client
    }

    // MARK: Channels

    public func channels() async throws -> [Channel] {
        try await layout().channels
    }

    /// Read `deviceInfo` once, decide camera or NVR, and return the channel
    /// list that decision implies.
    func layout() async throws -> HikDeviceLayout {
        let info = try ISAPIParse.deviceInfo(try await get(ISAPI.deviceInfo))

        // Signal 1: the device says so. `contains` because firmware prints
        // `NVR`, `DeepinMind-NVR` and friends, not a bare token.
        if info.deviceType.contains("NVR") {
            return HikDeviceLayout(kind: .nvrByDeviceType,
                                   channels: try await nvrChannels(alreadyRead: nil))
        }

        // Signal 2: the endpoint exists. A camera answers 404 here, which is a
        // normal answer and not a failure — but ONLY a 404. A timeout, an
        // unreachable host or a rejected credential propagates untouched: this
        // is the one place a device's silence could be mistaken for "not an
        // NVR", and nothing here may route around Task 1.4's guard.
        do {
            let prefetched = try await get(ISAPI.inputProxyChannels)
            return HikDeviceLayout(kind: .nvrByInputProxy,
                                   channels: try await nvrChannels(alreadyRead: prefetched))
        } catch DeviceError.http(404) {
            // A camera has one input and it is the device itself: there is no
            // per-input status document to consult, so nothing may be
            // reported offline — the device answering at all is the only
            // signal there is, and the name to show is the device's own.
            return HikDeviceLayout(kind: .camera, channels: [
                Channel(number: 1, name: info.deviceName, online: true)
            ])
        }
    }

    /// The NVR list: every input the device configures, plus the device's own
    /// up/down verdict for each.
    ///
    /// No single input is fetched, so no single input can fail this call: the
    /// list arrives as one document, and the worst answer to the status
    /// question is "nobody said", which is reported as offline rather than as
    /// an error.
    private func nvrChannels(alreadyRead: Data?) async throws -> [Channel] {
        let channels: Data
        if let alreadyRead {
            channels = alreadyRead
        } else {
            channels = try await get(ISAPI.inputProxyChannels)
        }
        let status = try await statusOrNil(ISAPI.inputProxyChannelsStatus)
        do {
            return try ISAPIParse.inputChannels(channels, status: status)
                .map { Channel(number: $0.id, name: $0.name, online: $0.online) }
        } catch ISAPIParseError.countMismatch where status != nil {
            // A status document that does not line up with the channel
            // document (1.5 reports the mismatch rather than guessing) is
            // treated as no status document at all. The channel list is the
            // thing a wall grid needs, so it still comes back — and every
            // channel on it reads offline, because unknown is never "online".
            return try ISAPIParse.inputChannels(channels, status: nil)
                .map { Channel(number: $0.id, name: $0.name, online: false) }
        }
    }

    // MARK: Streams

    public func streams(for channel: Channel) async throws -> [StreamProfile] {
        let parsed = try ISAPIParse.streamingChannels(try await get(ISAPI.streamingChannels))
        return parsed.compactMap { stream in
            // A stream the device has switched off is not a stream a caller
            // can select, and 1.5 records such a slot as a zeroed placeholder
            // — it would reach a grid as a 0x0 profile.
            guard stream.enabled, Self.channelNumber(ofStreamID: stream.id) == channel.number else {
                return nil
            }
            return StreamProfile(
                id: String(stream.id),
                role: Self.role(ofStreamID: stream.id),
                codec: stream.codec,
                width: stream.width,
                height: stream.height,
                fps: stream.maxFrameRate
            )
        }
    }

    // MARK: - Numbering

    /// Which channel a stream id belongs to: the plan's `id / 100`.
    ///
    /// Ids below 100 belong to channel 1, which is that rule read honestly for
    /// a single-lens camera: such a camera IS channel 1, and its legacy
    /// firmware numbers the streams `1`, `2`, `3` rather than `101`, `102`,
    /// `103` — Task 1.5's own camera fixture carries that legacy third stream
    /// as `<id>3</id>`. Applying `id / 100` literally to it would drop a stream
    /// the device reported, which is the same mistake as dropping an offline
    /// channel. An NVR never numbers an input channel that way, so the special
    /// case cannot misroute one.
    static func channelNumber(ofStreamID id: Int) -> Int {
        id >= 100 ? id / 100 : 1
    }

    /// The role a stream id fills on its channel, from the last digit.
    ///
    /// Anything that is neither 1 nor 2 is `.third`: the shared contract has
    /// three roles, and a fourth would be a vendor detail leaking into it. The
    /// id itself stays exact and is what the RTSP path is built from, so a
    /// device that numbers unusually loses a label, nothing more.
    static func role(ofStreamID id: Int) -> StreamRole {
        switch id % 100 {
        case 1: .main
        case 2: .sub
        default: .third
        }
    }

    // MARK: - Fetch

    private func get(_ path: String) async throws -> Data {
        try await client.get(path).0
    }

    /// The status document, or nil when the device answers 404 — a device
    /// without the endpoint, not a device that is broken.
    ///
    /// Any other failure propagates. Swallowing a timeout or a rejected
    /// credential here would turn "we could not ask" into "every camera is
    /// down", which is a false statement about someone's site.
    private func statusOrNil(_ path: String) async throws -> Data? {
        do {
            return try await get(path)
        } catch DeviceError.http(404) {
            return nil
        }
    }
}

// MARK: - The driver

/// The Hikvision `DeviceDriver`.
///
/// Holds a `DeviceConfig` for addressing (host, TLS, the RTSP port) and, on the
/// HTTP path, the `DeviceHTTPClient` every device request goes through.
/// Channels arrive through a `HikChannelSource`, so a second channel path can
/// replace them wholesale.
public struct HikvisionDriver: DeviceDriver {
    private let device: DeviceConfig
    /// nil on the RTSP-only path, where there is no HTTP API to ask. Every use
    /// is a read of an ISAPI document, so the guard sits in one place per
    /// member rather than scattered through the shaping code.
    private let http: DeviceHTTPClient?
    private let channelSource: any HikChannelSource

    /// The HTTP-API driver: reads the device's ISAPI endpoints.
    public init(device: DeviceConfig, client: DeviceHTTPClient) {
        self.init(device: device, client: client,
                  source: ISAPIChannelSource(client: client))
    }

    /// The injection point Task 1.6b uses: the same driver, a different source
    /// of channels and stream profiles, and no HTTP client to reach for.
    public init(device: DeviceConfig, source: any HikChannelSource) {
        self.init(device: device, client: nil, source: source)
    }

    private init(device: DeviceConfig, client: DeviceHTTPClient?,
                 source: any HikChannelSource) {
        self.device = device
        self.http = client
        self.channelSource = source
    }

    /// The device's five identity fields, read from its own `deviceInfo`.
    ///
    /// All five or nothing: 1.5's parser throws on a missing field rather than
    /// hand back a partly-filled document, so an empty `serial` here always
    /// means a device that was not asked correctly — never a device that
    /// answered with a hole in it.
    public func probe() async throws -> DeviceInfo {
        let info = try ISAPIParse.deviceInfo(try await client().get(ISAPI.deviceInfo).0)
        return DeviceInfo(
            vendor: device.vendor,
            model: info.model,
            serial: info.serialNumber,
            firmware: info.firmwareVersion,
            name: info.deviceName
        )
    }

    /// Every input, offline ones included, in the device's own order.
    public func channels() async throws -> [Channel] {
        try await channelSource.channels()
    }

    /// The streams one channel offers, with the ids the device uses.
    public func streams(for channel: Channel) async throws -> [StreamProfile] {
        try await channelSource.streams(for: channel)
    }

    /// One JPEG, addressed by a stream id the device itself reported.
    ///
    /// With no profile, this channel's main stream is looked up rather than
    /// computed, and a channel with no main stream is an error rather than a
    /// guess.
    public func snapshot(channel: Channel, profile: StreamProfile?) async throws -> Data {
        let streamID: String
        if let profile {
            guard Self.isISAPIStreamID(profile.id) else {
                throw HikvisionDriverError.unexpectedStreamID(id: profile.id)
            }
            streamID = profile.id
        } else {
            guard let main = try await streams(for: channel)
                .first(where: { $0.role == .main }) else {
                throw HikvisionDriverError.noMainStream(channel: channel.number)
            }
            streamID = main.id
        }
        return try await client().get(ISAPI.picture(streamID: streamID)).0
    }

    /// `rtsp(s)://<host>:<rtspPort>/Streaming/Channels/<id>` — no credentials.
    public func rtspURL(for profile: StreamProfile) -> URL {
        Self.rtspURL(tls: device.tls, host: device.host,
                     port: device.rtspPort, streamID: profile.id)
    }

    // MARK: - Shaping

    /// The RTSP URL, as a pure function of addressing plus one device-read id,
    /// so the no-credentials property is testable without a device.
    ///
    /// `user` and `password` are never set on these components: they are the
    /// two fields that turn a URL into a leaked credential, and the only
    /// reason anyone would reach for them here.
    static func rtspURL(tls: Bool, host: String, port: Int, streamID: String) -> URL {
        let scheme = tls ? "rtsps" : "rtsp"
        if let url = compose(scheme: scheme, host: host, port: port, streamID: streamID) {
            return url
        }
        // A host `URLComponents` rejects outright — one with a space or a
        // slash in it — is not a host, and the HTTP client refuses the same
        // string before it opens a socket. The protocol's return type is
        // non-optional, so the least dishonest answer is the same address with
        // the illegal characters escaped: still the device someone configured,
        // still no credential, and it fails at connect time with a real error
        // instead of crashing a status bar.
        let escaped = host.addingPercentEncoding(withAllowedCharacters: hostSafeCharacters) ?? ""
        return compose(scheme: scheme, host: escaped, port: port, streamID: streamID)
            // Only a string percent-encoding cannot represent at all (an
            // unpaired surrogate) arrives here. `.invalid` is the reserved
            // never-resolves TLD (RFC 6761), so the fallback is a host
            // guaranteed to mean nowhere, and the literal is statically
            // valid — that unwrap cannot fire.
            ?? URL(string: "rtsp://vigil.invalid")!
    }

    private static func compose(scheme: String, host: String, port: Int,
                                streamID: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        // Set, never concatenated: URLComponents escapes what needs escaping,
        // and a digits-only stream id stays byte for byte readable.
        components.path = "/Streaming/Channels/" + streamID
        return components.url
    }

    /// Characters legal in a hostname once everything else is escaped
    /// (RFC 3986 unreserved).
    private static var hostSafeCharacters: CharacterSet {
        CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    }

    /// An ISAPI stream id is digits, and only digits.
    static func isISAPIStreamID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }
    }

    /// The HTTP client, when this driver has one.
    ///
    /// A source-injected driver deliberately has none: a device with no HTTP
    /// API must fail here, with the error the client itself uses for a device
    /// that has no HTTP port, rather than reach a socket it was never given.
    private func client() throws -> DeviceHTTPClient {
        guard let http else { throw DeviceError.unreachable }
        return http
    }
}

// MARK: - Vendor-blind entry point

/// Build the driver for a Hikvision device.
///
/// Returns `DeviceDriver`, never `HikvisionDriver`: Task 1.9 holds one
/// protocol value and never names a vendor type, which is what lets the same
/// command drive an Axis device.
///
/// This is the Hikvision half of the plan's `makeDriver`. It cannot live in
/// VigilCore — a cross-vendor factory there would have to import the vendor
/// targets, and the vendor targets are what import VigilCore. The executable,
/// which is allowed to know both, owns the one `switch device.vendor`.
public func makeDriver(_ device: DeviceConfig, client: DeviceHTTPClient) -> DeviceDriver {
    HikvisionDriver(device: device, client: client)
}

// MARK: - The RTSP-only branch (Task 1.6c)

extension HikvisionDriver {
    /// Whether a config says this device has no HTTP API at all.
    ///
    /// `httpPort == 0` is already folded into nil by `DeviceConfig`'s decoder,
    /// so a parsed `vigil.toml` needs only the nil half; the `== 0` half is for
    /// a config built in code, which can carry either. Both mean the same
    /// thing to a socket: there is no port to dial.
    ///
    /// This is the ONE place the fact is decided, and it is where 1.9 reads it
    /// too. The plan wanted `probe` to report `api = "rtsp-only"`, and this
    /// predicate answers that without a field on `DeviceInfo` — a settled
    /// five-field contract whose every addition costs each vendor driver a
    /// rework, for a fact that is config, not something the device said.
    static func isRTSPOnly(_ device: DeviceConfig) -> Bool {
        device.httpPort == nil || device.httpPort == 0
    }

    /// The driver a config calls for, whichever way the device addresses.
    ///
    /// The RTSP-only branch installs the swept source and NO HTTP client, so
    /// the members an RTSP sweep cannot answer — `probe()`, `snapshot(...)` —
    /// fail in `client()` with `DeviceError.unreachable`. That is the point of
    /// building no client rather than a client pointed at nothing: there is no
    /// code path left that could half-answer as if the HTTP API existed.
    static func make(_ device: DeviceConfig, secrets: any SecretStore,
                     guard lockout: LockoutGuard, rtsp probe: RTSPProbe)
        -> HikvisionDriver {
        if isRTSPOnly(device) {
            return HikvisionDriver(
                device: device,
                source: RTSPChannelSource(device: device, secrets: secrets,
                                          guard: lockout, probe: probe))
        }
        return HikvisionDriver(
            device: device,
            client: DeviceHTTPClient(device: device, secrets: secrets, guard: lockout))
    }
}

/// Build the driver for a Hikvision device, whichever way it addresses.
///
/// The branch-aware sibling of `makeDriver(_:client:)`, for the caller that has
/// a config and a secret store and no idea yet whether this device has an HTTP
/// API — which is Task 1.9's shape, and the shape a lab NVR with `http_port`
/// left out forces. `makeDriver(_:client:)` stays for a caller that has
/// already decided there is an HTTP API and built the client itself.
///
/// Returns `DeviceDriver`, never `HikvisionDriver`, for the same reason 1.6's
/// factory does: the command that holds this value must not name a vendor.
public func makeHikvisionDriver(_ device: DeviceConfig,
                                secrets: any SecretStore,
                                guard lockout: LockoutGuard = .shared,
                                rtsp probe: RTSPProbe = RTSPProbe()) -> DeviceDriver {
    HikvisionDriver.make(device, secrets: secrets, guard: lockout, rtsp: probe)
}
