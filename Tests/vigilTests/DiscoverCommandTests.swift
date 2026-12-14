import Foundation
import XCTest
@testable import vigil
import VigilCore
import VigilTestKit

// Task 1.12 — `vigil discover`, the command half.
//
// Nothing here touches a wire: every case injects the rows the probe WOULD
// have heard. That is the point — the live path is one function
// (`VigilCore.discover`), exercised by hand against the binary (the card's
// empty-result run), while the rendering, the hint shape, and the
// exit-0-on-empty rule are all testable as pure functions of the rows.
//
// Every host is TEST-NET or an invented .local name; every serial and model
// string is invented. `LockoutGuard.scratch()` never appears because this
// command has no guard to make — there is no credential to reject.
final class DiscoverCommandTests: XCTestCase {

    // MARK: - Capture harness

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        var all: String { lock.lock(); defer { lock.unlock() }; return items.joined(separator: "\n") }
        var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return items.isEmpty }
    }

    private func capturing(_ body: (Lines, Lines) async -> Void) async -> (out: String, err: String) {
        let o = Lines(), e = Lines()
        await body(o, e)
        return (o.all, e.all)
    }

    private func output(json: Bool, _ o: Lines, _ e: Lines) -> Output {
        Output(json: json, sink: { o.append($0) }, errorSink: { e.append($0) })
    }

    /// Runs the runner with an injected scan result — the whole seam in one line.
    private func runScan(_ devices: [DiscoveredDevice], json: Bool = false,
                         seconds: Double = 3.0) async -> (out: String, err: String) {
        await capturing { o, e in
            let rows = await DiscoveryRunner(probe: { _ in devices })
                .run(seconds: seconds, output: output(json: json, o, e))
            XCTAssertEqual(rows.count, devices.count)
        }
    }

    // MARK: - Rows (synthetic, TEST-NET only)

    private var sadpRow: DiscoveredDevice {
        DiscoveredDevice(vendor: .hikvision, host: "198.51.100.7",
                         model: "DS-SYNTH0000-T", serial: "SYNTHCAM00000A1B", source: .sadp)
    }
    private var wsRow: DiscoveredDevice {
        DiscoveredDevice(vendor: .axis, host: "198.51.100.21",
                         model: "AXIS-SYNTH-M0000", serial: nil, source: .wsDiscovery)
    }
    private var unknownRow: DiscoveredDevice {
        DiscoveredDevice(vendor: nil, host: "synth-box.local",
                         model: nil, serial: nil, source: .bonjour("_http._tcp"))
    }

    // MARK: - Empty is a normal outcome

    func testEmptyScanPrintsQuietLineAndReturnsNoRows() async {
        let r = await runScan([])
        XCTAssertTrue(r.out.contains("no device answered within 3.0 s"), r.out)
        XCTAssertTrue(r.out.contains("normal outcome"), "empty must be named normal, got: \(r.out)")
        XCTAssertTrue(r.out.contains("Nothing was added"), r.out)
        XCTAssertTrue(r.err.isEmpty, "a quiet network is not an error: \(r.err)")
    }

    func testEmptyScanJSONIsExplicitEmptyArray() async {
        let r = await runScan([], json: true)
        let doc = try! JSONSerialization.jsonObject(with: Data(r.out.utf8)) as! [String: Any]
        XCTAssertEqual((doc["devices"] as? [Any])?.count, 0)
    }

    // MARK: - Table and hint

    func testTableRendersEachRowWithAddHint() async {
        let r = await runScan([sadpRow, wsRow])
        let out = r.out
        XCTAssertTrue(out.contains("198.51.100.7"), out)
        XCTAssertTrue(out.contains("hikvision"), out)
        XCTAssertTrue(out.contains("DS-SYNTH0000-T"), out)
        XCTAssertTrue(out.contains("SYNTHCAM00000A1B"), out)
        XCTAssertTrue(out.contains("sadp"), out)
        XCTAssertTrue(out.contains("ws-discovery"), out)
        XCTAssertTrue(out.contains("2 device(s) answered"), out)
        XCTAssertTrue(out.contains("vigil added nothing"), out)
        // Two rows, two hints — each naming its own host and vendor.
        let hints = out.split(separator: "\n").filter { $0.contains("add with: vigil device add ") }
        XCTAssertEqual(hints.count, 2, out)
        XCTAssertTrue(hints[0].contains("--vendor hikvision --host 198.51.100.7"), hints[0].description)
        XCTAssertTrue(hints[1].contains("--vendor axis --host 198.51.100.21"), hints[1].description)
    }

    func testUnknownVendorRowKeepsPlaceholders() async {
        let r = await runScan([unknownRow])
        XCTAssertTrue(r.out.contains("—"), "nil model/serial render as em-dash, not blank: \(r.out)")
        XCTAssertTrue(r.out.contains("--vendor <hikvision|axis>"), r.out)
        // No serial: the suggested id comes from the host, dots folded to dashes.
        XCTAssertTrue(r.out.contains("vigil device add synth-box-local "), r.out)
    }

    func testHintNeverCarriesCredentialOrConfigValues() async {
        // The exact copyable line for the SADP row — checked flag by flag,
        // because this is the one string discover hands the operator, and a
        // credential (or a guessed user) smuggled into a hint gets typed
        // into a shell without being read.
        let hint = DiscoverHint.addCommand(for: sadpRow)
        let tail = "--user <user> --password-stdin"
        XCTAssertTrue(hint.hasSuffix(tail), hint)
        let flags = hint.split(separator: " ").filter { $0.hasPrefix("--") }.map(String.init)
        XCTAssertEqual(flags, ["--vendor", "--host", "--user", "--password-stdin"], hint)
        XCTAssertTrue(hint.contains("--vendor hikvision"), hint)
        // The only token after "--user" may be the literal placeholder; the
        // password flag is stdin-fed and therefore takes NO value at all.
        let parts = hint.split(separator: " ").map(String.init)
        guard let userIdx = parts.firstIndex(of: "--user") else { return XCTFail(hint) }
        XCTAssertEqual(parts[userIdx + 1], "<user>", parts.description)
    }

    // MARK: - Suggested ids

    func testSuggestedIDFollowsDeviceIDPattern() {
        let ok = "^[a-z0-9][a-z0-9-]{0,31}$"   // VigilConfig.deviceIdPattern, restated for the assertion
        let serialID = DiscoverHint.suggestedID(for: sadpRow)
        XCTAssertNotNil(serialID.range(of: ok, options: .regularExpression), serialID)
        XCTAssertEqual(serialID, "synthcam00000a1b")

        let messy = DiscoveredDevice(vendor: .axis, host: "198.51.100.22",
                                     model: nil, serial: "  Acme/Cam:001-- ", source: .wsDiscovery)
        let messyID = DiscoverHint.suggestedID(for: messy)
        XCTAssertNotNil(messyID.range(of: ok, options: .regularExpression), messyID)
        XCTAssertEqual(messyID, "acme-cam-001")

        let empty = DiscoveredDevice(vendor: nil, host: "198.51.100.23",
                                     model: nil, serial: "::--", source: .wsDiscovery)
        XCTAssertEqual(DiscoverHint.suggestedID(for: empty).range(of: ok, options: .regularExpression) != nil
                       || DiscoverHint.suggestedID(for: empty) == "<id>", true)
    }

    // MARK: - JSON payload

    func testJSONPayloadHasAllSixKeysWithExplicitNulls() async throws {
        let r = await runScan([sadpRow, wsRow, unknownRow], json: true)
        let doc = try JSONSerialization.jsonObject(with: Data(r.out.utf8)) as! [String: Any]
        let devices = doc["devices"] as! [[String: Any]]
        XCTAssertEqual(devices.count, 3)
        let keys = ["vendor", "host", "model", "serial", "source", "add_command"]
        for row in devices {
            for key in keys {
                XCTAssertTrue(row.keys.contains(key), "every row carries every key: \(row.keys.sorted())")
            }
        }
        XCTAssertEqual(devices[0]["source"] as? String, "sadp")           // a string, per the plan
        XCTAssertEqual(devices[0]["vendor"] as? String, "hikvision")
        XCTAssertTrue(devices[1]["serial"] is NSNull, "ws row has no serial — explicit null, not omission")
        XCTAssertTrue(devices[2]["vendor"] is NSNull)
        XCTAssertTrue((devices[2]["add_command"] as! String).contains("--vendor <hikvision|axis>"))
    }

    // MARK: - Dedup survives the command layer

    func testDedupedScanRendersOneRowSourcedSADP() async {
        // The same camera answering SADP and WS-Discovery, arriving through the
        // REAL dedup rule, then rendered: one row, vendor facts, sourced sadp.
        let wsTwin = DiscoveredDevice(vendor: .axis, host: "198.51.100.7",
                                      model: "onvif-thing", serial: nil, source: .wsDiscovery)
        let merged = DiscoveredDevice.dedup([.sadp: [sadpRow], .wsDiscovery: [wsTwin]])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged[0].source.key, "sadp")
        let r = await runScan(merged)
        let hints = r.out.split(separator: "\n").filter { $0.contains("add with: vigil") }
        XCTAssertEqual(hints.count, 1, r.out)
        XCTAssertTrue(r.out.contains("hikvision"), r.out)
        XCTAssertFalse(r.out.contains("onvif-thing"), "no field merge across probes: \(r.out)")
    }

    // MARK: - The usage guard (2), pinned offline

    func testTimeoutGuardRange() {
        XCTAssertNotNil(VigilCommand.Discover.timeoutError(0))
        XCTAssertNotNil(VigilCommand.Discover.timeoutError(-1))
        XCTAssertNotNil(VigilCommand.Discover.timeoutError(61))
        XCTAssertNil(VigilCommand.Discover.timeoutError(0.1))
        XCTAssertNil(VigilCommand.Discover.timeoutError(3.0))
        XCTAssertNil(VigilCommand.Discover.timeoutError(60))
    }
}
