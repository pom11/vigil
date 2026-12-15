// RTSPChannelSourceTests + the httpPort branch: a device that answers nothing
// but RTSP, driven end to end against an answer sheet rather than a camera.
//
// Nothing here opens an RTSP socket — the sweep's per-slot request is scripted,
// exactly the seam 1.6b left for this. The HTTP side of the branch is measured
// the other way round: against a real FakeCam listener, where "no HTTP request
// was made" is a device-side count rather than a code-reading, and its mirror
// image where the same listener proves the ISAPI path is still the one taken
// when a config does carry an HTTP port.
//
// Hosts: loopback only (FakeCam's listener, and 127.0.0.1 for the configs whose
// slots are scripted and so reach no socket at all). The username and password
// are invented for this file, as synthetic as the fixtures.
//
// The cases a review turns on:
//   testRejectedDeviceIsNeverSwept — a rejection written in an earlier process
//     refuses the sweep before a credential is sent. A fresh sweep has a fresh
//     decision gate, so nothing inside the sweep could know.
//   testNoHTTPPortMeansNoRequestToTheHTTPPort — the httpPort-nil branch,
//     counted at a listener that is up and never dialled.

import Foundation
import XCTest
@testable import VigilHikvision
import VigilCore
import VigilStream
import VigilTestKit

// MARK: - The answer sheet

/// What each RTSP slot says, and a record of what the sweep actually asked.
///
/// The count is the point, for the reason 1.6b counted: what matters is how
/// many times a credential reached a challenge, and only a seam that records
/// its own calls can say so.
final class SweptSlots: RTSPSlotProbing, @unchecked Sendable {
    enum Answer: Sendable {
        case profile(codec: String, width: Int, height: Int)
        /// A 404: the device answered, and nothing is at this path.
        case empty
        case authRejected
    }

    private let lock = NSLock()
    private var askedIDs: [String] = []
    private var credentialsSent = 0
    private let answers: [String: Answer]
    private let fallback: Answer

    init(_ answers: [String: Answer] = [:],
         default fallback: Answer = .profile(codec: "h264", width: 1920, height: 1080)) {
        self.answers = answers
        self.fallback = fallback
    }

    /// The slots asked, in arrival order.
    var asked: [String] {
        lock.lock(); defer { lock.unlock() }
        return askedIDs
    }

    /// Times a request carried the device's password.
    var credentialSends: Int {
        lock.lock(); defer { lock.unlock() }
        return credentialsSent
    }

    func describe(base: String, streamID: String, username: String,
                  password: String, timeout: TimeInterval) async throws
        -> ProbedSlot {
        record(streamID, password)
        switch answers[streamID] ?? fallback {
        case .profile(let codec, let width, let height):
            // The role a real SDP would be read as: the id's own suffix, which
            // is what the production probe does with `IPCamKitSlotProbe`.
            return ProbedSlot(profile: StreamProfile(
                id: streamID,
                role: RTSPProbe.roleSuffix(of: Int(streamID) ?? 0),
                codec: codec, width: width, height: height, fps: 0))
        case .empty:
            throw RTSPSlotError.emptySlot
        case .authRejected:
            throw RTSPSlotError.authRejected
        }
    }

    /// Both counters move together, behind one lock, in a synchronous frame:
    /// an ask and the credential it carried are one event, never two records
    /// that can disagree.
    private func record(_ streamID: String, _ password: String) {
        lock.lock()
        defer { lock.unlock() }
        askedIDs.append(streamID)
        credentialsSent += 1
    }
}

// MARK: - Tests

final class RTSPChannelSourceTests: XCTestCase {

    private static let user = "synth-operator"
    private static let password = "synth-device-secret"
    private static let deviceID = "synth-nvr"

    // MARK: - Wiring

    private func config(httpPort: Int?, host: String = "127.0.0.1",
                        rtspPort: Int = 8554, maxChannels: Int = 3) -> DeviceConfig {
        DeviceConfig(id: Self.deviceID, vendor: .hikvision, host: host,
                     httpPort: httpPort, rtspPort: rtspPort, tls: false,
                     username: Self.user, maxChannels: maxChannels)
    }

    private func secrets() throws -> MemorySecretStore {
        let store = MemorySecretStore()
        try store.setPassword(Self.password, for: Self.deviceID)
        return store
    }

    /// A swept source over `slots`, with the device's password in store.
    ///
    /// The store write cannot fail against an in-memory store, so a failure is
    /// reported as the test failure it is rather than crashed on with `try!`.
    private func source(_ device: DeviceConfig, slots: SweptSlots,
                        lockout: LockoutGuard) -> RTSPChannelSource {
        let store = MemorySecretStore()
        do {
            try store.setPassword(Self.password, for: Self.deviceID)
        } catch {
            XCTFail("an in-memory store refused a write: \(error)")
        }
        return RTSPChannelSource(device: device, secrets: store,
                                 guard: lockout, probe: RTSPProbe(slots: slots))
    }

    /// A channel-1 main+sub pair and a channel-3 main, with channel 2 served by
    /// nothing — the lab NVR's shape, and the one a gap test needs.
    private func labNVR() -> SweptSlots {
        SweptSlots([
            "201": .empty, "202": .empty, "302": .empty,
        ], default: .profile(codec: "h264", width: 1920, height: 1080))
    }

    // MARK: - The branch decision

    /// The predicate, as a truth table. `0` is spelled both ways on purpose:
    /// the decoder folds it into nil, a config built in code can carry either,
    /// and both mean one thing to a socket.
    func testBranchPredicate() {
        XCTAssertTrue(HikvisionDriver.isRTSPOnly(config(httpPort: nil)))
        XCTAssertTrue(HikvisionDriver.isRTSPOnly(config(httpPort: 0)))
        XCTAssertFalse(HikvisionDriver.isRTSPOnly(config(httpPort: 80)))
        XCTAssertFalse(HikvisionDriver.isRTSPOnly(config(httpPort: 1)))
    }

    // MARK: - The swept source

    /// Gaps are absent, served slots are online, and the ids are the slots the
    /// device confirmed by serving them.
    func testSweepReportsChannelsAndTheirStreams() async throws {
        let slots = labNVR()
        let source = source(config(httpPort: nil), slots: slots, lockout: LockoutGuard.scratch())

        let channels = try await source.channels()
        XCTAssertEqual(channels, [
            Channel(number: 1, name: "Channel 1", online: true),
            Channel(number: 3, name: "Channel 3", online: true),
        ])

        // main then sub, and only what answered.
        let main = try await source.streams(for: Channel(number: 1, name: "Channel 1",
                                                        online: true))
        XCTAssertEqual(main, [
            StreamProfile(id: "101", role: .main, codec: "h264", width: 1920, height: 1080, fps: 0),
            StreamProfile(id: "102", role: .sub, codec: "h264", width: 1920, height: 1080, fps: 0),
        ])
        let third = try await streamIDs(source, channel: 3)
        XCTAssertEqual(third, ["301"])

        // The gap: asked, answered 404 at both slots, reported as nothing —
        // an RTSP-only device cannot name an input it cannot reach.
        let gap = try await streamIDs(source, channel: 2)
        XCTAssertEqual(gap, [])

        // 3 channels x 2 slots, once.
        XCTAssertEqual(slots.asked.count, 6)
    }

    /// One sweep answers both protocol calls. The contract asks for the channel
    /// list and then per-channel streams, while a sweep produces both in one
    /// physical pass — re-asking would double the sessions on a device whose
    /// whole design is that it answers a few at a time.
    func testOneSweepAnswersEveryCall() async throws {
        let slots = labNVR()
        let source = source(config(httpPort: nil), slots: slots, lockout: LockoutGuard.scratch())

        _ = try await source.channels()
        _ = try await source.channels()
        _ = try await source.streams(for: Channel(number: 1, name: "Channel 1", online: true))
        XCTAssertEqual(slots.asked.count, 6, "three protocol calls, one sweep")
    }

    /// Concurrent callers park on one sweep rather than each launching one.
    func testConcurrentCallsShareOneSweep() async throws {
        let slots = labNVR()
        let source = source(config(httpPort: nil), slots: slots, lockout: LockoutGuard.scratch())

        async let channels = try await source.channels()
        async let streams = try await source.streams(
            for: Channel(number: 1, name: "Channel 1", online: true))
        _ = try await (channels, streams)

        // The count, not the set: a second sweep would re-ask the same six ids
        // and a set would hide it.
        XCTAssertEqual(slots.asked.count, 6, "two concurrent calls, one sweep")
    }

    // MARK: - The lockout rule at this call site

    /// A device rejected in an earlier run is refused before the sweep, so no
    /// credential goes out at all. The sweep's own gate starts empty and could
    /// not know — this check is the only thing between a stale rejection and
    /// one more failed login.
    func testRejectedDeviceIsNeverSwept() async throws {
        let slots = labNVR()
        let lockout = LockoutGuard.scratch()
        try await lockout.markRejected(Self.deviceID)

        let source = source(config(httpPort: nil), slots: slots, lockout: lockout)
        do {
            _ = try await source.channels()
            XCTFail("a device the guard has rejected must not be swept")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: Self.deviceID))
        }
        XCTAssertEqual(slots.asked, [], "not one slot was asked")
        XCTAssertEqual(slots.credentialSends, 0, "no credential left this process")
    }

    /// A rejection observed mid-sweep is written to the guard, and the next call
    /// is turned away by that record rather than by an in-memory grudge: the
    /// second call is what a later `vigil` invocation would be.
    func testRejectionEndsTheSweepAndRefusesTheNextCall() async throws {
        let slots = SweptSlots(["101": .authRejected])
        let lockout = LockoutGuard.scratch()
        let source = source(config(httpPort: nil), slots: slots, lockout: lockout)

        do {
            _ = try await source.channels()
            XCTFail("a refused credential must fail the sweep, not trim the list")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: Self.deviceID))
        }
        let marked = await lockout.isRejected(Self.deviceID)
        XCTAssertTrue(marked)

        let askedAfterFirst = slots.asked.count
        do {
            _ = try await source.channels()
            XCTFail("the guard refuses the retry before the device")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: Self.deviceID))
        }
        XCTAssertEqual(slots.asked.count, askedAfterFirst, "the retry asked nothing")
    }

    /// A missing secret is the operator's config, not a device response:
    /// nothing is sent, and — the part that matters — the device is NOT marked
    /// rejected, so a later run with the password set is not refused by a
    /// rejection that never happened.
    func testMissingCredentialSweepsNothingAndMarksNobody() async throws {
        let slots = labNVR()
        let lockout = LockoutGuard.scratch()
        let empty = MemorySecretStore()
        let source = RTSPChannelSource(device: config(httpPort: nil), secrets: empty,
                                       guard: lockout, probe: RTSPProbe(slots: slots))
        do {
            _ = try await source.channels()
            XCTFail("a device with no stored password must refuse before the sweep")
        } catch let error as RTSPProbeError {
            XCTAssertEqual(error, .missingCredential(deviceId: Self.deviceID))
        }
        XCTAssertEqual(slots.asked, [])
        let marked = await lockout.isRejected(Self.deviceID)
        XCTAssertFalse(marked, "a credential that was never sent refused nothing")
    }

    // MARK: - The branch, at a listener

    /// The httpPort-nil branch, measured device-side: a real HTTP listener is
    /// up on the address this config would dial, and its request log stays
    /// empty while the sweep answers the channel list.
    func testNoHTTPPortMeansNoRequestToTheHTTPPort() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        let base = try await cam.start()
        defer { cam.stop() }

        let slots = labNVR()
        let device = config(httpPort: 0, host: base.host ?? "127.0.0.1",
                            rtspPort: base.port ?? 8554)
        let driver = makeHikvisionDriver(device, secrets: try secrets(),
                                         guard: LockoutGuard.scratch(),
                                         rtsp: RTSPProbe(slots: slots))

        let channels = try await driver.channels()
        XCTAssertEqual(channels.count, 2, "the sweep answered, through the driver")
        XCTAssertEqual(cam.requests, [], "the HTTP port was never dialled")
    }

    /// Its mirror: with an HTTP port in the config, the same listener is asked
    /// and the sweep is not. Without this case the branch above would pass for
    /// a driver that ignored `httpPort` entirely.
    func testHTTPPortStillReadsISAPI() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        _ = cam.route("GET", "/ISAPI/System/deviceInfo", contentType: "application/xml",
                      body: try fixture("deviceInfo.xml"))
        _ = cam.route("GET", "/ISAPI/ContentInput/inputProxyChannels", status: 404,
                      contentType: "application/xml", body: Data())
        let base = try await cam.start()
        defer { cam.stop() }

        let slots = labNVR()
        let device = config(httpPort: base.port ?? 80, host: base.host ?? "127.0.0.1")
        let driver = makeHikvisionDriver(device, secrets: try secrets(),
                                         guard: LockoutGuard.scratch(),
                                         rtsp: RTSPProbe(slots: slots))

        // The camera path: no NVR in deviceType, InputProxy 404s, so the one
        // channel is the device itself, named as the device named itself.
        let channels = try await driver.channels()
        XCTAssertEqual(channels, [Channel(number: 1, name: "VIGIL-SYNTH-CAM", online: true)])
        XCTAssertFalse(cam.requests.isEmpty, "the ISAPI documents were read")
        XCTAssertEqual(slots.asked, [], "and not one RTSP slot was asked")
    }

    /// The members an RTSP sweep cannot answer stay errors, on the driver the
    /// branch installs. `snapshot` with no profile is the interesting one: it
    /// finds a real main stream from the sweep and still refuses, because the
    /// JPEG endpoint is an HTTP document this device does not have.
    func testMembersThatNeedHTTPRefuseRatherThanHalfAnswer() async throws {
        let cam = FakeCam(username: Self.user, password: Self.password)
        let base = try await cam.start()
        defer { cam.stop() }

        let slots = labNVR()
        let device = config(httpPort: nil, host: base.host ?? "127.0.0.1")
        let driver = makeHikvisionDriver(device, secrets: try secrets(),
                                         guard: LockoutGuard.scratch(),
                                         rtsp: RTSPProbe(slots: slots))

        do {
            _ = try await driver.probe()
            XCTFail("an RTSP-only device has no deviceInfo document to read identity from")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .unreachable)
        }

        do {
            _ = try await driver.snapshot(
                channel: Channel(number: 1, name: "Channel 1", online: true), profile: nil)
            XCTFail("a sweep is not a JPEG")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .unreachable)
        }
        XCTAssertEqual(slots.asked.count, 6, "the sweep ran once for both calls")
    }

    // MARK: - Helpers

    private func streamIDs(_ source: RTSPChannelSource, channel: Int) async throws -> [String] {
        try await source.streams(for: Channel(number: channel, name: "Channel \(channel)",
                                             online: true)).map(\.id)
    }

    /// Read a 1.5 fixture by walking up from this file to the package root, as
    /// 1.6's own tests do — the HTTP branch is served the same documents.
    private func fixture(_ name: String) throws -> Data {
        let fm = FileManager.default
        var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while url.pathComponents.count > 1 {
            if fm.fileExists(atPath: url.appendingPathComponent("Package.swift").path) { break }
            url = url.appendingPathComponent("..", isDirectory: true).standardizedFileURL
        }
        let path = url.appendingPathComponent("Tests/Fixtures/hikvision")
            .appendingPathComponent(name).path
        return try XCTUnwrap(fm.contents(atPath: path), "missing fixture \(name) at \(path)")
    }
}
