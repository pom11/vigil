import Foundation
import VigilCore

// The Axis VAPIX driver: it reads the documents Task 1.7 parses and answers
// the shared `DeviceDriver` contract. Everything device-facing goes through
// the injected `DeviceHTTPClient`, which owns the credential, the timeout and
// the lockout guard — so this file never sees a password, never opens a
// socket, and has no retry path of its own to get wrong.
//
// Channels are image sources. VAPIX numbers them from 1, and the URL
// parameter that selects one is `camera=N`, so the number a driver reports
// and the number an operator types into a URL are the same number, verbatim
// — there is no ±1 anywhere in this file.

// MARK: - Endpoints

/// Every VAPIX path this driver reads, in one place.
///
/// The paths are deliberately NOT shared with the tests: a test that routes a
/// path the driver never asks for fails, which is what keeps a typo in one of
/// these strings from becoming a silent 404 in the field.
enum VAPIX {
    static let basicDeviceInfo = "/doc/basicdeviceinfo.json"

    /// The image-source parameter group: `NSources` (the channel count) plus
    /// one `.Name` line per source, which is the only name a channel has.
    static let imageSourceParams = "/param.cgi?action=list&group=ImageSource"

    /// The stream-profile list — an optional API. Firmware without
    /// `stream_profile` 404s it, which is a normal answer, not a failure.
    static let streamProfileList = "/media/axis-media/streamprofile_list"

    /// One JPEG from image source `channel`. `camera` is 1-based exactly as
    /// `Channel.number` is, so the caller's channel number goes in verbatim.
    static func snapshot(channel: Int) -> String {
        "/axis-cgi/jpg/image.cgi?camera=\(channel)"
    }

    /// The RTSP media endpoint every Axis firmware answers.
    static let rtspPath = "/axis-media/media.amp"
}

// MARK: - Errors

/// What can go wrong in this driver that a device response cannot explain.
///
/// Payloads are identifiers only (a channel number, a profile name, a
/// parameter name) — never a credential, a challenge string or a response
/// body, in line with `DeviceError`.
public enum AxisDriverError: Error, Equatable, Sendable {
    /// A device stream profile is missing, or mis-spells, a value the shared
    /// contract has a field for (`videocodec`, `resolution`). A 0x0 profile
    /// reaching a wall grid reads as a broken camera rather than as a device
    /// that answered incompletely, so the call fails with the name instead.
    case incompleteProfile(name: String, parameter: String)
    /// A device stream profile already selects an image source with its own
    /// `camera` parameter. The driver owns that parameter — it is how a
    /// channel becomes a URL — and a profile that sets it too would produce a
    /// query with two answers for one question.
    case profileSetsCamera(name: String)
    /// The device reports more image sources than the config allows. The
    /// count drives a channel list; an absurd one is a malformed document,
    /// not a big device.
    case tooManyImageSources(reported: Int, max: Int)
    /// A `StreamProfile` whose id is not a VAPIX parameter string carrying a
    /// `camera` key was handed to this driver — the shape of a bug where two
    /// drivers share a decoded profile. Refusing is better than pointing a
    /// snapshot at a camera nobody addressed.
    case unexpectedStreamID(id: String)
    /// A profile addresses a different image source than the channel it was
    /// asked for. Reporting this channel's frame anyway would answer a
    /// question nobody asked with data from another sensor.
    case profileChannelMismatch(profileID: String, channel: Int)
}

extension AxisDriverError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .incompleteProfile(let name, let parameter):
            return "stream profile '\(name)' has no valid '\(parameter)'"
        case .profileSetsCamera(let name):
            return "stream profile '\(name)' sets 'camera', which the driver owns"
        case .tooManyImageSources(let reported, let max):
            return "device reports \(reported) image sources, config allows \(max)"
        case .unexpectedStreamID(let id):
            return "stream profile '\(id)' is not a VAPIX stream of this device"
        case .profileChannelMismatch(let id, let channel):
            return "stream profile '\(id)' is not a stream of channel \(channel)"
        }
    }
}

// MARK: - Profile identity
//
// VAPIX has no per-channel stream identifier at all. `streamprofilelist`
// gives a profile a name and a parameter string, ties neither to an image
// source, and the plan's RTSP URL —
// `/axis-media/media.amp?camera=N&<profile params>` — says why: the thing
// that addresses a stream IS its parameter string. A name cannot be the
// address, because a name is not enough to build the URL, and
// `rtspURL(for:)` is synchronous, non-throwing and given nothing but the
// profile.
//
// So the shared contract's `id` carries the parameter string, and it is
// spelled out here rather than improvised at each call site:
//
//     <device parameter string>&camera=<N>    e.g. "videocodec=h264&camera=2"
//
// Every character of it is either a byte the device sent or the `camera`
// value read from the channel number, and building the URL from the id is a
// pure concat — no lookup, no re-derivation, no cache the driver could hold
// wrongly. Two consequences, both deliberate:
//
//   - The profile's `name` is not in the id (it is in `--json` output via
//     the fields 1.6 defines, and it addresses nothing).
//   - An id from another driver parses as nothing, because no other vendor's
//     id is a VAPIX parameter string carrying a `camera` key.

/// The vigil id for one device profile viewed through one image source.
func makeProfileID(parameters: String, camera: Int) -> String {
    parameters.isEmpty ? "camera=\(camera)" : "\(parameters)&camera=\(camera)"
}

/// The image source an id selects, or nil when a foreign id was handed here.
///
/// The LAST `camera=` wins, matching the way a server reads a query with a
/// repeated key — so an id a device crafted cannot point at one source and
/// be reported as another: the driver refuses such a profile before an id
/// ever exists (see `.profileSetsCamera`).
func parseProfileID(_ id: String) -> Int? {
    var camera: Int?
    for segment in id.split(separator: "&") {
        guard let eq = segment.firstIndex(of: "=") else { continue }
        guard segment[segment.startIndex..<eq] == "camera" else { continue }
        let value = segment[segment.index(after: eq)...]
        guard !value.isEmpty, value.allSatisfy(\.isNumber),
              let parsed = Int(value), parsed >= 1 else { return nil }
        camera = parsed
    }
    return camera
}

// MARK: - Synthesized profiles
//
// A device with no stream profiles — no `stream_profile` API, an empty list,
// or a list that says nothing about one image source — still has to be
// viewable. These two records are the plan's fixed guess about what a VAPIX
// device serves when nobody configured a profile. They are NOT read from the
// device, and this is the only place in the driver that returns a stream
// without having read it: every value below is a literal this file owns,
// never a device string, and the two functions are the only source of them.
//
// Honest limit worth stating: the shared `StreamProfile` (1.6's, not
// extendable here) has no field that says where a profile came from, and a
// device profile could legally carry the same parameters. What a
// synthesized profile cannot fake is the `width == 0` on `main` — no device
// profile is accepted with a missing resolution — so a 0-width main stream in
// a `--json` row is the observable signature of a guess. If a surface needs to
// label it, that is a finding for the shared type, not a licence to invent a
// name field here.

/// The synthesized `main`'s name. It exists in code and in this file's
/// literals only — the shared `StreamProfile` has no name field to carry it,
/// which is why it is never claimed to appear in output.
public let synthesizedMainName = "vigil-synth-main"
public let synthesizedSubName = "vigil-synth-sub"

/// The plan's synthesized `main`: native resolution — no `Resolution`
/// parameter at all, which is how a media.amp session asks for the sensor's
/// native size — h264, no frame-rate cap.
///
/// Reported with width and height 0, because nobody has read a number off
/// this device and inventing one is what the contract's doc comments exist to
/// forbid.
func synthesizedMain() -> AxisStreamProfile {
    // `try!` because 1.7's initializer parses the parameter string, and the
    // string below is a literal this file owns: `videocodec=h264` is one
    // well-formed `key=value` segment by construction.
    try! AxisStreamProfile(name: synthesizedMainName, parameters: "videocodec=h264")
}

/// The plan's synthesized `sub`: 640x360, h264, 10 fps — a fixed guess too,
/// not a reading.
func synthesizedSub() -> AxisStreamProfile {
    try! AxisStreamProfile(
        name: synthesizedSubName,
        parameters: "videocodec=h264&resolution=640x360&fps=10"
    )
}

// MARK: - The device reader (the seam)

/// Where an Axis driver gets its four documents.
///
/// The seam Task 1.6's Hikvision driver uses, for the same reason: a second
/// way of answering these questions — a firmware without `param.cgi`, a
/// device with no HTTP API at all — can replace this one without touching a
/// caller of the driver.
public protocol AxisDeviceReader: Sendable {
    /// The raw `basicdeviceinfo.json` payload.
    func deviceInfo() async throws -> Data
    /// The raw `param.cgi?action=list&group=ImageSource` answer.
    func imageSourceParams() async throws -> Data
    /// The raw `streamprofilelist` payload.
    func streamProfileList() async throws -> Data
    /// One JPEG from image source `camera`, as the device's raw bytes.
    func snapshot(camera: Int) async throws -> Data
}

// MARK: - HTTP device reader

/// The HTTP-API reader: Digest-authenticated GETs, all of them through the
/// client, none of them counted or retried here.
public struct VAPIXDeviceReader: AxisDeviceReader {
    private let client: DeviceHTTPClient

    public init(client: DeviceHTTPClient) {
        self.client = client
    }

    public func deviceInfo() async throws -> Data {
        try await client.get(VAPIX.basicDeviceInfo).0
    }

    public func imageSourceParams() async throws -> Data {
        try await client.get(VAPIX.imageSourceParams).0
    }

    /// The profile list, or an empty list when the device 404s the endpoint.
    ///
    /// A 404 is the documented answer of firmware that has no
    /// `stream_profile` API, and it is exactly the case the plan's
    /// synthesized profiles exist for. Any other failure — a timeout, an
    /// unreachable host, a rejected credential — propagates untouched:
    /// "we could not ask" is never allowed to become "the device has
    /// nothing".
    public func streamProfileList() async throws -> Data {
        do {
            return try await client.get(VAPIX.streamProfileList).0
        } catch DeviceError.http(404) {
            return Data(#"{"streamprofilelist":[]}"#.utf8)
        }
    }

    public func snapshot(camera: Int) async throws -> Data {
        try await client.get(VAPIX.snapshot(channel: camera)).0
    }
}

// MARK: - Image-source names

/// Reads `root.ImageSource.<N>.Name="Two Words"` lines out of the parameter
/// group.
///
/// 1.7's `VAPIXParse.imageSources` owns the `NSources` rule and
/// deliberately tolerates keys it does not know, so the per-source names —
/// which is what a `Channel.name` needs — are read here, in the one place
/// that asks for this group. A source with no `.Name` line gets no name
/// rather than an invented one, and the driver then falls back to the source
/// number, which is the label an operator would type.
enum ImageSourceNames {
    static func parse(_ text: String) -> [Int: String] {
        var out: [Int: String] = [:]
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = Substring(line[line.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            guard key.hasSuffix(".Name") else { continue }
            // "root.ImageSource.3.Name" -> the segment before the final dot.
            let head = key.dropLast(".Name".count)
            guard let dot = head.lastIndex(of: ".") else { continue }
            let numberText = head[head.index(after: dot)...]
            guard let camera = Int(numberText) else { continue }
            let value = unquote(String(line[line.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces))
            if !value.isEmpty { out[camera] = value }
        }
        return out
    }

    /// Strips one layer of surrounding double quotes, the way 1.7's parser
    /// does for the lines it does know.
    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else {
            return value
        }
        return String(value.dropFirst().dropLast())
    }
}

// MARK: - Profile decoding

/// Where a `StreamProfile`'s display fields come from, device-side.
///
/// `videocodec` and `resolution` are required — the contract has a field for
/// each and a device that omits one has not answered the question. `fps` is
/// optional and reads as 0 when absent, which is what the shared field
/// already means ("not configured"), and which is why a 30 fps device
/// profile missing an `fps` key is not a failure.
enum ProfileDecode {
    static func decode(_ profile: AxisStreamProfile) throws ->
        (codec: String, width: Int, height: Int, fps: Int) {
        guard let codec = profile.params["videocodec"], !codec.isEmpty else {
            throw AxisDriverError.incompleteProfile(name: profile.name, parameter: "videocodec")
        }
        guard let resolution = profile.params["resolution"] else {
            throw AxisDriverError.incompleteProfile(name: profile.name, parameter: "resolution")
        }
        let parts = resolution.lowercased().split(separator: "x", maxSplits: 1)
        guard parts.count == 2,
              let width = Int(parts[0]), width > 0,
              let height = Int(parts[1]), height > 0 else {
            throw AxisDriverError.incompleteProfile(name: profile.name, parameter: "resolution")
        }
        var fps = 0
        if let raw = profile.params["fps"], !raw.isEmpty {
            guard let parsed = Int(raw), parsed >= 0 else {
                throw AxisDriverError.incompleteProfile(name: profile.name, parameter: "fps")
            }
            fps = parsed
        }
        return (codec, width, height, fps)
    }
}

// MARK: - The driver

/// The Axis `DeviceDriver`.
///
/// Holds a `DeviceConfig` for addressing (host, TLS, the RTSP port) and the
/// `AxisDeviceReader` every document comes from. Both are value types or
/// Sendable references, and nothing is cached, so the driver satisfies the
/// protocol's `Sendable` requirement without an `@unchecked` claim.
public struct AxisDriver: DeviceDriver {
    private let device: DeviceConfig
    private let reader: any AxisDeviceReader

    /// The HTTP-API driver.
    public init(device: DeviceConfig, client: DeviceHTTPClient) {
        self.init(device: device, reader: VAPIXDeviceReader(client: client))
    }

    /// The injection point: the same driver, a different source of documents.
    public init(device: DeviceConfig, reader: any AxisDeviceReader) {
        self.device = device
        self.reader = reader
    }

    /// The device's five identity fields, read from its own payload.
    ///
    /// All five or nothing: 1.7's parser throws on a missing field rather
    /// than hand back a partly-filled document, so an empty `serial` here
    /// always means a device that was not asked correctly — never a device
    /// that answered with a hole in it.
    ///
    /// The five fields are 1.6's and are not extended here. Two are a
    /// judgement call, and both are reported in the PR body rather than
    /// fixed by inventing a sixth:
    ///
    ///   - `model` / `name`: VAPIX's `basicdeviceinfo.json` has no per-device
    ///     display name in the four fields 1.7 guarantees. `ProdShortName`
    ///     ("Vigil TestCam T200") is what an operator reads as the model, and
    ///     `ProdNbr` ("0000-001T") is the manufacturer's model part number,
    ///     so it goes in `model`... which would leave `name` with nothing
    ///     honest. `name` therefore carries `ProdShortName`, the device's own
    ///     product string, and `model` carries `ProdNbr`.
    ///   - `Channel.online`: see `channels()` — the VAPIX parameter group has
    ///     no per-source up/down state, so nothing is reported offline.
    public func probe() async throws -> DeviceInfo {
        let info = try VAPIXParse.basicDeviceInfo(try await reader.deviceInfo())
        return DeviceInfo(
            vendor: device.vendor,
            model: info.prodNbr,
            serial: info.serialNumber,
            firmware: info.version,
            name: info.prodShortName
        )
    }

    /// Every image source the device has, in source order, 1-based.
    ///
    /// A VAPIX image source has no up/down state to read: the device itself
    /// is what answers, and it answered. Hikvision can report an individual
    /// NVR input offline because ISAPI carries a per-input status document;
    /// the VAPIX parameter group carries no such thing, so flagging a source
    /// offline would be a guess too. See the PR finding.
    public func channels() async throws -> [Channel] {
        let text = String(decoding: try await reader.imageSourceParams(), as: UTF8.self)
        let count = try VAPIXParse.imageSources(text)
        guard count <= device.maxChannels else {
            throw AxisDriverError.tooManyImageSources(reported: count, max: device.maxChannels)
        }
        let names = ImageSourceNames.parse(text)
        return (1...count).map { camera in
            Channel(number: camera,
                    name: names[camera] ?? "Image source \(camera)",
                    online: true)
        }
    }

    /// The streams one channel offers: the device's own profiles, and the
    /// plan's synthesized pair when the device has none for this source.
    ///
    /// VAPIX profiles are device-global, so "this channel's streams" means
    /// the device profiles that do not name a different `camera`, and the
    /// fallback covers every way a device can have nothing configured: no
    /// `stream_profile` API (404), an empty list, or a list in which every
    /// profile belongs to another source.
    ///
    /// `role` is assigned positionally — the first profile is `main`, the
    /// second `sub` — because VAPIX profiles carry no role of their own and
    /// the contract asks for one. The ids and URLs stay exact either way;
    /// only the label is ours.
    public func streams(for channel: Channel) async throws -> [StreamProfile] {
        let listed = try VAPIXParse.streamProfiles(try await reader.streamProfileList())
        var mine: [AxisStreamProfile] = []
        for profile in listed {
            if let camera = profile.params["camera"] {
                // A profile that names a source either names this one or is
                // not this channel's. It may not be relabelled, and it may
                // not be left to collide with the `camera` this driver adds.
                guard Int(camera) == channel.number else { continue }
                throw AxisDriverError.profileSetsCamera(name: profile.name)
            }
            mine.append(profile)
        }

        guard !mine.isEmpty else {
            return [
                StreamProfile(id: makeProfileID(parameters: synthesizedMain().parameters,
                                                camera: channel.number),
                              role: .main, codec: "h264", width: 0, height: 0, fps: 0),
                StreamProfile(id: makeProfileID(parameters: synthesizedSub().parameters,
                                                camera: channel.number),
                              role: .sub, codec: "h264", width: 640, height: 360, fps: 10),
            ]
        }

        var out: [StreamProfile] = []
        for (index, profile) in mine.enumerated() {
            let values = try ProfileDecode.decode(profile)
            out.append(StreamProfile(
                id: makeProfileID(parameters: profile.parameters, camera: channel.number),
                role: index == 0 ? .main : (index == 1 ? .sub : .third),
                codec: values.codec,
                width: values.width,
                height: values.height,
                fps: values.fps
            ))
        }
        return out
    }

    /// One JPEG from this channel's image source.
    ///
    /// `/axis-cgi/jpg/image.cgi?camera=N` takes no profile parameter: it
    /// always serves the source's native frame, whatever the profiles say.
    /// So the snapshot path needs no profile at all — which is also why,
    /// unlike the Hikvision driver, it can answer a `profile == nil` request
    /// without looking up (or computing) a main-stream id.
    ///
    /// A profile that IS passed is still checked: an id this driver never
    /// issued, or one that addresses a different source, is refused.
    /// Silently serving this channel instead of the requested stream would be
    /// a wrong answer wearing the right filename.
    public func snapshot(channel: Channel, profile: StreamProfile?) async throws -> Data {
        if let profile {
            guard let camera = parseProfileID(profile.id) else {
                throw AxisDriverError.unexpectedStreamID(id: profile.id)
            }
            guard camera == channel.number else {
                throw AxisDriverError.profileChannelMismatch(profileID: profile.id,
                                                             channel: channel.number)
            }
        }
        return try await reader.snapshot(camera: channel.number)
    }

    /// `rtsp(s)://<host>:<rtspPort>/axis-media/media.amp?camera=N&<profile params>`
    /// — no credentials, ever.
    ///
    /// The whole query is the id, which is why this member cannot drift from
    /// what `streams(for:)` reported. See `query` for how 1.7's decode
    /// decision says to treat those bytes.
    public func rtspURL(for profile: StreamProfile) -> URL {
        guard let camera = parseProfileID(profile.id) else {
            // An id that is not a VAPIX parameter string with a `camera` key
            // is not this driver's. The protocol cannot throw, so the answer
            // is the reserved never-resolves host: a foreign id fails at
            // connect time with a real error instead of streaming a camera
            // nobody addressed.
            return URL(string: device.tls ? "rtsps://vigil.invalid" : "rtsp://vigil.invalid")!
        }
        return Self.rtspURL(tls: device.tls, host: device.host, port: device.rtspPort,
                            camera: camera, id: profile.id)
    }

    // MARK: - Shaping

    /// The RTSP URL as a pure function of addressing plus one vigil id, so
    /// the no-credentials property is checkable without a device and without
    /// a reader.
    ///
    /// `user` and `password` are never set on these components: they are the
    /// two fields that turn a URL into a leaked credential, and the only
    /// reason anyone would reach for them here.
    static func rtspURL(tls: Bool, host: String, port: Int,
                        camera: Int, id: String) -> URL {
        let scheme = tls ? "rtsps" : "rtsp"
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.port = port
        components.path = VAPIX.rtspPath
        // Set as percent-encoded, never concatenated through a lossy
        // `.query` — measured on Foundation: `URL.query` hands back the raw
        // encoded string, so what is set here is what goes on the wire.
        components.percentEncodedQuery = query(camera: camera, id: id)
        // Only a host `URLComponents` rejects outright — one with a space or
        // a slash in it — reaches here, and the HTTP client refuses the same
        // string before it opens a socket. The protocol's return type is
        // non-optional, so the least dishonest answer is the reserved
        // never-resolves host: still no credential, and it fails at connect
        // time with a real error instead of crashing a status bar.
        return components.url ?? URL(string: "\(scheme)://vigil.invalid")!
    }

    /// The query, in the plan's order: `camera=N` first, then the profile's
    /// parameters in the device's own order.
    ///
    /// 1.7's decode decision decides this function. Its parser splits the raw
    /// string on `&` and `=` FIRST and percent-decodes each value after, so a
    /// device value may legally contain a literal `&` or `=` only as `%26` /
    /// `%3D` — which means the raw string the device sent is already a legal
    /// query for every value 1.7 accepted. Re-escaping it wholesale would
    /// turn `%26` into `%2526` and hand the device back a literal `%26`;
    /// decoding it and re-encoding would round-trip only if vigil's escape
    /// set matched the device's, which is nobody can promise.
    ///
    /// So the rule is identity: the device's bytes, unchanged, minus the
    /// `camera` segment the driver owns (placed first, and never
    /// duplicated).
    static func query(camera: Int, id: String) -> String {
        var items = ["camera=\(camera)"]
        for segment in id.split(separator: "&") {
            guard segment.firstIndex(of: "=") != nil,
                  !segment.hasPrefix("camera=") else { continue }
            items.append(String(segment))
        }
        return items.joined(separator: "&")
    }
}

/// Build the driver for an Axis device.
///
/// Returns `DeviceDriver`, never `AxisDriver`: Task 1.9 holds one protocol
/// value and never names a vendor type.
///
/// Vendor-qualified by name, on purpose. 1.6 ships `VigilHikvision.makeDriver`
/// with the plan's exact signature, and two free functions with identical
/// signatures become ambiguous the moment one file imports both modules —
/// which is exactly what the executable that owns the single
/// `switch device.vendor` does. So this one is `makeAxisDriver`, and 1.9's
/// switch reads `VigilHikvision.makeDriver(...)` / `makeAxisDriver(...)`.
///
/// Like 1.6's, it cannot live in VigilCore: a cross-vendor factory there
/// would have to import the vendor targets, and the vendor targets are what
/// import VigilCore.
public func makeAxisDriver(_ device: DeviceConfig, client: DeviceHTTPClient) -> DeviceDriver {
    AxisDriver(device: device, client: client)
}
