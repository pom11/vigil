import Foundation

// Models for the three ISAPI documents the driver needs, parsed namespace-
// agnostically (see ISAXIXMLDocument). Every field in every model is
// non-optional by design: a document missing a field it must carry throws
// rather than yielding a partly-filled struct.

/// `GET /ISAPI/System/deviceInfo` → `<DeviceInfo>`.
public struct HikDeviceInfo: Equatable, Sendable {
    public var deviceName: String
    public var model: String
    public var serialNumber: String
    public var firmwareVersion: String
    public var deviceType: String
}

/// One `<StreamingChannel>` from `GET /ISAPI/Streaming/channels`.
public struct HikStreamingChannel: Equatable, Sendable {
    public var id: Int
    public var channelName: String
    public var enabled: Bool
    public var codec: String
    public var width: Int
    public var height: Int
    /// Frames per second. ISAPI reports the value in hundredths
    /// (`<maxFrameRate>2500</maxFrameRate>` → 25); we divide here so
    /// downstream code never sees the scaled form.
    public var maxFrameRate: Int
}

/// One `<InputProxyChannel>` from `GET /ISAPI/ContentInput/inputProxyChannels`,
/// joined with `GET /ISAPI/ContentInput/inputProxyChannelsStatus` by position.
public struct HikInputChannel: Equatable, Sendable {
    public var id: Int
    public var name: String
    public var online: Bool
}

public enum ISAPIParse {
    // MARK: - deviceInfo

    /// Parse a `<DeviceInfo>` document. All five fields must be present.
    public static func deviceInfo(_ data: Data) throws -> HikDeviceInfo {
        let visitor = DeviceInfoVisitor()
        try ISAXIXMLDocument.parse(data, visitor: visitor)
        return try visitor.result()
    }

    // MARK: - Streaming/channels

    /// Parse a `<StreamingChannels>` document into one model per
    /// `<StreamingChannel>` child. The document-level `<id>` (the stream-type
    /// block id real firmware prints there) is never mistaken for a channel
    /// id because values are only captured inside a `<StreamingChannel>`
    /// scope. An empty list is an error — the endpoint always returns at
    /// least one channel.
    public static func streamingChannels(_ data: Data) throws -> [HikStreamingChannel] {
        let visitor = StreamingChannelsVisitor()
        try ISAXIXMLDocument.parse(data, visitor: visitor)
        let channels = visitor.channels
        if channels.isEmpty { throw ISAPIParseError.missingElement("StreamingChannel") }
        return channels
    }

    // MARK: - ContentInput

    /// Parse an `<InputProxyChannelList>` document and join it with the
    /// matching `inputProxyChannelsStatus` document (same device, same
    /// order, one `<InputProxyChannelStatus>` per channel). Pass `status`
    /// == nil when the status document is unavailable — every channel is
    /// then reported offline rather than guessed.
    public static func inputChannels(_ data: Data, status: Data?) throws -> [HikInputChannel] {
        let channelsVisitor = InputChannelsVisitor()
        try ISAXIXMLDocument.parse(data, visitor: channelsVisitor)
        let channels = channelsVisitor.channels
        if channels.isEmpty { throw ISAPIParseError.missingElement("InputProxyChannel") }

        var online = [Bool](repeating: false, count: channels.count)
        if let status {
            let statusVisitor = InputStatusVisitor()
            try ISAXIXMLDocument.parse(status, visitor: statusVisitor)
            let statuses = statusVisitor.statuses
            if statuses.count != channels.count {
                throw ISAPIParseError.countMismatch(
                    expected: channels.count, actual: statuses.count
                )
            }
            for (index, value) in statuses.enumerated() { online[index] = value }
        }
        return channels.indices.map { index in
            HikInputChannel(
                id: channels[index].id!,
                name: channels[index].channelName!,
                online: online[index]
            )
        }
    }
}

// MARK: - Visitors

/// Captures the five deviceInfo fields, keyed by local element name.
private final class DeviceInfoVisitor: ISAXIXMLVisitor {
    private var values: [String: String] = [:]
    private var current: String?

    func open(_ name: String, attributes: [String: String]) throws {
        current = name
    }

    func text(_ chars: String) throws {
        guard let current else { return }
        values[current] = chars
    }

    func close(_ name: String) throws {
        current = nil
    }

    func result() throws -> HikDeviceInfo {
        func field(_ name: String) throws -> String {
            guard let value = values[name], !value.isEmpty else {
                throw ISAPIParseError.missingElement(name)
            }
            return value
        }
        return HikDeviceInfo(
            deviceName: try field("deviceName"),
            model: try field("model"),
            serialNumber: try field("serialNumber"),
            firmwareVersion: try field("firmwareVersion"),
            deviceType: try field("deviceType")
        )
    }
}

/// Accumulates one record per `<StreamingChannel>` element. Only the FIRST
/// `<Video>` block seen inside a channel is captured (main video); the
/// document-level `<VideoOutputResolution>` block real firmware prints at the
/// top of the document is skipped because width/height are only recorded
/// inside channel scope.
private final class StreamingChannelsVisitor: ISAXIXMLVisitor {
    private struct Partial {
        var id: Int?
        var channelName: String?
        var enabled: Bool?
        var codec: String?
        var width: Int?
        var height: Int?
        var maxFrameRate: Int?
    }

    private(set) var channels: [HikStreamingChannel] = []
    private var current: Partial?
    private var field: String?

    func open(_ name: String, attributes: [String: String]) throws {
        if name == "StreamingChannel" {
            if current != nil {
                // Nested StreamingChannel: never emitted by real firmware.
                throw ISAPIParseError.malformedXML("nested StreamingChannel")
            }
            current = Partial()
        }
        field = name
    }

    func text(_ chars: String) throws {
        guard var partial = current, let field else { return }
        // Every field is first-write-wins: real documents repeat element
        // names at deeper levels (`Audio/enabled` after the channel-level
        // `enabled`, `SecondaryVideo/width` after the main one) and a
        // channel record must never be clobbered by a nested block.
        switch field {
        case "id":
            if partial.id == nil { partial.id = try int("id", chars) }
        case "channelName":
            if partial.channelName == nil { partial.channelName = chars }
        case "enabled":
            if partial.enabled == nil { partial.enabled = try bool("enabled", chars) }
        case "codecType":
            if partial.codec == nil { partial.codec = chars }
        case "width":
            if partial.width == nil { partial.width = try int("width", chars) }
        case "height":
            if partial.height == nil { partial.height = try int("height", chars) }
        case "maxFrameRate":
            if partial.maxFrameRate == nil {
                partial.maxFrameRate = try int("maxFrameRate", chars)
            }
        default:
            return
        }
        current = partial
    }

    func close(_ name: String) throws {
        field = nil
        guard name == "StreamingChannel", let partial = current else { return }
        current = nil
        guard let id = partial.id else { throw ISAPIParseError.missingElement("id") }
        guard let channelName = partial.channelName else {
            throw ISAPIParseError.missingElement("channelName")
        }
        guard let enabled = partial.enabled else {
            throw ISAPIParseError.missingElement("enabled")
        }
        if !enabled {
            // An empty slot: real NVR documents list an absent channel as
            // enabled=false with NO Video block. Codec/resolution/fps are
            // meaningless there; an explicit empty placeholder records the
            // slot without inventing stream parameters.
            channels.append(HikStreamingChannel(
                id: id, channelName: channelName, enabled: false,
                codec: "", width: 0, height: 0, maxFrameRate: 0
            ))
            return
        }
        guard let codec = partial.codec else {
            throw ISAPIParseError.missingElement("codecType")
        }
        guard let width = partial.width else {
            throw ISAPIParseError.missingElement("width")
        }
        guard let height = partial.height else {
            throw ISAPIParseError.missingElement("height")
        }
        guard let maxFrameRate = partial.maxFrameRate else {
            throw ISAPIParseError.missingElement("maxFrameRate")
        }
        channels.append(HikStreamingChannel(
            id: id,
            channelName: channelName,
            enabled: enabled,
            codec: codec,
            width: width,
            height: height,
            maxFrameRate: maxFrameRate / 100 // ISAPI scales fps by 100
        ))
    }
}

/// `<InputProxyChannel>` records; only id and channelName matter here.
private final class InputChannelsVisitor: ISAXIXMLVisitor {
    struct Partial {
        var id: Int?
        var channelName: String?
    }

    var channels: [Partial] = []
    private var current: Partial?
    private var field: String?

    func open(_ name: String, attributes: [String: String]) throws {
        if name == "InputProxyChannel" {
            if current != nil {
                throw ISAPIParseError.malformedXML("nested InputProxyChannel")
            }
            current = Partial()
        }
        field = name
    }

    func text(_ chars: String) throws {
        guard var partial = current, let field else { return }
        switch field {
        case "id":
            partial.id = try int("id", chars)
        case "channelName":
            partial.channelName = chars
        default:
            return
        }
        current = partial
    }

    func close(_ name: String) throws {
        field = nil
        guard name == "InputProxyChannel", let partial = current else { return }
        current = nil
        guard let id = partial.id else { throw ISAPIParseError.missingElement("id") }
        guard let channelName = partial.channelName else {
            throw ISAPIParseError.missingElement("channelName")
        }
        channels.append(Partial(id: id, channelName: channelName))
    }
}

/// One `<status>` per `<InputProxyChannelStatus>` record, normalised to Bool
/// (`online` → true, anything else → false). Exactly one value per record,
/// including records that carry no `<status>` child at all.
private final class InputStatusVisitor: ISAXIXMLVisitor {
    var statuses: [Bool] = []
    private var inRecord = false
    private var inStatus = false
    private var text: String?
    /// `statuses.count` at the moment the open record began.
    private var countAtRecordStart = 0

    func open(_ name: String, attributes: [String: String]) throws {
        switch name {
        case "InputProxyChannelStatus":
            if inRecord { throw ISAPIParseError.malformedXML("nested InputProxyChannelStatus") }
            inRecord = true
            countAtRecordStart = statuses.count
            text = nil
        case "status":
            // Only the first record-level <status> counts; a nested element
            // of the same name elsewhere in the document is ignored.
            if inRecord, !inStatus {
                inStatus = true
                text = nil
            }
        default:
            break
        }
    }

    func text(_ chars: String) throws {
        guard inStatus, text == nil else { return }
        text = chars
    }

    func close(_ name: String) throws {
        switch name {
        case "status":
            guard inStatus else { return }
            inStatus = false
            statuses.append(text?.lowercased() == "online")
        case "InputProxyChannelStatus":
            guard inRecord else { return }
            inRecord = false
            // A record that produced no status value is one channel, offline.
            if statuses.count == countAtRecordStart {
                statuses.append(false)
            }
        default:
            break
        }
    }
}

// MARK: - Scalar helpers

func int(_ field: String, _ raw: String) throws -> Int {
    guard let value = Int(raw) else {
        throw ISAPIParseError.badValue(field: field, raw: raw)
    }
    return value
}

func bool(_ field: String, _ raw: String) throws -> Bool {
    switch raw.lowercased() {
    case "true": return true
    case "false": return false
    default: throw ISAPIParseError.badValue(field: field, raw: raw)
    }
}
