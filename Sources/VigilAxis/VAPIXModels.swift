import Foundation

// VAPIX response models, parse only: no HTTP, no device.
//
// Every function here takes exactly the bytes/text a read-only VAPIX
// endpoint returns and either produces a fully-populated value or throws.
// A partly-filled struct never escapes these functions.
//
// Decode decision (Task 1.8 depends on it): stream-profile parameter
// VALUES are percent-decoded once, after the raw string is split on `&`.
// Splitting first is what makes an encoded `%26` survive as data instead of
// looking like a separator. Keys are kept verbatim. A value carrying an
// invalid escape (`%zz`) is malformed input and throws.

// MARK: - Errors

public enum VAPIXError: Error, Equatable {
    /// A required JSON field is absent or empty.
    case missingField(name: String)
    /// The payload is not the expected JSON shape at all.
    case malformedJSON(cause: String)
    /// Parameter text or a stream-profile parameter string is malformed.
    case malformedParameter(reason: String)
}

// MARK: - Models

public struct AxisDeviceInfo: Equatable {
    public let prodShortName: String
    public let prodNbr: String
    public let serialNumber: String
    public let version: String

    public init(prodShortName: String, prodNbr: String, serialNumber: String, version: String) {
        self.prodShortName = prodShortName
        self.prodNbr = prodNbr
        self.serialNumber = serialNumber
        self.version = version
    }
}

public struct AxisStreamProfile: Equatable {
    /// Profile name as delivered.
    public let name: String
    /// Raw parameter string exactly as delivered (`videocodec=h265&...`).
    /// 1.8 embeds this into the RTSP URL query after re-encoding as needed.
    public let parameters: String
    /// `parameters` parsed and percent-decoded (see decode decision above).
    public let params: [String: String]

    /// Throws if `parameters` is malformed, so a half-parsed profile
    /// cannot exist.
    public init(name: String, parameters: String) throws {
        self.name = name
        self.parameters = parameters
        self.params = try VAPIXParse.streamProfileParams(parameters)
    }
}

// MARK: - Parsing

public enum VAPIXParse {
    /// Parses the `basicdeviceinfo.json` payload. Throws `missingField` if
    /// any of the four retained fields is absent or empty.
    public static func basicDeviceInfo(_ data: Data) throws -> AxisDeviceInfo {
        struct Payload: Decodable {
            let ProdShortName: String?
            let ProdNbr: String?
            let SerialNumber: String?
            let Version: String?
        }
        struct Response: Decodable {
            let BasicDeviceInfo: Payload
        }
        let response = try decodeJSON(Response.self, from: data)
        let payload = response.BasicDeviceInfo
        return AxisDeviceInfo(
            prodShortName: try nonEmpty(payload.ProdShortName, "ProdShortName"),
            prodNbr: try nonEmpty(payload.ProdNbr, "ProdNbr"),
            serialNumber: try nonEmpty(payload.SerialNumber, "SerialNumber"),
            version: try nonEmpty(payload.Version, "Version")
        )
    }

    /// Parses the `/apidiscovery` payload and returns the API names, in
    /// payload order. 1.8 uses membership checks (e.g. "stream_profile").
    public static func apiDiscovery(_ data: Data) throws -> [String] {
        struct Api: Decodable {
            let name: String
        }
        struct Payload: Decodable {
            let Api: [Api]
        }
        struct Response: Decodable {
            let ApiDiscovery: Payload
        }
        let response = try decodeJSON(Response.self, from: data)
        return response.ApiDiscovery.Api.map(\.name)
    }

    /// Parses a stream-profile list payload. Each profile's parameter
    /// string is parsed eagerly; a malformed one throws here rather than
    /// producing a profile with a half-filled `params`.
    public static func streamProfiles(_ data: Data) throws -> [AxisStreamProfile] {
        struct Entry: Decodable {
            let name: String
            let parameters: String
        }
        struct Response: Decodable {
            let streamprofilelist: [Entry]
        }
        let response = try decodeJSON(Response.self, from: data)
        return try response.streamprofilelist.map {
            try AxisStreamProfile(name: $0.name, parameters: $0.parameters)
        }
    }

    /// Parses one stream-profile parameter string (`a=1&b=2`) into
    /// key/value pairs. Values are percent-decoded; keys are verbatim.
    /// Empty segments (a trailing `&`) are tolerated; a segment without
    /// `=` is malformed.
    public static func streamProfileParams(_ raw: String) throws -> [String: String] {
        var out: [String: String] = [:]
        for pair in raw.split(separator: "&") {
            guard let eq = pair.firstIndex(of: "=") else {
                throw VAPIXError.malformedParameter(reason: "segment '\(pair)' has no '='")
            }
            let key = String(pair[..<eq])
            guard !key.isEmpty else {
                throw VAPIXError.malformedParameter(reason: "segment '\(pair)' has an empty key")
            }
            let rawValue = String(pair[pair.index(after: eq)...])
            guard let value = rawValue.removingPercentEncoding else {
                throw VAPIXError.malformedParameter(
                    reason: "value of '\(key)' has an invalid percent-escape"
                )
            }
            if let existing = out[key], existing != value {
                throw VAPIXError.malformedParameter(
                    reason: "duplicate key '\(key)' with conflicting values"
                )
            }
            out[key] = value
        }
        return out
    }

    /// Parses `param.cgi?action=list&group=ImageSource` output and returns
    /// `NSources` (the channel count). Tolerates lines it does not know:
    /// comments, `[section]` headers, quoted values, and any key line that
    /// is not NSources. Throws only when NSources itself is absent or
    /// unusable.
    public static func imageSources(_ text: String) throws -> Int {
        var found: Int?
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("[") {
                continue
            }
            guard let eq = line.firstIndex(of: "=") else {
                continue // not a key=value line: unknown, ignored
            }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            guard key == "NSources" || key.hasSuffix(".NSources") else {
                continue
            }
            let value = unquote(String(line[line.index(after: eq)...])
                .trimmingCharacters(in: .whitespaces))
            guard let n = Int(value), n >= 1 else {
                throw VAPIXError.malformedParameter(
                    reason: "NSources value '\(value)' is not a positive integer"
                )
            }
            if let previous = found, previous != n {
                throw VAPIXError.malformedParameter(
                    reason: "conflicting NSources values \(previous) and \(n)"
                )
            }
            found = n
        }
        guard let n = found else {
            throw VAPIXError.missingField(name: "NSources")
        }
        return n
    }

    // MARK: Helpers

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch let error as DecodingError {
            switch error {
            case .keyNotFound(let key, _):
                throw VAPIXError.missingField(name: key.stringValue)
            default:
                throw VAPIXError.malformedJSON(cause: String(describing: error))
            }
        } catch {
            throw VAPIXError.malformedJSON(cause: String(describing: error))
        }
    }

    private static func nonEmpty(_ value: String?, _ name: String) throws -> String {
        guard let value, !value.isEmpty else {
            throw VAPIXError.missingField(name: name)
        }
        return value
    }

    /// Strips one layer of surrounding double quotes (param.cgi quotes
    /// values containing spaces: `Name="Two Words"`).
    private static func unquote(_ value: String) -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else {
            return value
        }
        return String(value.dropFirst().dropLast())
    }
}
