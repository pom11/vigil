import Foundation
import XCTest
@testable import VigilStream
import VigilCore
import VigilTestKit

/// 2.4 upstream ask #3: a public path from DESCRIBE to the SDP parameter
/// sets, so a consumer can build the `formatDescription` a VideoToolbox
/// session is created from without reading frames.
///
/// A slot answers with a `ProbedSlot` — profile plus, when the SDP carried
/// them, the sets — and the sweep moves the slot's sets onto the
/// channel's `mainParameterSets` / `subParameterSets`.
final class ParameterSetsTests: XCTestCase {

    /// One slot's answer sheet, sets included.
    private struct Sheet: RTSPSlotProbing {
        let slot: ProbedSlot
        func describe(base: String, streamID: String, username: String,
                      password: String, timeout: TimeInterval) async throws
            -> ProbedSlot {
            ProbedSlot(profile: StreamProfile(
                id: streamID,
                role: RTSPProbe.roleSuffix(of: Int(streamID) ?? 0),
                codec: slot.profile.codec,
                width: slot.profile.width, height: slot.profile.height, fps: 0),
                parameterSets: streamID == slot.profile.id ? slot.parameterSets : nil)
        }
    }

    private func device() -> DeviceConfig {
        DeviceConfig(id: "cam", vendor: .hikvision, host: "cam.example",
                     httpPort: 0, rtspPort: 554, tls: false,
                     username: "vigil", maxChannels: 1)
    }

    private func secrets() throws -> any SecretStore {
        let store = MemorySecretStore()
        try store.setPassword("pw", for: "cam")
        return store
    }

    func testSweptChannelCarriesTheSlotsParameterSets() async throws {
        let sps = Data([0x67, 0x42, 0x00])
        let pps = Data([0x68, 0xCE, 0x3C])
        let slot = ProbedSlot(
            profile: StreamProfile(id: "101", role: .main, codec: "h264",
                                   width: 1920, height: 1080, fps: 0),
            parameterSets: StreamParameterSets(sps: sps, pps: pps))
        let probe = RTSPProbe(slots: Sheet(slot: slot))

        let channels = try await probe.probeChannels(
            device: device(), secrets: secrets(), guard: LockoutGuard.scratch())

        XCTAssertEqual(channels.count, 1)
        XCTAssertEqual(channels[0].mainParameterSets,
                       StreamParameterSets(sps: sps, pps: pps),
                       "the sets ride out verbatim — no re-encode, no reorder")
        XCTAssertNil(channels[0].subParameterSets, "the empty slot invents nothing")
    }

    func testSlotWithoutParameterSetsStaysNil() async throws {
        // An SDP with no sprops is honest "not described", not empty sets:
        // an empty set would build a decoder that decodes nothing.
        let slot = ProbedSlot(profile: StreamProfile(
            id: "101", role: .main, codec: "h264", width: 640, height: 360, fps: 0))
        let probe = RTSPProbe(slots: Sheet(slot: slot))

        let channels = try await probe.probeChannels(
            device: device(), secrets: secrets(), guard: LockoutGuard.scratch())

        XCTAssertEqual(channels[0].main?.id, "101", "the probe still succeeds")
        XCTAssertNil(channels[0].mainParameterSets)
    }

    func testProductionMappingRefusesPartialSets() {
        let sps = Data([0x42, 0x01])
        let pps = Data([0x44, 0x01])
        XCTAssertNil(IPCamKitSlotProbe.parameterSets(vps: nil, sps: nil, pps: pps))
        XCTAssertNil(IPCamKitSlotProbe.parameterSets(vps: nil, sps: sps, pps: nil),
                     "a PPS without an SPS is not a describable stream")
        XCTAssertEqual(IPCamKitSlotProbe.parameterSets(vps: nil, sps: sps, pps: pps),
                       StreamParameterSets(sps: sps, pps: pps))
    }

    func testOrderedMatchesVideoToolboxSpelling() {
        let sps = Data([0x42, 0x01])
        let pps = Data([0x44, 0x01])
        // H.264: [SPS, PPS].
        XCTAssertEqual(StreamParameterSets(sps: sps, pps: pps).ordered, [sps, pps])
        // H.265: [VPS, SPS, PPS] — the 2.2 contract requires all three.
        let vps = Data([0x40, 0x01])
        XCTAssertEqual(StreamParameterSets(vps: vps, sps: sps, pps: pps).ordered,
                       [vps, sps, pps])
    }
}
