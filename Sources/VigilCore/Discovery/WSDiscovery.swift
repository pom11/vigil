import Foundation

// Task 1.12 — WS-Discovery (`ws-discovery`), the generic half of the sweep.
//
// WS-Discovery is the standard several vendors answer, so this file's job is
// deliberately modest: read the handful of fields the envelope actually
// carries and no more. The interesting data lives in `<Scopes>`, which is a
// space-separated list of URIs that ONVIF devices use to advertise name,
// hardware and type — a convention, not a schema, which is exactly why it is
// parsed leniently and why a WS answer is ranked BELOW a vendor's own.
//
// No credential appears in this file. A WS-Discovery Probe is an unauthenticated
// HELLO: the whole protocol exists so a client can find a device it has no
// credentials for. The request below is a literal; the response is parsed,
// never acted on; and nothing here opens a file, a Keychain item, or a config
// entry.

/// WS-Discovery Probe / ProbeMatches, as vigil reads it.
public enum WSDiscovery {
    /// The multicast group and port the standard is written against.
    ///
    /// Shared with SADP's group constant deliberately — see the note on
    /// `SADP.multicastGroup` about what is and is not verified here.
    static let multicastGroup = "239.255.255.250"
    static let port: UInt16 = 3702

    /// Parse a ProbeMatches document.
    ///
    /// The envelope may carry SEVERAL `<ProbeMatch>` blocks — a multi-homed
    /// device, or a proxy answering for several — so this returns an array and
    /// each block becomes one device. A document with no usable block yields an
    /// empty array, which is not an error: an empty answer is an answer.
    ///
    /// - Parameter peerHost: the datagram's source address. Used as every
    ///   device's `host`, in preference to `<XAddrs>` — see `SADP.parse` for
    ///   why the wire wins over the document.
    /// - Throws: `DiscoveryParseError.malformedXML`.
    public static func parse(_ data: Data, peerHost: String) throws -> [DiscoveredDevice] {
        let host = peerHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return [] }

        let visitor = WSVisitor()
        try XMLSAX.parse(data, visitor: visitor)

        return visitor.records.compactMap { record in
            guard record.hasEndpointReference else { return nil }
            let scope = Scopes(record.scopes)
            return DiscoveredDevice(
                vendor: scope.vendor,
                host: host,
                model: scope.hardware,
                serial: nil,
                source: .wsDiscovery)
        }
    }

    /// The Probe envelope. A HELLO with a fresh UUID, and nothing else —
    /// private, for the reason given at the top of `SADP.swift`.
    static func request() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>\
        <ns0:Probe xmlns:s="http://www.w3.org/2003/05/soap-envelope" \
        xmlns:ns0="http://schemas.xmlsoap.org/ws/2005/04/discovery" \
        xmlns:ns1="http://schemas.xmlsoap.org/ws/2005/04/discovery"> \
        <s:Header>\
        <ns0:MessageID>urn:uuid:\(UUID().uuidString.lowercased())</ns0:MessageID> \
        </s:Header> \
        <s:Body> \
        <ns0:Types>dn:NetworkVideoTransmitter</ns0:Types> \
        </s:Body> \
        </ns0:Probe>
        """
    }

    /// UDP round-trip. Same shape, and the same "thin on purpose" rule, as
    /// `SADP.devices`.
    public static func devices(timeout: Duration) async -> [DiscoveredDevice] {
        let socket = UDPSocketChannel(group: multicastGroup, port: port)
        var devices: [DiscoveredDevice] = []
        for reply in await socket.query(request(), timeout: timeout) {
            devices.append(contentsOf: (try? parse(reply.bytes, peerHost: reply.peer)) ?? [])
        }
        return devices
    }
}

// MARK: - The Scopes convention
//
// `<Scopes>` is where an ONVIF device says what it is, as a space-separated
// list of URIs:
//
//   onvif://www.onvif.org/name/Gate+cam   onvif://www.onvif.org/hardware/DS-SYNTH0000-T
//   onvif://www.onvif.org/type/ipcamera   onvif://www.onvif.org/location/Depot
//
// Path segments, no fixed order, percent-encoded, and with no promise that any
// of them is present. So: last path segment is the value, the segment before it
// is the key, unknown keys are ignored, and a document with no scopes is a
// perfectly ordinary WS answer.

extension WSDiscovery {
    /// The two scope fields vigil shows, plus the vendor guess.
    struct Scopes: Sendable {
        var hardware: String?
        var vendor: Vendor?

        /// Read the list. Case-insensitive on the KEY only — a device has been
        /// seen capitalising `Hardware` while leaving the value alone.
        init(_ raw: String?) {
            guard let raw else { return }
            for token in raw.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" }) {
                let parts = token.split(separator: "/")
                guard parts.count >= 2, let key = parts.dropLast().last else { continue }
                let value = Self.decoded(String(parts.last!))
                guard !value.isEmpty else { continue }
                switch key.lowercased() {
                case "hardware": hardware = hardware ?? value
                case "manufacturer": vendor = vendor ?? Self.vendor(in: value)
                default: break
                }
            }
            // No vendor-specific fallback over the whole raw list. An earlier
            // draft scanned it for "axis", which matched any token containing
            // those four letters — a scope like
            // `onvif://www.onvif.org/location/axis-junction` named an Axis
            // camera. A vendor is claimed only by the `manufacturer` scope.
        }

        /// Percent-decode one scope value, `+` as space included — the ONVIF
        /// convention for a scope that contains spaces is `+`, which plain
        /// percent-decoding leaves alone.
        static func decoded(_ value: String) -> String {
            let plusFixed = value.replacingOccurrences(of: "+", with: "%20")
            return plusFixed.removingPercentEncoding ?? value
        }

        /// A vendor named as a scope VALUE, or nil.
        ///
        /// Exact-or-prefix, never substring: a scope path segment is a token,
        /// and matching "axis" inside "taxis" would invent an Axis. Only the
        /// two families this project drives have a spelling worth knowing.
        static func vendor(in value: String) -> Vendor? {
            let lower = value.lowercased()
            guard lower.hasPrefix("axis") || lower.hasPrefix("hikvision") else { return nil }
            return lower.hasPrefix("axis") ? .axis : .hikvision
        }
    }
}

// MARK: - SAX visitor

/// Per-`<ProbeMatch>` records, first-wins WITHIN each record.
///
/// Record-scoping is not optional here: the envelope repeats `<Address>` once
/// per match block, and the 1.5 lesson (per-record counting beats sentinel
/// booleans) applies to the `hasEndpointReference` flag too — it is reset when
/// a record opens, never cleared by an inner element's close.
private final class WSVisitor: XMLSAXVisitor {
    private(set) var records: [Record] = []
    private var current: Record?
    /// Path from the root, local names only, so `<Address>` inside
    /// `<EndpointReference>` is distinguishable from one anywhere else in a
    /// SOAP document.
    private var path: [String] = []
    /// Set while inside a `<ProbeMatch>`; `<Scopes>` only counts there.
    private var inMatch = false

    struct Record {
        var hasEndpointReference = false
        var scopes: String?
    }

    func open(_ name: String, attributes: [String: String]) {
        path.append(name)
        switch name {
        case "ProbeMatch":
            // A fresh block starts from zero. Nothing inherited from a
            // previous match, which is the only way two devices in one
            // envelope stay two devices.
            current = Record()
            inMatch = true
        case "EndpointReference":
            break
        default:
            break
        }
        _ = attributes
    }

    func close(_ name: String) {
        if name == "EndpointReference", inMatch {
            current?.hasEndpointReference = true
        }
        if name == "ProbeMatch", let record = current {
            records.append(record)
            current = nil
            inMatch = false
        }
        if let last = path.last, last == name {
            path.removeLast()
        }
    }

    func text(_ name: String, _ chars: String) {
        guard var record = current else { return }
        // Keyed on the path's TAIL, not just the leaf name: a SOAP document is
        // full of `<Address>` and `<MetadataVersion>` that mean something else
        // somewhere else in the header.
        switch path.suffix(2).joined(separator: "/") {
        case "EndpointReference/Scopes", "ProbeMatch/Scopes":
            if record.scopes == nil { record.scopes = chars }
        default:
            return
        }
        current = record
    }
}
