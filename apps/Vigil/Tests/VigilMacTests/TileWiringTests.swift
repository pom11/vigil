import Foundation
import XCTest
import VigilCore
import VigilStream
@testable import VigilMac

/// 2.4c seam teeth, streaming side: the production `HubTileStreaming`
/// over a REAL `StreamHub` (not a sheet) driven by an app-local scripted
/// `StreamSource` — the 1.6b FakeRTSP pattern, kept in-process so no
/// test ever opens a socket to anywhere.
///
/// Guards are always `LockoutGuard(fileURL:)` under the sandbox temp
/// dir: the shared file is production's memory, never a test's.
@MainActor
final class HubTileStreamingTests: XCTestCase {
    private func tempGuard() throws -> (LockoutGuard, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-lockout-\(UUID().uuidString).json")
        return (LockoutGuard(fileURL: url), url)
    }

    private func importedStore() -> MemorySecretStore {
        let store = MemorySecretStore()
        try? store.setPassword("stored-before-any-wire", for: testDevice().id)
        return store
    }

    // Teeth #1: samples cross the production seam, byte for byte, from
    // the scripted source THROUGH the real hub. Frames delivered must
    // be > 0 — that is the card's bar for "wired".
    func testProductionStreamingDeliversFramesFromTheScriptedSource() async throws {
        let guardPair = try tempGuard()
        defer { try? FileManager.default.removeItem(at: guardPair.1) }
        let hub = StreamHub(secrets: importedStore(), lockout: guardPair.0,
                            makeSource: { ScriptedSource(samplesPerAttempt: 6) })
        let streaming = HubTileStreaming(hub: hub)
        let profile = testProfile()

        let feed = try await streaming.start(device: testDevice(), profile: profile)

        // Fan-out law (1.1, read from the source): a consumer that is
        // not parked simply MISSES the live sample — no replay, no
        // backlog. So the fixture paces its script (20 ms apart, well
        // beyond a park) and the test reads as samples arrive. The
        // law asserted is the seam's: every sample is a scripted
        // access unit, whole, strictly ordered, flags intact.
        var got: [TileSample] = []
        for _ in 0 ..< 3 {
            guard let sample = await feed.next() else { break }
            got.append(sample)
        }
        XCTAssertEqual(got.count, 3, "the production path delivered no frames")
        XCTAssertEqual(Set(got.map(\.data.count)), [7], "a sample crossed altered")
        let tags = got.map { $0.data[6] }
        XCTAssertEqual(Array(zip(tags, tags.dropFirst())).allSatisfy({ $0.1 == $0.0 + 1 }), true,
                       "the window across the seam was not strictly +1: \(tags)")
        XCTAssertEqual(got.map(\.isKeyframe), got.map { $0.data[6] == 0 },
                       "keyframe flag lost across the seam")
        XCTAssertEqual(got.map(\.codec), got.map { _ in "h264" })

        // The stale path's ack, through the production map: a real stats
        // count, keyed by the hub's own identity.
        let key = TileStreamKey(deviceId: testDevice().id, streamId: profile.id)
        let counted = await streaming.sampleCount(key: key)
        XCTAssertNotNil(counted)
        XCTAssertGreaterThanOrEqual(counted ?? 0, 3)

        await streaming.stopAll()
        let gone = await streaming.sampleCount(key: key)
        XCTAssertNil(gone, "a stopped session still reported stats")
        await feed.finish()   // idempotent after stopAll; must not crash
    }

    // Mapping #1: the hub's pre-connect missing-credential, onto the
    // seam's own case — nothing sent, nothing marked.
    func testMissingCredentialMapsToTheSeamCaseNothingSent() async throws {
        let guardPair = try tempGuard()
        defer { try? FileManager.default.removeItem(at: guardPair.1) }
        let hub = StreamHub(secrets: MemorySecretStore(), lockout: guardPair.0,
                            makeSource: { ScriptedSource(samplesPerAttempt: 0) })
        let streaming = HubTileStreaming(hub: hub)

        do {
            _ = try await streaming.start(device: testDevice(), profile: testProfile())
            XCTFail("an empty store let a session start")
        } catch let error as TileStartError {
            XCTAssertEqual(error, .missingCredential(deviceId: testDevice().id))
        }
    }

    // Mapping #2: a fresh auth refusal — the hub writes the guard BEFORE
    // it throws, so the seam's `.credentialRejected` is the truth, and
    // the guard file proves the write.
    func testAuthRefusalMapsToCredentialRejectedAndWritesTheGuard() async throws {
        let guardPair = try tempGuard()
        defer { try? FileManager.default.removeItem(at: guardPair.1) }
        let hub = StreamHub(secrets: importedStore(), lockout: guardPair.0,
                            makeSource: { ScriptedSource(failAuth: true) })
        let streaming = HubTileStreaming(hub: hub)

        do {
            _ = try await streaming.start(device: testDevice(), profile: testProfile())
            XCTFail("a refusing source let a session start")
        } catch let error as TileStartError {
            XCTAssertEqual(error, .credentialRejected(deviceId: testDevice().id))
        }
        let rejected = await guardPair.0.isRejected(testDevice().id)
        XCTAssertTrue(rejected, "the refusal did not reach the guard")
    }
}

/// 2.4c plan teeth: the production provider over a REAL `RTSPProbe`
/// whose per-slot seam is scripted (the probe's own 1.6c discipline —
/// `RTSPSlotProbing` exists precisely so no test dial is real).
@MainActor
final class RTSPProbePlanProviderTests: XCTestCase {
    private func provider(store: MemorySecretStore, slots: ScriptedSlots,
                          guard gate: LockoutGuard) -> RTSPProbePlanProvider {
        RTSPProbePlanProvider(secrets: store, lockout: gate,
                              probe: RTSPProbe(slots: slots, timeout: 0.2))
    }

    func testPlanComesFromTheProbeSubWinsAndCarriesParameterSets() async throws {
        let store = MemorySecretStore()
        try? store.setPassword("stored-before-any-wire", for: testDevice().id)
        let slots = ScriptedSlots()
        let (gate, url) = try tempGuard()
        defer { try? FileManager.default.removeItem(at: url) }

        let plan = try await provider(store: store, slots: slots, guard: gate)
            .plan(for: testDevice())

        // Sub wins: the 102 answer, not the 101 one, and with it the
        // SDP parameter sets the decoder will be described from.
        XCTAssertEqual(plan.profile.id, "102")
        XCTAssertEqual(plan.profile.role, .sub)
        XCTAssertEqual(plan.parameterSets?.sps, slots.subParameterSets.sps)
        XCTAssertEqual(plan.parameterSets?.pps, slots.subParameterSets.pps)
        XCTAssertEqual(slots.describeCount, 2, "one main + one sub describe, no retries")
    }

    func testPlanWithoutAnyStreamIsAConfigSentenceNotASpinner() async throws {
        let store = MemorySecretStore()
        try? store.setPassword("stored-before-any-wire", for: testDevice().id)
        let slots = ScriptedSlots(allEmpty: true)
        let (gate, url) = try tempGuard()
        defer { try? FileManager.default.removeItem(at: url) }

        do {
            _ = try await provider(store: store, slots: slots, guard: gate)
                .plan(for: testDevice())
            XCTFail("a device with no video produced a plan")
        } catch let error as TileStartError {
            guard case .invalidConfig(let deviceId, _) = error else {
                return XCTFail("expected invalidConfig, got \(error)")
            }
            XCTAssertEqual(deviceId, testDevice().id)
        }
    }

    func testPlanWithoutCredentialIsNothingSent() async throws {
        let (gate, url) = try tempGuard()
        defer { try? FileManager.default.removeItem(at: url) }
        let slots = ScriptedSlots()

        do {
            _ = try await provider(store: MemorySecretStore(), slots: slots, guard: gate)
                .plan(for: testDevice())
            XCTFail("an empty store produced a plan")
        } catch let error as TileStartError {
            XCTAssertEqual(error, .missingCredential(deviceId: testDevice().id))
        }
        XCTAssertEqual(slots.describeCount, 0, "a missing secret still reached a slot request")
    }

    private func tempGuard() throws -> (LockoutGuard, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vigil-plan-guard-\(UUID().uuidString).json")
        return (LockoutGuard(fileURL: url), url)
    }
}

/// 2.4c relay: the mailbox's own two words — a delivered frame is the
/// one read back, and the nudge fires (outside the lock, by contract).
final class DecodedFrameRelayTests: XCTestCase {
    func testDeliverReplacesTheSlotAndNudgesOncePerFrame() throws {
        let relay = DecodedFrameRelay()
        let fired = ManagedAtomic()

        relay.installArrivedHandler(owner: NSObject()) { fired.bump() }
        let first = try TileDecodeHarness.patternFrame(width: 8, height: 8, seed: 1)
        let second = try TileDecodeHarness.patternFrame(width: 8, height: 8, seed: 2)

        relay.deliver(first)
        relay.deliver(second)

        // Identity by base address, not by `===`: CF-managed pixel
        // buffers answer pointer identity poorly in Swift, and 2.2
        // already proved `GetBaseAddress` needs the lock around it.
        func base(_ buffer: CVPixelBuffer?) -> UnsafeMutableRawPointer? {
            guard let buffer else { return nil }
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            return CVPixelBufferGetBaseAddress(buffer)
        }
        XCTAssertEqual(base(relay.latestFrame()), base(second),
                       "the slot kept a superseded frame")
        XCTAssertNotNil(base(relay.latestFrame()))
        XCTAssertEqual(fired.count, 2, "one nudge per frame is the contract")
    }
}

// MARK: - Scripted source (the FakeRTSP pattern, app-local, in-process)

/// A `VigilStream.StreamSource` that opens nothing: `connect` records an
/// attempt (and can refuse), `samples()` replays a fixed script, `close`
/// is a no-op. This is the ONLY source any app test ever builds — the
/// real `IPCamKitStreamSource` never appears in a test here.
final class ScriptedSource: StreamSource, @unchecked Sendable {
    private let lock = NSLock()
    private var attempts = 0
    private let perAttempt: Int
    private let failAuth: Bool

    init(samplesPerAttempt: Int = 3, failAuth: Bool = false) {
        self.perAttempt = samplesPerAttempt
        self.failAuth = failAuth
    }

    var connectAttempts: Int {
        lock.lock(); defer { lock.unlock() }
        return attempts
    }

    func connect(base: String, streamId: String, username: String,
                 password: String) async throws {
        noteConnectAttempt()   // NSLock is noasync-unavailable: sync body does the locking
        if failAuth { throw StreamError.authRejected(deviceId: "cam-1") }
    }

    private func noteConnectAttempt() {
        lock.lock(); attempts += 1; lock.unlock()
    }

    func samples() -> ErasedSampleIterator {
        eraseSamples(Scripted(total: perAttempt))
    }

    func close() async {}

    fileprivate struct Scripted: AsyncIteratorProtocol {
        let total: Int
        var emitted = 0

        mutating func next() async throws -> Sample? {
            guard emitted < total else { return nil }
            // Paced: a live source dribbles; a fixture that dumps 6
            // samples in one loop iteration tests the fan-out's drop
            // rule by accident, not the seam.
            try? await Task.sleep(nanoseconds: 20_000_000)
            // Monotonic per attempt, per the `Sample` contract.
            let ts = Double(emitted)
            emitted += 1
            // A keyframe once per attempt: the first thing a fresh
            // attempt emits is sync — the 1.6b FakeRTSP shape.
            return Sample(codec: "h264",
                          data: Data([0, 0, 0, 2, 0x65, 0x10]) + Data([UInt8(ts)]),
                          timestamp: ts, isKeyframe: ts == 0)
        }
    }
}

/// A scripted `RTSPSlotProbing`: one main + one sub answer per channel,
/// counted, never dialing. Matches a 1-channel device: slots 101/102.
final class ScriptedSlots: RTSPSlotProbing, @unchecked Sendable {
    let mainSlot: ProbedSlot
    let subSlot: ProbedSlot
    let subParameterSets: StreamParameterSets
    private let allEmpty: Bool
    private let lock = NSLock()
    private var describes = 0

    init(allEmpty: Bool = false) {
        self.allEmpty = allEmpty
        self.subParameterSets = StreamParameterSets(
            vps: nil,
            sps: Data([0x67, 0x42, 0x80]),
            pps: Data([0x68, 0xCE, 0x38]))
        self.mainSlot = ProbedSlot(
            profile: StreamProfile(id: "101", role: .main, codec: "h264",
                                   width: 1920, height: 1080, fps: 25))
        self.subSlot = ProbedSlot(
            profile: StreamProfile(id: "102", role: .sub, codec: "h264",
                                   width: 640, height: 360, fps: 15),
            parameterSets: subParameterSets)
    }

    var describeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return describes
    }

    func describe(base: String, streamID: String, username: String,
                  password: String, timeout: TimeInterval) async throws -> ProbedSlot {
        noteDescribe()   // sync body: the only place this type touches the lock
        if allEmpty { throw RTSPSlotError.emptySlot }
        switch streamID {
        case "101": return mainSlot
        case "102": return subSlot
        default: throw RTSPSlotError.emptySlot
        }
    }

    private func noteDescribe() {
        lock.lock(); describes += 1; lock.unlock()
    }
}

/// Cross-thread one-shot counters for relay callbacks (NSLock behind
/// SYNC methods, the repo pattern).
final class ManagedAtomic: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func bump() { lock.lock(); value += 1; lock.unlock() }

    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}
