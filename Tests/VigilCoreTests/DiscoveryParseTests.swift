import XCTest
@testable import VigilCore

/// Task 1.12 — the parsing half of `vigil discover`.
///
/// Every case here is OFFLINE: fixtures on disk, no socket, no live network.
/// That is the plan's design, not a shortcut — the live send/receive path is
/// thin and is exercised by hand, by running the binary, and a test suite that
/// needed a camera to pass would not be run by anyone who has no camera.
///
/// ### What the two fixtures are
///
/// Both are SYNTHETIC. Every serial, model, hostname and address in them was
/// invented for this file; the addresses are from 192.0.2.0/24 and
/// 198.51.100.0/24, the RFC 5737 documentation ranges. A real SADP dump is a
/// map of somebody's network, so it must not be committed here — and a test
/// that only passes against a real dump would be a test of one network.
///
/// ### What is NOT tested, stated rather than implied
///
/// Nothing in `SADP.devices`, `WSDiscovery.devices` or `Bonjour.devices` runs
/// here. Those three open sockets and talk to `mDNSResponder`; no assertion can
/// be made about them from a sandbox with no network, and a test that
/// "verified" them would be verifying a mock. Their contract with the tested
/// code is one line each — parse the bytes, take the host from the wire — and
/// that line is what a hand run checks.
final class DiscoveryParseTests: XCTestCase {

    // MARK: - Fixture loading

    /// `Tests/Fixtures/discovery`, found by walking up to the directory that
    /// CONTAINS `Package.swift`.
    ///
    /// Never keyed on the checkout directory's name: a reviewer re-runs this
    /// from a fresh clone at a path nobody predicted. The loop stops AT the
    /// root without descending out of it — the shape 1.5's `ISAPIModelTests`
    /// established, and the shape this file first transcribed wrongly (one
    /// `deletingLastPathComponent()` too many, which resolved every fixture to
    /// `/Tests/...` and failed all twelve of them at load).
    private static let fixtureDirectory: URL = {
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while !FileManager.default.fileExists(
            atPath: url.appendingPathComponent("Package.swift").path
        ), url.pathComponents.count > 1 {
            url = url.deletingLastPathComponent()
        }
        return url.appendingPathComponent("Tests/Fixtures/discovery")
    }()

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Self.fixtureDirectory.appendingPathComponent(name))
    }

    // MARK: - SADP

    /// The SADP fixture, end to end.
    ///
    /// Note which address becomes `host`: the one passed in as the peer, NOT the
    /// document's `<ip>`. Both are 192.0.2.10 in the fixture, which is exactly
    /// why the assertion below is written against the argument — a fixture
    /// whose `<ip>` equals the expected host would pass even if the code read
    /// the document, which is the bug this pins.
    func testSADPFixtureYieldsVendorModelAndSerial() throws {
        let device = try XCTUnwrap(
            SADP.parse(try fixture("sadp_reply.xml"), peerHost: "198.51.100.7"))

        XCTAssertEqual(device.host, "198.51.100.7",
                       "host must be the datagram's peer, never the document's <ip>")
        XCTAssertEqual(device.model, "DS-SYNTH0000-T")
        XCTAssertEqual(device.serial, "SYNTHCAM00000A1B")
        XCTAssertEqual(device.vendor, .hikvision,
                       "a SADP answer is Hikvision's own protocol by definition")
        XCTAssertEqual(device.source, .sadp)
        XCTAssertEqual(device.source.key, "sadp")
        XCTAssertTrue(device.source.vendorSpecific)
    }

    /// The document's `<ip>` is present and is NOT the host.
    ///
    /// Split out from the case above so a failure names the two causes apart.
    func testSADPIgnoresTheDocumentsOwnAddressForHost() throws {
        let device = try XCTUnwrap(
            SADP.parse(try fixture("sadp_reply.xml"), peerHost: "203.0.113.9"))
        XCTAssertEqual(device.host, "203.0.113.9")
        XCTAssertNotEqual(device.host, "192.0.2.10",
                          "192.0.2.10 is the fixture's <ip>; the wire peer wins")
    }

    /// No peer address means no row at all.
    ///
    /// A reply we cannot attribute is not a device; showing it would put an
    /// empty cell in a table whose every other column is actionable.
    func testSADPWithoutAPeerHostYieldsNothing() throws {
        XCTAssertNil(try SADP.parse(try fixture("sadp_reply.xml"), peerHost: "   "))
    }

    func testSADPMalformedBytesThrow() throws {
        XCTAssertThrowsError(try SADP.parse(Data("<SADP><model>".utf8),
                                            peerHost: "192.0.2.10"))
    }

    // MARK: - WS-Discovery

    /// The WS-Discovery fixture, end to end.
    ///
    /// `serial` is nil, and that is the correct answer rather than a gap:
    /// WS-Discovery's standard fields are Types, Scopes, XAddrs and
    /// MetadataVersion, and none of them is a serial number. Reading one out of
    /// a vendor extension block would make this parser's output depend on
    /// which vendor's extension happened to be present — see the note on
    /// `WSDiscovery.parse`.
    func testWSProbeMatchFixtureYieldsScopeModelAndVendor() throws {
        let devices = try WSDiscovery.parse(try fixture("ws_probematch.xml"),
                                            peerHost: "198.51.100.21")
        XCTAssertEqual(devices.count, 1)

        let device = try XCTUnwrap(devices.first)
        XCTAssertEqual(device.host, "198.51.100.21")
        XCTAssertEqual(device.model, "AXIS-SYNTH-M0000",
                       "model comes from the `hardware` scope")
        XCTAssertNil(device.serial, "WS-Discovery has no serial field; none is invented")
        XCTAssertEqual(device.vendor, .axis,
                       "from the `manufacturer` scope, which is a claim, not a guess")
        XCTAssertEqual(device.source, .wsDiscovery)
        XCTAssertEqual(device.source.key, "ws-discovery")
        XCTAssertFalse(device.source.vendorSpecific,
                       "WS-Discovery is a shared standard: it loses the dedup to a vendor's own")
    }

    /// `<XAddrs>` carries an address, and it is not used.
    ///
    /// The fixture's XAddrs host is deliberately a DIFFERENT TEST-NET address
    /// from the peer, so this fails if the parser ever prefers the document.
    func testWSTakesHostFromThePeerNotFromXAddrs() throws {
        let devices = try WSDiscovery.parse(try fixture("ws_probematch.xml"),
                                            peerHost: "203.0.113.44")
        let device = try XCTUnwrap(devices.first)
        XCTAssertEqual(device.host, "203.0.113.44")
        XCTAssertFalse(device.host.contains("198.51.100"),
                       "198.51.100.21 is only in the fixture's XAddrs")
    }

    /// A SOAP envelope with no `<ProbeMatch>` is an empty answer, not a failure.
    func testWSWithoutAnyProbeMatchIsAnEmptyAnswer() throws {
        let envelope = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
        <s:Body><d:ProbeMatches xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery"/>
        </s:Body></s:Envelope>
        """
        XCTAssertEqual(try WSDiscovery.parse(Data(envelope.utf8),
                                             peerHost: "192.0.2.10"), [])
    }

    /// A bare substring is not a vendor.
    ///
    /// The regression this pins: an earlier draft scanned the whole raw scope
    /// list for "axis", so a location scope naming a road named an Axis camera,
    /// and `discover` would have hinted `--vendor axis` for a Hikvision.
    func testWSDoesNotInventAVendorFromAnUnrelatedScope() throws {
        let envelope = """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://www.w3.org/2003/05/soap-envelope">
        <s:Body>
        <d:ProbeMatches xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery">
        <d:ProbeMatch>
        <a:EndpointReference xmlns:a="http://schemas.xmlsoap.org/ws/2004/08/addressing">
        <a:Address>urn:uuid:1</a:Address></a:EndpointReference>
        <d:Scopes>onvif://www.onvif.org/location/Axis+Junction onvif://www.onvif.org/hardware/Whatever-9</d:Scopes>
        </d:ProbeMatch>
        </d:ProbeMatches>
        </s:Body></s:Envelope>
        """
        let device = try XCTUnwrap(
            try WSDiscovery.parse(Data(envelope.utf8), peerHost: "192.0.2.10").first)
        XCTAssertNil(device.vendor, "a road is not a manufacturer")
        XCTAssertEqual(device.model, "Whatever-9", "the rest of the scope still parses")
    }

    // MARK: - The dedup rule

    /// THE interesting case: one camera, two protocols, one row — and the
    /// vendor-specific row is the one that survives.
    ///
    /// Asserted BOTH ways, and in BOTH arrival orders:
    ///   - exactly one row for the host (not two, not zero)
    ///   - the surviving `source` is `sadp`
    ///
    /// The second order is not decoration. "Vendor source wins" has to be a
    /// property of the rule, not a consequence of SADP happening to answer
    /// first, and the only way to tell those apart is to reverse the arrivals.
    func testDedupByHostPrefersVendorSource() throws {
        let host = "192.0.2.10"
        let sadp = try XCTUnwrap(SADP.parse(try fixture("sadp_reply.xml"), peerHost: host))
        let ws = try XCTUnwrap(WSDiscovery.parse(try fixture("ws_probematch.xml"),
                                                peerHost: host).first)

        // Setup honesty: the two fixtures must actually disagree, or the
        // assertion below could pass with either source winning.
        XCTAssertNotEqual(sadp.model ?? "", ws.model ?? "",
                          "the fixtures need different models, or the winner is unobservable")

        // SADP arrives first.
        let firstSADP = DiscoveredDevice.dedup([.sadp: [sadp], .wsDiscovery: [ws]])
        XCTAssertEqual(firstSADP.count, 1, "one host answered twice, so: one row")
        XCTAssertEqual(firstSADP.first?.source, .sadp, "the vendor's own answer wins")
        XCTAssertEqual(firstSADP.first?.model, "DS-SYNTH0000-T")
        XCTAssertEqual(firstSADP.first?.serial, "SYNTHCAM00000A1B")

        // WS-Discovery arrives first. Same answer, because the rule is not order.
        let firstWS = DiscoveredDevice.dedup([.wsDiscovery: [ws], .sadp: [sadp]])
        XCTAssertEqual(firstWS.count, 1)
        XCTAssertEqual(firstWS.first?.source, .sadp,
                       "arrival order must not decide this; the stated rule does")
        XCTAssertEqual(firstWS.first?.model, "DS-SYNTH0000-T",
                       "the winner is returned verbatim, never merged with the loser")
    }

    /// Two DIFFERENT hosts are two rows.
    ///
    /// The dedup must not over-fire: the same parser, run on two hosts, is the
    /// only thing that distinguishes "collapse a repeat" from "collapse
    /// everything".
    func testDedupKeepsDistinctHostsApart() throws {
        let sadpA = try XCTUnwrap(SADP.parse(try fixture("sadp_reply.xml"),
                                             peerHost: "192.0.2.10"))
        let sadpB = try XCTUnwrap(SADP.parse(try fixture("sadp_reply.xml"),
                                             peerHost: "192.0.2.11"))
        let rows = DiscoveredDevice.dedup([.sadp: [sadpA, sadpB]])
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.map(\.host), ["192.0.2.10", "192.0.2.11"],
                       "sorted by host, so the table order is stable across runs")
    }

    /// An IPv6 literal in two spellings is one host.
    func testDedupCollapsesBareAndBracketedIPv6() {
        let source = DiscoverySource(key: "sadp", vendorSpecific: true)
        let rows = DiscoveredDevice.dedup([source: [
            DiscoveredDevice(vendor: .hikvision, host: "2001:DB8::1", model: nil,
                             serial: nil, source: source),
            DiscoveredDevice(vendor: .hikvision, host: "[2001:db8::1]", model: nil,
                             serial: nil, source: source),
        ]])
        XCTAssertEqual(rows.count, 1)
    }

    /// Rule 3: two GENERIC answers for one host, and neither is more specific.
    ///
    /// Then the declared preference order decides, NOT arrival: Bonjour is
    /// listed ahead of WS-Discovery, and the case asserts that holding when WS
    /// was received first.
    func testDedupBreaksATieOnDeclaredOrderNotArrival() {
        let host = "203.0.113.30"
        let bonjour = DiscoveredDevice(vendor: nil, host: host, model: "Synth-Cam-9",
                                       serial: nil, source: .bonjour("_http._tcp"))
        let ws = DiscoveredDevice(vendor: nil, host: host, model: "Scope-Names-Cam",
                                  serial: nil, source: .wsDiscovery)

        let rows = DiscoveredDevice.dedup([.wsDiscovery: [ws], .bonjour("_http._tcp"): [bonjour]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.source.key, "bonjour(_http._tcp)",
                       "both are generic, so the declared order decides")
    }

    /// Rule 4: two replies from the SAME probe keep the first arrival.
    ///
    /// This is the one place arrival order is allowed to matter, and it is
    /// asserted as such — a repeated multicast of the same document is normal,
    /// and picking its second copy would make the table flicker between runs.
    func testDedupSameProbeTwiceKeepsFirstArrival() {
        let source = DiscoverySource(key: "sadp", vendorSpecific: true)
        let rows = DiscoveredDevice.dedup([source: [
            DiscoveredDevice(vendor: .hikvision, host: "203.0.113.5", model: "FIRST",
                             serial: nil, source: source),
            DiscoveredDevice(vendor: .hikvision, host: "203.0.113.5", model: "SECOND",
                             serial: nil, source: source),
        ]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.model, "FIRST")
    }

    /// An unknown responder is a row, not a discard.
    ///
    /// `vendor` nil with `source` naming where it came from is the whole point
    /// of the optional: the operator decides, `discover` does not.
    func testDedupKeepsAnUnknownVendorAsARow() {
        let source = DiscoverySource(key: "ws-discovery", vendorSpecific: false)
        let rows = DiscoveredDevice.dedup([source: [
            DiscoveredDevice(vendor: nil, host: "198.51.100.99", model: nil,
                             serial: nil, source: source)]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.vendor)
        XCTAssertEqual(rows.first?.source.key, "ws-discovery")
    }

    /// Nothing in, nothing out — and no error.
    func testDedupOfNoRepliesIsEmpty() {
        XCTAssertEqual(DiscoveredDevice.dedup([:]), [])
    }

    // MARK: - Bonjour naming
    //
    // The pure half of the third probe: no socket, no responder, just the
    // naming rules. `Bonjour.devices(timeout:)` itself is not exercised here —
    // see the class comment for why.

    /// The TXT record's `model=` outranks the instance name.
    func testBonjourTXTModelOutranksTheInstanceName() {
        let device = Bonjour.device(serviceType: "_hikvision._tcp",
                                    instance: "Front door",
                                    host: "synth-cam-01.local.", port: 80,
                                    txt: ["model": "DS-SYNTH0000-T"])
        XCTAssertEqual(device.model, "DS-SYNTH0000-T",
                       "an instance name is a human's label, not a model")
        XCTAssertEqual(device.host, "synth-cam-01.local",
                       "the DNS-SD trailing dot is not something anyone types")
        XCTAssertEqual(device.source.key, "bonjour(_hikvision._tcp)")
    }

    /// No TXT model means the instance name, and that is reported honestly.
    func testBonjourFallsBackToTheInstanceName() {
        let device = Bonjour.device(serviceType: "_http._tcp", instance: "Synth gate cam",
                                    host: "gate.local.", port: 8080, txt: [:])
        XCTAssertEqual(device.model, "Synth gate cam")
        XCTAssertNil(device.serial)
        XCTAssertEqual(device.host, "gate.local:8080",
                       "a non-default port is the fact the operator needs to add it")
        XCTAssertNil(device.vendor, "an instance name is never a vendor")
    }

    /// A generic service type is NOT a vendor, whichever device answers it.
    func testBonjourGenericTypeNeverNamesAVendor() {
        let device = Bonjour.device(serviceType: "_http._tcp", instance: "Synth",
                                    host: "cam.local.", port: 80,
                                    txt: ["manufacturer": "Axis Communications"])
        XCTAssertEqual(device.vendor, .axis, "an exact manufacturer TXT value counts")
        let bare = Bonjour.device(serviceType: "_http._tcp", instance: "AXIS M-SYNTH",
                                  host: "cam.local.", port: 80, txt: [:])
        XCTAssertNil(bare.vendor, "\"AXIS\" typed into an instance name is not a vendor")
    }

    /// TXT framing survives what a device can send.
    func testBonjouptxtFramingSurvivesMalformedBytes() {
        // A trailing string whose length overruns the buffer, and a zero
        // length in the middle: both stop the parse rather than read past the
        // end, and what was read before them is kept.
        let bytes: [UInt8] = Array("model=DS-SYNTH0000-T".utf8)
        var framed = [UInt8(bytes.count)] + bytes
        framed += [0]
        framed += [99] + Array("model=OTHER".utf8)

        let pairs = Bonjour.txtRecord(Bonjour.split(bytes: framed))
        XCTAssertEqual(pairs["model"], "DS-SYNTH0000-T", "first value wins, and nothing overruns")
    }
}
