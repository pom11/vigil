import Foundation
import XCTest
import VigilCore
@testable import VigilMac

/// The card's "mechanically over the view model with a fake
/// hub/provider seam" battery: write-first gating, lockout parity,
/// frames -> live, the 8 s stale path's ack-kill-re-arm order, and the
/// two designed non-streaming states.
@MainActor
final class TileViewModelTests: XCTestCase {
    private func makeModel(streaming: any TileStreaming,
                           store: any SecretStore,
                           consumer: any FrameConsumer = DecodeAllConsumer(),
                           plans: (any TilePlanProviding)? = nil,
                           monotonic: FakeMonotonic) -> TileViewModel {
        let credentials = CredentialImportModel(deviceId: testDevice().id, store: store)
        let model = TileViewModel(
            device: testDevice(),
            credentials: credentials,
            plans: plans ?? FakePlans(outcomes: [.plan(testPlan())], log: EventLog()),
            streaming: streaming,
            makeConsumer: { _, _ in consumer },
            monotonic: { monotonic.get() },
            wait: fastWait()
        )
        return model
    }

    private func importedStore() -> MemorySecretStore {
        let store = MemorySecretStore()
        try? store.setPassword("stored-before-any-wire", for: testDevice().id)
        return store
    }

    // 1. Write-first, mechanical: no saved item, no `start` call. Not
    //    "start throws later" — the call itself is never issued.
    func testBeginWithoutImportNeverIssuesAConnect() {
        let log = EventLog()
        let streaming = FakeStreaming(outcomes: [.feed(FakeFeed(samples: TestSamples.make(1)))],
                                      log: log)
        let model = makeModel(streaming: streaming, store: MemorySecretStore(),
                              monotonic: FakeMonotonic())

        model.begin()
        XCTAssertEqual(model.chip, .notImported)
        XCTAssertEqual(streaming.startAttempts, 0,
                       "begin() reached the streaming seam without an imported credential")
        XCTAssertFalse(model.isWatching)

        // Importing and beginning now flows.
        let saved = importedStore()
        let model2 = makeModel(streaming: streaming, store: saved, monotonic: FakeMonotonic())
        model2.begin()
        XCTAssertTrue(model2.isWatching)
    }

    // 2. frames -> chip goes live (the card's decode-path sentence:
    //    samples through a consumer that reports `.decoded`).
    func testFramesThroughConsumerFlipTheChipLive() async {
        let log = EventLog()
        let streaming = FakeStreaming(
            outcomes: [.feed(FakeFeed(samples: TestSamples.make(3)))], log: log)
        let model = makeModel(streaming: streaming, store: importedStore(),
                              monotonic: FakeMonotonic())

        model.begin()
        let reached = await vigilWaitUntil("live") { model.chip == .live }
        XCTAssertTrue(reached, "chip never reached .live; history: \(model.chipHistory)")
        let counted = await vigilWaitUntil("3 decoded") { model.decodedCount == 3 }
        XCTAssertTrue(counted, "decodedCount: \(model.decodedCount)")
        XCTAssertEqual(streaming.startAttempts, 1)
        XCTAssertEqual(log.all.first, "start:0")
    }

    // 3. Lockout parity: a guard refusal ends the loop, and NO further
    //    connect is issued — including after waiting, and after an
    //    explicit re-`begin()`.
    func testLockedDeviceIsNeverDialedAgain() async {
        let log = EventLog()
        let streaming = FakeStreaming(
            outcomes: [.error(DeviceError.credentialRejected(deviceId: "cam-1"))], log: log)
        let model = makeModel(streaming: streaming, store: importedStore(),
                              monotonic: FakeMonotonic())

        model.begin()
        let locked = await vigilWaitUntil("locked") { model.chip == .locked }
        XCTAssertTrue(locked, "never locked; history: \(model.chipHistory)")
        XCTAssertEqual(streaming.startAttempts, 1)

        // Several watchdog/retry windows of patience: still one attempt.
        _ = await vigilWaitUntil("patience", timeout: 0.3) { streaming.startAttempts > 1 }
        XCTAssertEqual(streaming.startAttempts, 1,
                       "a locked tile issued another dial")

        // And the entry point itself refuses to re-arm a locked tile.
        model.begin()
        model.begin()
        await Task.yield()
        XCTAssertEqual(streaming.startAttempts, 1,
                       "begin() re-dialed a locked tile")
        XCTAssertEqual(model.chip, .locked)
    }

    // 4. The seam's own refusal spelling is the same ending.
    func testAuthRejectedEndsLockedWithNoSecondDial() async {
        let log = EventLog()
        let streaming = FakeStreaming(
            outcomes: [.error(TileStartError.credentialRejected(deviceId: "cam-1"))], log: log)
        let model = makeModel(streaming: streaming, store: importedStore(),
                              monotonic: FakeMonotonic())

        model.begin()
        let locked = await vigilWaitUntil("locked") { model.chip == .locked }
        XCTAssertTrue(locked, "history: \(model.chipHistory)")
        XCTAssertEqual(streaming.startAttempts, 1)
    }

    // 5. The stale path in its exact order: 8 s of silence on a live
    //    session -> stats ack -> forced kill -> re-arm (a fresh session),
    //    and the new session's frames earn `live` again.
    //
    //    Re-enabled (t_f7079f0a) after the root-cause fix: the pump's
    //    group children used to INHERIT this class's MainActor isolation
    //    (a `withTaskGroup` child takes the isolation of its parent
    //    function), so the whole sample pump queued behind XCTest's
    //    main-actor work — t_d409725f's ~5 s stall. `Self.pump` is now a
    //    nonisolated function: samples flow off the main actor, and the
    //    ONE publish block that bumps `decodedCount` also flips the chip
    //    to `.live`, so a single short poll observes the whole re-arm.
    func testStaleWatchdogAcksThenKillsThenRearms() async throws {
        let log = EventLog()
        let clock = FakeMonotonic()
        let first = FakeFeed(samples: TestSamples.make(2))
        let second = FakeFeed(samples: TestSamples.make(1))
        let streaming = FakeStreaming(
            outcomes: [.feed(first), .feed(second)], log: log)
        let model = makeModel(streaming: streaming, store: importedStore(),
                              monotonic: clock)

        model.begin()
        // PHASE DISCIPLINE (the lesson this test paid for twice): every
        // phase condition must name a value the run STAYS at. An
        // in-flight count (`== 1` while two samples are flowing) can
        // pass between two 10 ms polls, and a stale value (`== 2` before
        // the kill) reads true before it means anything. 2 = session 1
        // drained; 3 = a sample only session 2 has.
        let firstPhase = await vigilWaitUntil("session 1 drained", timeout: 0.5) {
            model.decodedCount == 2 && streaming.startAttempts == 1
        }
        XCTAssertTrue(firstPhase, "history: \(model.chipHistory), "
            + "decoded: \(model.decodedCount)")

        // 8 s of monotonic silence, now, at the model's own clock.
        clock.advance(TileViewModel.staleAfter + 1)

        // 3 has one author: session 2's single sample. When it publishes,
        // count and chip land in the SAME main-actor block.
        let rearmed = await vigilWaitUntil("session 2 decoded", timeout: 0.5) {
            model.decodedCount == 3
        }
        XCTAssertTrue(rearmed, "session 2 never delivered; events: \(log.all), "
            + "history: \(model.chipHistory)")
        XCTAssertEqual(streaming.startAttempts, 2)

        // Order, exactly as the card: ack (sample-count) BEFORE the
        // forced kill's re-arm connect.
        let events = log.all
        let ackIndex = events.firstIndex(of: "sample-count")
        let rearmIndex = events.firstIndex(of: "start:1")
        XCTAssertNotNil(ackIndex, "the stale path never acked via stats; events: \(events)")
        XCTAssertNotNil(rearmIndex, "the stale path never re-armed; events: \(events)")
        if let ackIndex, let rearmIndex {
            XCTAssertLessThan(ackIndex, rearmIndex,
                              "re-arm preceded the stats ack: \(events)")
        }
        XCTAssertTrue(model.chipHistory.contains(.stale),
                      "the stale state was never visible")
        XCTAssertEqual(model.rearms, 1)
        // Atomic with the count observed above (one MainActor.run writes
        // both) — no second poll, no chained wait.
        XCTAssertEqual(model.chip, .live)
    }

    // 6. A blocked consumer is terminal: the sentence shows, the session
    //    lets go, no reconnect storm. (This is how 2.4's decode gap will
    //    surface once streaming exists.)
    func testBlockedConsumerIsTerminalNotRetried() async {
        let log = EventLog()
        let streaming = FakeStreaming(
            outcomes: [.feed(FakeFeed(samples: TestSamples.make(1)))], log: log)
        struct Blocker: FrameConsumer {
            func consume(_ sample: TileSample) -> FrameOutcome {
                .blocked("decode not wired: test sentence")
            }
            func close() {}
        }
        let model = makeModel(streaming: streaming, store: importedStore(),
                              consumer: Blocker(), monotonic: FakeMonotonic())

        model.begin()
        let blocked = await vigilWaitUntil("blocked") {
            if case .blocked = model.chip { return true }
            return false
        }
        XCTAssertTrue(blocked, "history: \(model.chipHistory)")
        _ = await vigilWaitUntil("patience", timeout: 0.3) { streaming.startAttempts > 1 }
        XCTAssertEqual(streaming.startAttempts, 1,
                       "a blocked consumer triggered another dial")
    }

    // 7. A wiring-level refusal is a visible sentence, not a retrying
    //    spinner — the rule 2.4b proved against the link gap, now
    //    proved against the seam's own vocabulary (2.4c retired the
    //    link gap itself).
    func testWiringRefusalSurfacesASentenceNotARetryingSpinner() async {
        let log = EventLog()
        let streaming = FakeStreaming(
            outcomes: [.error(TileWiringError(sentence: "wiring gap under test"))],
            log: log)
        let model = makeModel(streaming: streaming, store: importedStore(),
                              monotonic: FakeMonotonic())

        model.begin()
        let surfaced = await vigilWaitUntil("gap visible") {
            if case .blocked(let why) = model.chip {
                return why == "wiring gap under test"
            }
            return false
        }
        XCTAssertTrue(surfaced, "history: \(model.chipHistory)")
        XCTAssertFalse(model.isWatching)
    }
}
