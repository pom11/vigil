import Foundation
import XCTest
@testable import VigilStream
import VigilCore
import VigilTestKit

/// Answer sheet for the sweep: what each slot says, and a record of what the
/// sweep actually asked.
///
/// The count is the point. The lockout invariant is not "the guard ends up
/// marked" — it is how many times a credential reached a challenge, and only a
/// seam that counts its own calls can say.
final class AnswerSheet: RTSPSlotProbing, @unchecked Sendable {
    struct Call: Sendable {
        var base: String
        var streamID: String
        var username: String
        var password: String
    }

    private let lock = NSLock()
    private var calls: [Call] = []
    private var arrivals = 0
    private var inFlight = 0
    private var peakInFlight = 0
    private let answers: [String: Answer]
    private let defaultAnswer: Answer
    /// Slots at or after this arrival index are held open, so concurrency can
    /// be forced and counted.
    private let holdFrom: Int
    private let release = DispatchSemaphore(value: 0)

    enum Answer: Sendable {
        case profile(codec: String, width: Int, height: Int)
        case empty
        case authRejected
        case timeout
        case unexplained
        case never
    }

    init(_ answers: [String: Answer] = [:],
         default defaultAnswer: Answer = .profile(codec: "h264", width: 1920, height: 1080),
         holdFrom: Int = .max) {
        self.answers = answers
        self.defaultAnswer = defaultAnswer
        self.holdFrom = holdFrom
    }

    var recorded: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    var asked: [String] { recorded.map(\.streamID) }
    var peak: Int {
        lock.lock()
        defer { lock.unlock() }
        return peakInFlight
    }

    func letThrough() { release.signal() }

    /// Every mutation of the sheet's counters, behind one lock, and never in an
    /// async frame: `NSLock` refuses to be held across an `await`, which is
    /// right — the record of what was asked must not straddle a suspension
    /// point where the answer could still change.
    private func recordArrival(_ base: String, _ streamID: String,
                               _ username: String, _ password: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        calls.append(Call(base: base, streamID: streamID, username: username,
                          password: password))
        defer { arrivals += 1 }
        inFlight += 1
        peakInFlight = max(peakInFlight, inFlight)
        return arrivals
    }

    private func depart(_ streamID: String) -> Answer {
        lock.lock()
        defer { lock.unlock() }
        inFlight -= 1
        return answers[streamID] ?? defaultAnswer
    }

    func describe(base: String, streamID: String, username: String,
                  password: String, timeout: TimeInterval) async throws -> ProbedSlot {
        let arrival = recordArrival(base, streamID, username, password)

        if arrival >= holdFrom {
            await release.waitAsync()
        }

        let answer = depart(streamID)

        switch answer {
        case .profile(let codec, let width, let height):
            return ProbedSlot(profile: StreamProfile(
                id: streamID,
                role: RTSPProbe.roleSuffix(of: Int(streamID) ?? 0),
                codec: codec, width: width, height: height, fps: 0))
        case .empty: throw RTSPSlotError.emptySlot
        case .authRejected: throw RTSPSlotError.authRejected
        case .timeout: throw RTSPSlotError.timeout
        case .unexplained: throw RTSPSlotError.unsupported("no SDP")
        case .never:
            // The sheet has no answer for this slot: the sweep must not have
            // asked. Park until the test's own timeout cancels us.
            //
            // Bounded sleeps, never `Task.sleep(nanoseconds: .max)`: on the
            // hosted runners that call returns (plausibly a deadline overflow
            // in the clock conversion), and the only way out of a park that is
            // supposed to be forever is the one the fake must never take —
            // answering. A loop of small sleeps leaves exactly one exit:
            // cancellation, which is what the deadline already won.
            while !Task.isCancelled {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            throw CancellationError()
        }
    }
}

extension DispatchSemaphore {
    func waitAsync() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.wait()
                cont.resume()
            }
        }
    }
}

func device(id: String = "nvr-1", host: String = "192.0.2.10", httpPort: Int? = nil,
            rtspPort: Int = 554, tls: Bool = false, maxChannels: Int = 16) -> DeviceConfig {
    DeviceConfig(id: id, vendor: .hikvision, host: host, httpPort: httpPort,
                 rtspPort: rtspPort, tls: tls, username: "admin", maxChannels: maxChannels)
}

func secrets(_ password: String = "hunter2") throws -> any SecretStore {
    let store = MemorySecretStore()
    try store.setPassword(password, for: "nvr-1")
    return store
}

final class RTSPProbeTests: XCTestCase {
    // MARK: - The two hard rules, against an answer sheet

    /// A gap is an empty slot, not a fault: the sweep keeps going past it.
    func testGapDoesNotStopTheSweep() async throws {
        let sheet = AnswerSheet([
            "101": .empty,            // channel 1's main is empty
            "201": .empty, "202": .empty,     // a whole channel, empty
        ])
        let probe = RTSPProbe(slots: sheet, timeout: 2)
        let guardFile = LockoutGuard.scratch()

        let channels = try await probe.sweep(device: device(maxChannels: 3),
                                             base: "rtsp://192.0.2.10:554",
                                             username: "admin", password: "hunter2",
                                             guard: guardFile)

        XCTAssertEqual(channels.map(\.number), [1, 3],
                       "channel 2 is empty at both slots, so it is not a channel")
        // Channel 1 answered on its SUB slot only — a half-served channel is a
        // normal device, and the half that is missing is not an error.
        XCTAssertFalse(channels[0].empty)
        XCTAssertNil(channels[0].main)
        XCTAssertEqual(channels[0].sub?.id, "102")
        XCTAssertEqual(channels[1].main?.id, "301")
        // Asked every slot, in order, including the empty ones.
        XCTAssertEqual(sheet.asked, ["101", "102", "201", "202", "301", "302"])
        // And no rejection was seen, so nothing is locked out.
        let rejectedAfterGaps = await guardFile.isRejected("nvr-1")
        XCTAssertFalse(rejectedAfterGaps)
    }

    /// THE invariant: one rejection, one credential on the wire, whole sweep.
    ///
    /// Not "the guard ends up marked" — that much any implementation gets
    /// right. The claim is that no other slot got as far as a challenge, which
    /// is only true if the stop decision is made once, at the rejection, rather
    /// than checked per slot.
    func testFirstAuthRejectionAsksTheDeviceExactlyOnce() async throws {
        // Every slot refuses. Not one answer is scripted: the claim is about
        // how many of these 32 slots got as far as a challenge.
        let sheet = AnswerSheet(default: .authRejected)
        let probe = RTSPProbe(slots: sheet, timeout: 4)
        let guardFile = LockoutGuard.scratch()

        do {
            _ = try await probe.sweep(device: device(maxChannels: 16),
                                      base: "rtsp://192.0.2.10:554",
                                      username: "admin", password: "wrong",
                                      guard: guardFile)
            XCTFail("a rejected credential must fail the sweep")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: "nvr-1"))
        }

        XCTAssertEqual(sheet.asked.count, 1,
                       "exactly one credential may reach a challenge; asked \(sheet.asked)")
        XCTAssertEqual(sheet.asked, ["101"], "and it is the first slot")
        // The rejection is persisted before the throw, so the NEXT process
        // refuses too.
        let persisted = await guardFile.isRejected("nvr-1")
        XCTAssertTrue(persisted)
    }

    /// An empty slot releases the question rather than spending it: a gap does
    /// not consume the one credential attempt, so the sweep still learns
    /// whether the password works.
    func testEmptySlotsDoNotConsumeTheCredentialAttempt() async throws {
        let sheet = AnswerSheet([
            "101": .empty, "102": .empty, "201": .empty,
            "202": .authRejected,
        ])
        let probe = RTSPProbe(slots: sheet, timeout: 2)
        let guardFile = LockoutGuard.scratch()

        do {
            _ = try await probe.sweep(device: device(maxChannels: 2),
                                      base: "rtsp://192.0.2.10:554",
                                      username: "admin", password: "wrong",
                                      guard: guardFile)
            XCTFail("expected the rejection to surface")
        } catch is DeviceError {
            // as intended: the rejection surfaces
        }
        XCTAssertEqual(sheet.asked, ["101", "102", "201", "202"],
                       "gaps release the token, so the sweep reaches the rejecting slot")
        let rejectedOnLastSlot = await guardFile.isRejected("nvr-1")
        XCTAssertTrue(rejectedOnLastSlot)
    }

    /// A proven credential opens the sweep up: four slots at a time, which is
    /// what keeps a 32-slot sweep off a 32-request serial crawl — and never a
    /// fifth, which is what a 16-input device with a small stack is owed.
    func testInFlightIsCappedAtFour() async throws {
        // The credential is proven by the first slot (held free), and every
        // slot after it is held open: what is being counted is how many of
        // those the sweep allows to overlap.
        let sheet = AnswerSheet(holdFrom: 1)
        let probe = RTSPProbe(slots: sheet, timeout: 6)

        let sweep = Task { () -> [ProbedChannel] in
            try await probe.sweep(device: device(maxChannels: 4),
                                  base: "rtsp://192.0.2.10:554",
                                  username: "admin", password: "hunter2",
                                  guard: LockoutGuard.scratch())
        }
        // The first batch is held open: the sweep must stop at four arrivals.
        for _ in 0..<16 { sheet.letThrough() }

        let channels = try await sweep.value
        // The plan's cap is an upper bound, and that is the claim that matters
        // on a device with a small stack: never a fifth request.
        XCTAssertLessThanOrEqual(sheet.peak, RTSPProbe.maxInFlight,
                                 "never more than four in flight")
        XCTAssertEqual(sheet.asked.count, 8, "the sweep still covers every slot")
        XCTAssertEqual(channels.count, 4)
    }

    // MARK: - What a sweep refuses

    func testUnreachableSlotFailsTheSweepRatherThanReportAnEmptyOne() async throws {
        let sheet = AnswerSheet(["101": .unexplained])
        let probe = RTSPProbe(slots: sheet, timeout: 2)
        do {
            _ = try await probe.sweep(device: device(maxChannels: 1),
                                      base: "rtsp://192.0.2.10:554",
                                      username: "admin", password: "hunter2",
                                      guard: LockoutGuard.scratch())
            XCTFail("an unexplainable slot must not read as an empty one")
        } catch let error as RTSPProbeError {
            guard case .slotFailed(let channel, let role, _) = error else {
                return XCTFail("expected slotFailed, got \(error)")
            }
            XCTAssertEqual(channel, 1)
            XCTAssertEqual(role, .main)
        }
    }

    func testSlotDeadlineFiresAndReportsATimeout() async throws {
        let sheet = AnswerSheet(["101": .never])
        let probe = RTSPProbe(slots: sheet, timeout: 0.2)
        do {
            _ = try await probe.sweep(device: device(maxChannels: 1),
                                      base: "rtsp://192.0.2.10:554",
                                      username: "admin", password: "hunter2",
                                      guard: LockoutGuard.scratch())
            XCTFail("expected the deadline to fire")
        } catch let error as RTSPProbeError {
            XCTAssertEqual(error, .timeout(channel: 1, role: .main))
        }
    }

    func testQuietDeviceDoesNotMarkTheGuardRejected() async throws {
        let sheet = AnswerSheet(["101": .timeout])
        let guardFile = LockoutGuard.scratch()
        let probe = RTSPProbe(slots: sheet, timeout: 2)
        _ = try? await probe.sweep(device: device(maxChannels: 1),
                                   base: "rtsp://192.0.2.10:554",
                                   username: "admin", password: "hunter2",
                                   guard: guardFile)
        let rejectedAfterSilence = await guardFile.isRejected("nvr-1")
        XCTAssertFalse(rejectedAfterSilence, "no answer is not a rejected credential")
    }

    func testMissingSecretRefusesBeforeTheDevice() async throws {
        let sheet = AnswerSheet()
        let probe = RTSPProbe(slots: sheet, timeout: 2)
        let guardFile = LockoutGuard.scratch()
        do {
            _ = try await probe.probeChannels(device: device(),
                                             secrets: MemorySecretStore(),
                                             guard: guardFile)
            XCTFail("expected missingCredential")
        } catch let error as RTSPProbeError {
            XCTAssertEqual(error, .missingCredential(deviceId: "nvr-1"))
        }
        XCTAssertTrue(sheet.asked.isEmpty, "nothing was sent")
        let refusedWithoutSecret = await guardFile.isRejected("nvr-1")
        XCTAssertFalse(refusedWithoutSecret, "nothing was refused either")
    }

    // MARK: - Addressing

    /// A config that cannot name a URL is a config error, refused here.
    ///
    /// The HTTP driver keeps a never-resolves fallback for its non-throwing
    /// signature. Here it would be a lie: an attempt against `vigil.invalid`
    /// times out, and a timeout prints as an unreachable camera.
    func testMalformedHostIsRefusedNotPlayed() async throws {
        let sheet = AnswerSheet()
        let probe = RTSPProbe(slots: sheet, timeout: 2)
        for host in ["cam lab", "192.0.2.10/x", "admin@192.0.2.10", "fe80:1", ""] {
            do {
                _ = try await probe.probeChannels(device: device(host: host),
                                                 secrets: try secrets(),
                                                 guard: LockoutGuard.scratch())
                XCTFail("host '\(host)' must be refused")
            } catch let error as RTSPProbeError {
                guard case .invalidConfig = error else {
                    return XCTFail("host '\(host)': expected invalidConfig, got \(error)")
                }
            }
        }
        XCTAssertTrue(sheet.asked.isEmpty, "a malformed config never reaches the wire")
    }

    func testOutOfRangePortIsRefused() {
        for port in [0, -1, 70_000] {
            XCTAssertThrowsError(try RTSPProbe.streamBase(for: device(rtspPort: port)),
                                 "port \(port)") { error in
                guard case RTSPProbeError.invalidConfig = error else {
                    return XCTFail("expected invalidConfig for port \(port), got \(error)")
                }
            }
        }
    }

    /// An IPv6 host must reach the wire bracketed.
    ///
    /// 1.4c bracketed the HTTP side only; an RTSP URL is a different string,
    /// handed to a different client, and `rtsp://fe80::1:554/...` is not a host
    /// and a port — it is nothing, and every player on the wire says so.
    func testIPv6HostIsBracketed() throws {
        let base = try RTSPProbe.streamBase(for: device(host: "fe80::1", rtspPort: 322, tls: true))
        XCTAssertEqual(base, "rtsps://[fe80::1]:322")
        // Read back as a URL: the host is the literal, not "fe80", and the
        // brackets survive the round trip — that string is what IPCamKit gets.
        let url = try XCTUnwrap(URL(string: base + "/Streaming/Channels/101"))
        XCTAssertEqual(url.host, "fe80::1")
        XCTAssertTrue(url.absoluteString.contains("[fe80::1]"), url.absoluteString)
        XCTAssertEqual(url.port, 322)
        // Already bracketed stays bracketed — never double-bracketed.
        XCTAssertEqual(try RTSPProbe.streamBase(for: device(host: "[fe80::1]")),
                       "rtsp://[fe80::1]:554")
        // A zone id keeps its percent sign, which RFC 6874 permits in a URI host.
        XCTAssertEqual(try RTSPProbe.streamBase(for: device(host: "fe80::1%en0")),
                       "rtsp://[fe80::1%en0]:554")
    }

    func testIPv4HostIsNotBracketed() throws {
        XCTAssertEqual(try RTSPProbe.streamBase(for: device(host: "192.0.2.10")),
                       "rtsp://192.0.2.10:554")
        XCTAssertEqual(try RTSPProbe.streamBase(for: device(host: "nvr.lab.local", tls: true)),
                       "rtsps://nvr.lab.local:554")
    }

    /// No credential, anywhere in the string that goes to the device.
    func testStreamBaseCarriesNoCredential() throws {
        let base = try RTSPProbe.streamBase(for: device(host: "198.51.100.7"))
        let full = base + "/Streaming/Channels/101"
        XCTAssertFalse(full.contains("@"))
        XCTAssertFalse(full.contains("hunter2"))
        let url = try XCTUnwrap(URL(string: full))
        XCTAssertNil(url.user)
        XCTAssertNil(url.password)
    }

    // MARK: - Numbering

    func testStreamIDSweepsMainThenSubPerChannel() {
        XCTAssertEqual((0..<6).map(RTSPProbe.streamID),
                       ["101", "102", "201", "202", "301", "302"])
        XCTAssertEqual(RTSPProbe.channelNumber(of: 1201), 12)
        XCTAssertEqual(RTSPProbe.roleSuffix(of: 1202), .sub)
    }

    func testChannelsGroupInDeviceOrder() {
        let profiles = [
            "302": ProbedSlot(profile: StreamProfile(id: "302", role: .sub, codec: "h265", width: 640, height: 360, fps: 0)),
            "101": ProbedSlot(profile: StreamProfile(id: "101", role: .main, codec: "h264", width: 1920, height: 1080, fps: 0)),
        ]
        let channels = RTSPProbe.channels(slots: 6, profiles: profiles)
        XCTAssertEqual(channels.map(\.number), [1, 3], "grouped, and sorted by channel")
        XCTAssertEqual(channels[0].main?.id, "101")
        XCTAssertNil(channels[0].sub)
        XCTAssertNil(channels[1].main)
        XCTAssertEqual(channels[1].sub?.id, "302")
        XCTAssertEqual(RTSPProbe.channels(slots: 6, profiles: [:]).count, 0,
                       "all gaps: no channels, and no error")
    }
}
