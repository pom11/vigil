import Foundation
import Network

// Task 1.12 — `vigil discover`.
//
// This file holds four things, and the order is the design:
//
//   1. The shared model (`DiscoveredDevice`, `DiscoverySource`) and the ONE
//      dedup rule. These live here rather than in a fifth file because the
//      card's file list is four files, and the dedup rule is a rule ABOUT
//      this model.
//   2. `SADP.parse` — a pure function from bytes to a device. The plan names
//      its test target `DiscoveryParseTests` for a reason: parsing is the
//      tested surface, and it is tested against `Tests/Fixtures/discovery/`
//      offline, with no socket involved.
//   3. `UDPSocket` + `SADP.devices()` — the live path, thin and separated, so
//      that it can be exercised BY HAND (which is what `vigil discover` is
//      for) without ever being load-bearing in the test suite.
//   4. The namespace-agnostic SAX front end. `VigilHikvision`'s 1.5 front end
//      does the same job, but VigilCore sits BELOW the vendor modules and must
//      never name one, so the design is repeated rather than shared upward.
//      The two rules that make it correct are the two 1.5 learned: key on the
//      LOCAL element name, and never call `setFeature` — that API does not
//      exist on Apple's XMLParser, and libxml2 already refuses external
//      entities.
//
// ### The two prohibitions, and the exact place to check each
//
// A discovery packet is a QUERY. The thing this card sends to a network is
// produced by `SADP.request()` and `WSDiscovery.request()` — both private,
// both a string literal assembled from constants — and the only way to put
// bytes on a wire here is `UDPSocket.query(_:timeout:)`, whose payload
// parameter is not reachable from outside this module. There is no
// `Authorization` header anywhere in a UDP datagram, and no `SecretStore`,
// `DeviceConfig`, `DeviceHTTPClient`, `Digest` or `LockoutGuard` is named on
// any path that reaches a socket. That is the structural half of "discovery
// sends no credentials": the API surface carries no credential to attach,
// rather than a rule that says not to attach one.
//
// The same holds of writes. Nothing in this directory opens a file for
// writing, creates a directory, or names `ConfigStore`, `VigilConfig` or
// `SecItem`. Discovery answers a question and returns an array; the
// command's hint line is the closest it comes to acting, and a hint is text.

// MARK: - Model

/// Which probe answered.
///
/// `vendorSpecific` is not decoration — it is the dedup rule's only input. A
/// vendor's own protocol describes its own device; a generic protocol
/// (WS-Discovery, Bonjour) reports what a device chose to announce over a
/// shared standard. When one host answers both, the vendor-specific answer
/// wins, for the same reason a driver's answer beats a guess in `probe`: it is
/// given in the vendor's own schema, with the vendor's own field names.
public struct DiscoverySource: Hashable, Sendable, Codable, CustomStringConvertible {
    /// What to print, and the identity used for grouping and tiebreaks. Two
    /// Bonjour advertisements on different service types are two probes, and
    /// each may win on a different host.
    public let key: String
    /// The stated half of the dedup rule. See the type doc above.
    public let vendorSpecific: Bool

    public init(key: String, vendorSpecific: Bool) {
        self.key = key
        self.vendorSpecific = vendorSpecific
    }

    public var description: String { key }

    /// Hikvision's own announcement protocol. Vendor-specific by definition.
    public static let sadp = DiscoverySource(key: "sadp", vendorSpecific: true)
    /// WS-Discovery / ONVIF — a standard several vendors answer. Generic.
    public static let wsDiscovery = DiscoverySource(key: "ws-discovery", vendorSpecific: false)
    /// mDNS/DNS-SD. Generic as a protocol, by the same reasoning as
    /// `wsDiscovery`: advertising oneself on `_http._tcp` is not a vendor
    /// protocol, whichever vendor's device it is.
    public static func bonjour(_ serviceType: String) -> DiscoverySource {
        DiscoverySource(key: "bonjour(\(serviceType))", vendorSpecific: false)
    }

    /// The three probes this CLI ships, in the order rule 3 of `dedup`
    /// prefers them. Public so a caller (or a test) can state the order it
    /// used rather than inherit it by implication.
    public static let all: [DiscoverySource] = [.sadp, .bonjour("_http._tcp"), .wsDiscovery]
}

/// One host that answered a discovery probe.
///
/// `host` is the address as it appeared on the wire — the peer address of the
/// UDP reply, or the mDNS host name — because that is the only spelling an
/// operator can act on. Note this is the one place in the CLI that shows an
/// address the operator did not type: a discovered device is by definition not
/// yet configured, so there is nothing configured to echo back.
///
/// `vendor` is optional on purpose. An unknown responder is still a host worth
/// showing — with `vendor` nil and `source` naming where it came from, the
/// operator gets to decide.
///
/// `model` and `serial` are what the device CLAIMED, not what was verified.
/// Nothing in this path has authenticated to anything; these are advertisement
/// text.
public struct DiscoveredDevice: Hashable, Sendable, Codable {
    public var vendor: Vendor?
    public var host: String
    public var model: String?
    public var serial: String?
    public var source: DiscoverySource

    public init(vendor: Vendor?, host: String, model: String?, serial: String?,
                source: DiscoverySource) {
        self.vendor = vendor
        self.host = host
        self.model = model
        self.serial = serial
        self.source = source
    }
}

// MARK: - The dedup rule

extension DiscoveredDevice {
    /// One row per host, whichever probe earned it.
    ///
    /// The rule, stated — so that "SADP wins" is not an accident of arrival
    /// order and survives a probe being reordered, added, or removed:
    ///
    ///   1. Group by host: trimmed, case-folded, and bracket-insensitive for
    ///      an IPv6 literal (`[2001:db8::1]` and `2001:db8::1` are one host).
    ///   2. Within one host, an answer from a VENDOR-SPECIFIC probe beats an
    ///      answer from a generic one, regardless of order — a SADP reply and
    ///      a WS-Discovery ProbeMatches from the same camera produce ONE row,
    ///      sourced `sadp`.
    ///   3. Still tied (two vendor-specific answers, or two generic ones): the
    ///      earlier entry of `orderedSources` wins. Unlisted sources rank
    ///      after every listed one, among themselves by key.
    ///   4. Still tied (two replies from the SAME probe): the first arrival
    ///      wins.
    ///
    /// The winner is returned VERBATIM; fields are never merged across
    /// probes. A row whose `source` is `sadp` carries only facts from that
    /// SADP document. Merging a vendor answer's model with some other
    /// document's serial is how two devices behind one NAT, or a stale lease,
    /// become a config entry for a device that does not exist.
    ///
    /// - Parameter grouped: replies keyed by the probe that produced them,
    ///   each array in arrival order.
    /// - Parameter orderedSources: rule 3's preference order. Defaults to the
    ///   three probes this CLI ships.
    public static func dedup(
        _ grouped: [DiscoverySource: [DiscoveredDevice]],
        preferring orderedSources: [DiscoverySource] = DiscoverySource.all
    ) -> [DiscoveredDevice] {
        // Flattened once, so the loop below is O(replies) rather than
        // O(replies²) and rule 4 is literally "the first one seen".
        var replies: [DiscoveredDevice] = []
        for source in orderedSources { replies.append(contentsOf: grouped[source] ?? []) }
        for source in grouped.keys.filter({ !orderedSources.contains($0) }).sorted(by: { $0.key < $1.key }) {
            replies.append(contentsOf: grouped[source] ?? [])
        }

        struct Standing {
            var device: DiscoveredDevice
            /// Rule 3's rank: position in `orderedSources`, or one past the
            /// end for an unlisted source.
            var order: Int
            /// Rule 2, which outranks rule 3.
            var vendorSpecific: Bool
        }

        var best: [String: Standing] = [:]
        for reply in replies {
            let key = dedupKey(reply.host)
            let candidate = Standing(
                device: reply,
                order: orderedSources.firstIndex(of: reply.source) ?? orderedSources.count,
                vendorSpecific: reply.source.vendorSpecific)
            guard let incumbent = best[key] else {
                best[key] = candidate
                continue
            }
            // Strictly better, or nothing: equal on both rules keeps the
            // incumbent, which is exactly what rule 4 says.
            if candidate.vendorSpecific != incumbent.vendorSpecific {
                if candidate.vendorSpecific { best[key] = candidate }
            } else if candidate.order < incumbent.order {
                best[key] = candidate
            }
        }

        return best.values.sorted {
            let byHost = $0.device.host.localizedCaseInsensitiveCompare($1.device.host)
            if byHost == .orderedSame { return $0.device.source.key < $1.device.source.key }
            return byHost == .orderedAscending
        }
    }

    /// The host spelling `dedup` collapses on. Display keeps the operator- or
    /// wire-spelled original; only the KEY is normalised.
    static func dedupKey(_ host: String) -> String {
        var key = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.hasPrefix("["), key.hasSuffix("]"), key.count > 2 {
            key = String(key.dropFirst().dropLast())
        }
        return key
    }
}

// MARK: - The entry point

/// Ask the network what is out there, and return one row per host.
///
/// Read-only, credential-free, and it writes nothing — see the two
/// prohibitions at the top of this file. A quiet network is a NORMAL outcome:
/// an empty array, not a thrown error, and `vigil discover` turns that into
/// exit 0 with one line saying nothing answered.
///
/// The three probes run CONCURRENTLY and share `timeout`, so the wall clock is
/// roughly `timeout`, not three times it. Nothing here is injectable, and that
/// is deliberate: the tested surface is `parse` and `dedup`, both pure, and a
/// seam that only exists is a seam nobody exercises. The live path is
/// exercised by hand, by running the binary — which is the whole point of a
/// command whose only job is to ask a question out loud.
public func discover(timeout: Duration) async -> [DiscoveredDevice] {
    await withTaskGroup(of: [DiscoverySource: [DiscoveredDevice]].self) { group in
        group.addTask {
            let devices = await SADP.devices(timeout: timeout)
            return devices.isEmpty ? [:] : [.sadp: devices]
        }
        group.addTask {
            let devices = await WSDiscovery.devices(timeout: timeout)
            return devices.isEmpty ? [:] : [.wsDiscovery: devices]
        }
        group.addTask {
            var grouped: [DiscoverySource: [DiscoveredDevice]] = [:]
            for device in await Bonjour.devices(timeout: timeout) {
                grouped[device.source, default: []].append(device)
            }
            return grouped
        }
        var merged: [DiscoverySource: [DiscoveredDevice]] = [:]
        for await partial in group {
            for (source, devices) in partial {
                merged[source, default: []].append(contentsOf: devices)
            }
        }
        return DiscoveredDevice.dedup(merged)
    }
}

// MARK: - SADP: the document

/// Hikvision's own device-announcement protocol (SADP).
///
/// The document is flat — every field worth having is a direct child of
/// `<DiscoveryOutput>` — but the parse is namespace-agnostic on purpose:
/// firmware has been seen both with and without the `xmlns`, exactly as with
/// ISAPI's `DeviceInfo` document, and one parse should serve both.
///
/// ### Protocol provenance, stated because it is unverified
///
/// Neither UDP probe in this card has been exercised against real hardware —
/// 1.13 is the first task that points vigil at an operator's camera. What is
/// asserted here is the document SHAPE (published SADP conventions, and
/// cross-checked against the flat-field style
/// `Tests/Fixtures/hikvision/deviceInfo.xml` shows firmware to use). What is
/// NOT asserted is the group, the port, or the request envelope. Both live
/// paths therefore carry this note, and if a live run disagrees with them the
/// fix is a constant, never a parser.
public enum SADP {
    /// Parse a SADP reply.
    ///
    /// - Parameter peerHost: the source address of the datagram, formatted for
    ///   display. This becomes the device's `host`; the document's own `<ip>`
    ///   is deliberately NOT used for it, because a packet's peer address is
    ///   the one address this process actually saw traffic from. A later task
    ///   that cares about a multi-homed device can compare the two.
    /// - Returns: one device, or nil when there is no usable host to name.
    /// - Throws: `DiscoveryParseError.malformedXML` when the bytes are not
    ///   well-formed XML.
    public static func parse(_ data: Data, peerHost: String) throws -> DiscoveredDevice? {
        let host = peerHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }

        let visitor = SADPVisitor()
        try XMLSAX.parse(data, visitor: visitor)
        let found = visitor.found

        // No field is required: a SADP reply that names nothing beyond an
        // address is still a host worth showing, with model and serial nil.
        return DiscoveredDevice(vendor: .hikvision, host: host,
                                model: found.model, serial: found.serialNumber,
                                source: .sadp)
    }

    /// The request envelope: a query, and nothing else. No credential, no
    /// session, no retry, no caller.
    ///
    /// Private by design — see the prohibitions at the top of the file. A
    /// payload a caller could supply is a payload a caller could populate.
    static func request() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>\
        <DiscoveryOutput xmlns="http://www.hikvision.com/ver20/XMLSchema" version="2.0">\
        <isHttp>true</isHttp>\
        </DiscoveryOutput>
        """
    }
}

/// Flat, first-wins per element name. `<DiscoveryOutput>` carries no repeated
/// records, so no record-scoping is needed — contrast ISAPI's channel lists,
/// where first-wins without scoping is the bug 1.5 had to fix.
private final class SADPVisitor: XMLSAXVisitor {
    private(set) var found = SADPFields()

    func text(_ name: String, _ chars: String) {
        switch name {
        case "model": found.model = found.model ?? chars
        case "serialNumber": found.serialNumber = found.serialNumber ?? chars
        default: break
        }
    }
}

/// What SADP is asked to name. `host` is absent because `parse` takes it from
/// the wire, not from the document.
private struct SADPFields {
    var model: String?
    var serialNumber: String?
}

// MARK: - SADP: the socket

extension SADP {
    /// One round of SADP over UDP.
    ///
    /// Thin on purpose: no retries, no backoff, no credential, no writes, and
    /// no error escaping. A socket that cannot bind and a network with no
    /// cameras return the same empty array, because `discover` reports both
    /// as exit 0 and one line — and it is right to.
    public static func devices(timeout: Duration) async -> [DiscoveredDevice] {
        let socket = UDPSocketChannel(group: multicastGroup, port: 3702)
        var devices: [DiscoveredDevice] = []
        for reply in await socket.query(request(), timeout: timeout) {
            guard let device = try? parse(reply.bytes, peerHost: reply.peer) else { continue }
            devices.append(device)
        }
        return devices
    }

    /// The announcement group. See "Protocol provenance" — this constant is
    /// the thing to re-verify against a live device in 1.13.
    static let multicastGroup = "239.255.255.250"
}

// MARK: - The shared UDP path
//
// Defined once, here, and reused by `WSDiscovery`: both are UDP on a
// multicast group, so a second copy of the setup would be a second place to
// get endpoint reuse wrong.

/// One UDP datagram that came back, and who sent it.
struct UDPPeerReply: Sendable {
    let peer: String
    let bytes: Data
}

/// Send one fixed query to a multicast group; collect replies until the
/// deadline.
///
/// Endpoint reuse is on because SADP and WS-Discovery share a group and port:
/// two of these may be open at once, and a bind failure that kills one probe
/// must not kill the other.
///
/// `query` is internal, not public: the payload is supplied by this module's
/// own `request()` constants and by nothing else.
final class UDPSocketChannel: @unchecked Sendable {
    private let group: String
    private let port: UInt16

    init(group: String, port: UInt16) {
        self.group = group
        self.port = port
    }

    /// The bounded, non-throwing send-and-collect.
    ///
    /// The deadline is enforced between receives, with a small poll interval,
    /// rather than by cancelling a suspended continuation: a continuation
    /// resumed by a cancelled task is a crash, and the whole cost of doing it
    /// this way is that a network with nothing on it takes one extra poll.
    func query(_ query: String, timeout: Duration) async -> [UDPPeerReply] {
        guard let connection = Self.bind(group: group, port: port) else { return [] }
        defer { connection.cancel() }
        connection.start(queue: .global(qos: .userInitiated))

        connection.send(content: Data(query.utf8),
                        to: .hostPort(host: .init(group), port: .init(rawValue: port)),
                        completion: .contentProcessed { _ in })

        let deadline = ContinuousClock.now + timeout
        var replies: [UDPPeerReply] = []
        while ContinuousClock.now < deadline {
            guard let reply = await Self.receive(on: connection) else { break }
            if let reply { replies.append(reply) }
        }
        return replies
    }

    /// A socket that receives multicast has to subscribe to the group, which
    /// Network.framework does for a connection whose LOCAL endpoint is in it.
    /// A bind failure returns nil — a quiet network, not an error.
    private static func bind(group: String, port: UInt16, label: String) -> NWConnection? {
        var params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        params.requiredInterfaceType = nil
        _ = label // named at the call site; kept for a future `NWParameters.required`
        do {
            return try NWConnection(from: .hostPort(host: .init(group),
                                                   port: .init(rawValue: port)), using: params)
        } catch {
            return nil
        }
    }

    /// One datagram. `nil` means the socket is done (error or closed); a
    /// datagram whose peer cannot be named is skipped, not half-recorded.
    private static func receive(on connection: NWConnection) async -> UDPPeerReply?? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UDPPeerReply??, Never>) in
            let poll = DispatchTime.now() + .milliseconds(50)
            DispatchQueue.global().asyncAfter(deadline: poll) {
                connection.receiveMessage { content, endpoint, _, error in
                    if error != nil {
                        // A receive error on a shared multicast socket is an
                        // end-of-life event (interface down, group left), not
                        // a failure an operator can act on: stop listening.
                        continuation.resume(returning: nil)
                        return
                    }
                    if let content, let peer = peerName(endpoint) {
                        continuation.resume(returning: .some(UDPPeerReply(peer: peer, bytes: content)))
                    } else {
                        continuation.resume(returning: .some(nil))
                    }
                }
            }
        }
    }

    /// The peer as a display string: an IP literal where there is one, an
    /// IPv6 literal bracketed so a port could be appended to it later.
    static func peerName(_ endpoint: NWEndpoint?) -> String? {
        guard case let .hostPort(host, _)? = endpoint else { return nil }
        switch host {
        case .name(let name, _): return name
        case .ipv4(let address): return address.debugDescription
        case .ipv6(let address): return "[\(address.debugDescription)]"
        @unknown default: return nil
        }
    }
}

// MARK: - Namespace-agnostic SAX

protocol XMLSAXVisitor: AnyObject {
    /// Character data of the element that just closed — trimmed, non-empty.
    func text(_ name: String, _ chars: String)
    /// An attribute of an element that just opened, by LOCAL name.
    func attribute(_ name: String, _ value: String)
}

extension XMLSAXVisitor {
    func text(_ name: String, _ chars: String) {}
    func attribute(_ name: String, _ value: String) {}
}

final class XMLSAX: NSObject, XMLParserDelegate {
    private let visitor: XMLSAXVisitor
    private var buffer = ""

    init(visitor: XMLSAXVisitor) { self.visitor = visitor }

    /// Parse end to end. A visitor cannot throw out of this one — see
    /// `DiscoveryParseError` for why that is deliberate.
    static func parse(_ data: Data, visitor: XMLSAXVisitor) throws {
        let document = XMLSAX(visitor: visitor)
        let parser = XMLParser(data: data)
        parser.delegate = document
        if !parser.parse() {
            throw DiscoveryParseError.malformedXML(parser.parserError?.localizedDescription
                                                   ?? "unknown parser error")
        }
    }

    private func flush(_ name: String) {
        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = ""
        if !trimmed.isEmpty { visitor.text(name, trimmed) }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        buffer = ""
        for (key, value) in attributeDict { visitor.attribute(key, value) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        buffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        flush(elementName)
    }
}

/// A discovery document that could not be read.
///
/// Deliberately one case, and deliberately NOT the same type as
/// `VigilHikvision`'s 1.5 `ISAPIParseError`, which has four. Discovery parsing
/// has no opinions to carry: an unparseable advertisement is one answer among
/// many on a busy network, and the live path discards it rather than
/// reporting it. Named distinctly so the two never collide in a file that
/// imports both modules — which the `vigil` executable target does.
public enum DiscoveryParseError: Error, Equatable, CustomStringConvertible {
    case malformedXML(String)

    public var description: String {
        switch self {
        case .malformedXML(let detail): return "malformed XML: \(detail)"
        }
    }
}
