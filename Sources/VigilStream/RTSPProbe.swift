import Foundation
import IPCamKit
import VigilCore

// RTSP-only channel discovery: the channel list of a device that answers
// nothing but RTSP.
//
// A Hikvision NVR configured with no `httpPort` answers no ISAPI document, so
// the document that normally lists its inputs does not exist. What it DOES
// answer is RTSP, per stream: `/Streaming/Channels/101` is channel 1's main,
// `/102` its sub. The channel list therefore has to be recovered by asking for
// the streams themselves, one slot at a time — a sweep rather than a read.
//
// Two facts about a real NVR shape everything below:
//
//   * Gaps are normal. A 16-input NVR with six cameras wired to it answers on
//     six slots and 404s on ten. An empty slot is not a fault, and treating one
//     as a fault would both mis-report a healthy device and — worse, because it
//     compounds — stop the sweep early, so the operator sees two channels where
//     six exist.
//
//   * A rejected credential is not per-slot. These devices lock an account
//     after a handful of failed logins, and a full sweep is 2 × `maxChannels`
//     slots: the same wrong password, asked per slot, spends the entire lockout
//     budget before anyone looks. So the FIRST rejection ends the whole sweep,
//     and it ends it at the point that rejection is OBSERVED — not by every
//     slot re-checking a flag it read a moment earlier. See `DecisionGate`.

// MARK: - Output

/// One slot's SDP parameter sets, as bare NAL units — the bytes a
/// `VideoToolbox` format description is built from.
///
/// IPCamKit has already base64-decoded the SDP's `sprop-*` fields; carrying
/// raw NALs (rather than re-spelling them as base64) keeps the whole path
/// byte-honest: 2.2's `SDPParameterSets.formatDescription(codec:parameterSets:)`
/// takes exactly this element type and order, and a base64 round-trip would
/// add a decode that proves nothing.
///
/// `vps` is H.265 only. A stream decoded before its format description
/// exists is exactly the failure 2.2 designed `awaitingKeyframe` against —
/// consumers read the sets from a probe, not from frames.
public struct StreamParameterSets: Equatable, Sendable {
    /// The SDP's `sprop-vps`, when it carried one; H.265 devices do, H.264
    /// devices never do.
    public var vps: Data?
    /// The SDP's `sprop-sps`.
    public var sps: Data
    /// The SDP's `sprop-pps`.
    public var pps: Data

    /// Sets in the order VideoToolbox takes them: `[VPS?, SPS, PPS]` —
    /// the same order 2.2's `SDPParameterSets.h265ParameterSets` assembles.
    public var ordered: [Data] {
        vps.map { [$0, sps, pps] } ?? [sps, pps]
    }

    public init(vps: Data? = nil, sps: Data, pps: Data) {
        self.vps = vps
        self.sps = sps
        self.pps = pps
    }
}

/// One slot's DESCRIBE answer: what the stream is, and — when the SDP
/// carried them — the parameter sets to build a decoder with.
public struct ProbedSlot: Equatable, Sendable {
    public var profile: StreamProfile
    /// `nil` when the SDP named no SPS/PPS — the same honest "not
    /// described" that keeps a missing resolution a nil instead of a 0x0.
    public var parameterSets: StreamParameterSets?

    public init(profile: StreamProfile, parameterSets: StreamParameterSets? = nil) {
        self.profile = profile
        self.parameterSets = parameterSets
    }
}

/// One channel of an RTSP-only device, as the sweep found it.
///
/// The two slots are separate because a device can serve one and 404 the other:
/// a camera that publishes only a main stream is a normal answer, not a
/// half-broken channel.
public struct ProbedChannel: Equatable, Sendable {
    /// 1-based channel number — the `<n>` of the `<n>01` path that answered.
    public var number: Int
    /// The channel's main stream (`<n>01`), or nil when that slot is empty.
    public var main: StreamProfile?
    /// The channel's sub stream (`<n>02`), or nil when that slot is empty.
    public var sub: StreamProfile?
    /// The main slot's SDP parameter sets, when its SDP carried them.
    /// A consumer builds its `formatDescription` from these before
    /// decoding a live session of this slot.
    public var mainParameterSets: StreamParameterSets?
    /// The sub slot's, same contract.
    public var subParameterSets: StreamParameterSets?
    /// True when neither slot answered: an empty NVR input.
    ///
    /// This is a STATE, never an error. A sweep that returns an empty channel
    /// has succeeded at its job — it asked, and the device said nothing is
    /// there.
    public var empty: Bool { main == nil && sub == nil }

    public init(number: Int, main: StreamProfile?, sub: StreamProfile?,
                mainParameterSets: StreamParameterSets? = nil,
                subParameterSets: StreamParameterSets? = nil) {
        self.number = number
        self.main = main
        self.sub = sub
        self.mainParameterSets = mainParameterSets
        self.subParameterSets = subParameterSets
    }
}

// MARK: - Errors

/// What a sweep can refuse, and why.
///
/// Payloads are a device id, a channel number, a role and a host — never a
/// credential, a challenge string or a response body, in line with
/// `DeviceError`.
public enum RTSPProbeError: Error, Equatable, Sendable {
    /// No password is stored for this device. Thrown BEFORE any request, so the
    /// device is not marked rejected: nothing was sent, and the fix is an
    /// operator's Keychain write, not a retry.
    case missingCredential(deviceId: String)
    /// The config cannot name a stream URL — a malformed host, or a port
    /// outside the legal range. The operator has to fix the config line, and
    /// nothing may reach the network, because an attempt against a name that
    /// can never resolve ends as a timeout that reads like "unreachable
    /// camera": the most misleading diagnosis this sweep can produce.
    case invalidConfig(deviceId: String, detail: String)
    /// One slot failed for a reason that is neither an empty slot (404) nor a
    /// rejected credential: a refused connection that was not a timeout, a 500,
    /// an SDP that does not parse.
    ///
    /// This stops the sweep. A slot nobody could ask about is not an empty slot,
    /// and continuing past it would print a partial channel list as if it were
    /// the device's.
    case slotFailed(channel: Int, role: StreamRole, reason: String)
    /// The device never answered one slot's request. Distinct from a 404, which
    /// IS an answer, and from a rejection, which is one too.
    case timeout(channel: Int, role: StreamRole)
}

extension RTSPProbeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingCredential(let deviceId):
            return "no password is stored in the Keychain for device '\(deviceId)'; set it before probing (nothing was sent to the device)"
        case .invalidConfig(let deviceId, let detail):
            return "device '\(deviceId)' cannot name an RTSP stream URL (\(detail)); fix the config line — no request was sent"
        case .slotFailed(let channel, let role, _):
            return "probing channel \(channel)'s \(role.rawValue) stream failed; the sweep stopped rather than report a partial channel list"
        case .timeout(let channel, let role):
            return "channel \(channel)'s \(role.rawValue) stream did not answer before the timeout"
        }
    }
}

/// What one slot's request can say about the device, in the three words a
/// sweep needs.
///
/// Narrow on purpose: these are the answers that decide what the SWEEP does.
/// Anything else is a failure this sweep cannot explain, and stops it.
public enum RTSPSlotError: Error, Equatable, Sendable {
    /// A fresh challenge refused our credential. One of these ends the sweep.
    case authRejected
    /// Nothing answered in time. Not a rejection, and not an empty slot.
    case timeout
    /// The device answered and there is nothing at this path (404). A normal
    /// answer on an NVR, carried as an error because the request itself failed.
    case emptySlot
    /// The device served something this contract cannot describe — an
    /// audio-only path, a codec with no role. Reports the slot, never a guess.
    case unsupported(String)
}

// MARK: - The per-slot request

/// One slot's request, and nothing more.
///
/// The sweep is only as honest as this seam. It must not retry: a retry here is
/// a second failed login on someone's camera, which is the one thing this
/// project refuses to do. It must not put a credential in a URL either — the
/// credential is an argument precisely so it never has to be part of a string
/// that gets printed.
public protocol RTSPSlotProbing: Sendable {
    /// Describe the stream at `<base>/Streaming/Channels/<streamID>`.
    ///
    /// The answer carries the SDP's parameter sets when the SDP had them:
    /// this request is the only place in the project that sees them
    /// honestly (a live session surfaces the same sets in band, late and
    /// per-frame), and a decoder's `formatDescription` is built from them.
    ///
    /// - Throws: `RTSPSlotError.emptySlot` for a 404, `.authRejected` when a
    ///   fresh challenge refused the credential, `.timeout` when nothing
    ///   answered, anything else when the answer makes no sense.
    func describe(base: String, streamID: String, username: String,
                  password: String, timeout: TimeInterval) async throws
        -> ProbedSlot
}

/// The production slot probe: IPCamKit, used for two requests and nothing else.
///
/// `start()` is DESCRIBE, SETUP and PLAY; `stop()` is TEARDOWN. There is no
/// `frames()` call anywhere in this file — no frame is consumed, decoded or
/// written, and the session lives only as long as its own description takes to
/// read. That is the whole of "start + stop only, no frames", and it is what
/// keeps a 32-slot sweep from holding 32 live sessions on an embedded device.
public struct IPCamKitSlotProbe: RTSPSlotProbing {
    public init() {}

    public func describe(base: String, streamID: String, username: String,
                         password: String, timeout: TimeInterval) async throws
        -> ProbedSlot {
        let session = RTSPClientSession(
            url: "\(base)/Streaming/Channels/\(streamID)",
            // The credential goes to the request, never into the URL: a URL is
            // printed, logged, copied into a shell and pasted into a bug
            // report, and this one is built from a host the operator typed.
            credentials: Credentials(username: username, password: password),
            transport: .tcp
        )
        return try await withTaskCancellationHandler {
            try await run(session, streamID: streamID)
        } onCancel: {
            // `stop()` is the only lever IPCamKit answers to from here, and a
            // cancelled sweep must let go of the device rather than leave a
            // session playing behind it.
            Task { await session.stop() }
        }
    }

    /// `start()`, then `stop()`, whatever happened.
    ///
    /// The stop runs on the same path as success so no branch can leave a
    /// session open on a device: an NVR with a dozen live slots is not a device
    /// you leak half-open sessions on.
    private func run(_ session: RTSPClientSession, streamID: String) async throws
        -> ProbedSlot {
        let description: SessionDescription
        do {
            description = try await session.start()
        } catch let error as RTSPError {
            await session.stop()
            throw IPCamKitSlotProbe.translate(error)
        } catch {
            await session.stop()
            throw error
        }
        await session.stop()
        let profile = try IPCamKitSlotProbe.profile(streamID: streamID, description)
        // The parameter sets ride out with the profile, read from the same
        // SDP the resolution was read from — one DESCRIBE, both facts.
        return ProbedSlot(
            profile: profile,
            parameterSets: description.video.flatMap {
                IPCamKitSlotProbe.parameterSets(vps: $0.vps, sps: $0.sps, pps: $0.pps)
            })
    }

    /// The SDP's `sprop-*` fields, taken as-is: nil when the SDP carried no
    /// SPS or no PPS. Missing sets stay missing — an empty or invented set
    /// becomes a decoder that builds and then decodes nothing.
    static func parameterSets(vps: Data?, sps: Data?, pps: Data?) -> StreamParameterSets? {
        guard let sps, let pps else { return nil }
        return StreamParameterSets(vps: vps, sps: sps, pps: pps)
    }

    /// The codec and resolution, as IPCamKit read them out of the device's own
    /// SDP — never a default, never a guess.
    ///
    /// `fps` is 0: an SDP names no frame rate in any field this project reads,
    /// and measuring one would mean counting frames, which this sweep refuses
    /// to do. A 0 here reads as "not read", the same reading 1.8 gives a
    /// resolution it could not source — it is never dressed up as a device
    /// value.
    static func profile(streamID: String, _ description: SessionDescription) throws
        -> StreamProfile {
        guard let video = description.video else {
            throw RTSPSlotError.unsupported("no video track in the device's SDP")
        }
        guard let resolution = video.resolution else {
            // The SDP carried no parameter set this early: IPCamKit surfaces
            // in-band SPS on the frames, and this sweep does not read frames.
            // An honest "not described" beats a 0x0 profile that a wall grid
            // would render as a real resolution.
            throw RTSPSlotError.unsupported("SDP carried no resolution for \(streamID)")
        }
        return StreamProfile(id: streamID,
                             role: RTSPProbe.roleSuffix(of: Int(streamID) ?? 0),
                             codec: codecName(video.codec),
                             width: resolution.width,
                             height: resolution.height,
                             fps: 0)
    }

    /// The device's codec, spelled as ISAPI spells it: the lowercase token a
    /// Hikvision `<videoCodecType>` carries, so a probed profile and a read one
    /// are indistinguishable downstream.
    static func codecName(_ codec: VideoCodec) -> String {
        switch codec {
        case .h264: "h264"
        case .h265: "h265"
        }
    }

    /// IPCamKit's error space, reduced to the answers a sweep acts on.
    ///
    /// Anything not named here travels up as itself: our incapacity, not a
    /// device event. Nothing on such a path may mark a device rejected.
    static func translate(_ error: RTSPError) -> Error {
        switch error {
        case .authenticationFailed:
            return RTSPSlotError.authRejected
        case .sessionSetupFailed(let status, _) where status == 404:
            return RTSPSlotError.emptySlot
        case .timeout:
            return RTSPSlotError.timeout
        default:
            return error
        }
    }
}

// MARK: - The decision gate

/// Which way a slot may go.
enum GatePermission: Equatable, Sendable {
    /// Ask. Either the credential is proven, or this slot holds the one
    /// question the sweep is still allowed to ask.
    case go
    /// Do not ask. A credential has been refused and the guard written; a
    /// request from this sweep is one failed login too many.
    case stop
}

/// One slot's answer from the gate: written once, awaited by at most one task.
private final class Permission: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<GatePermission, Never>?
    private var settled: GatePermission?

    /// Take the answer, waiting for the gate if it has not decided.
    func resolveOrWait() async -> GatePermission {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                lock.lock()
                if let settled {
                    lock.unlock()
                    cont.resume(returning: settled)
                } else {
                    continuation = cont
                    lock.unlock()
                }
            }
        } onCancel: {
            // A cancelled sweep still must not touch the device, so this
            // resolves exactly like a refusal.
            self.settle(.stop)
        }
    }

    /// Write the answer. A no-op once written, which is what keeps a
    /// cancel-during-sweep from turning a `.go` into something else.
    func settle(_ permission: GatePermission) {
        lock.lock()
        guard settled == nil else { lock.unlock(); return }
        settled = permission
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: permission)
    }
}

/// The one place a sweep decides whether a slot may reach the device.
///
/// Why an actor and not a flag: with up to four probes in flight, a
/// check-then-act gap is exactly what produces the extra failed login. A slot
/// that read "not rejected yet" a microsecond before the first rejection
/// arrives has already committed to a request, and on a real device that
/// request is one of the handful of attempts the account gets. So a slot does
/// not check a flag and then act — it asks this gate, and the gate either hands
/// over the one remaining question or refuses, with no window in between.
///
/// The rules:
///
///   * Until the credential is settled, exactly ONE slot holds the token, and
///     only a token-holder may put a credential on the wire. A wrong password
///     is therefore refused exactly once per sweep, no matter how many slots
///     are queued behind it.
///   * An empty slot (404) releases the token without settling anything. It
///     proves nothing about the credential — the challenge may never have been
///     offered — and a gap must not stop the sweep.
///   * Any other answer settles the gate. After a refusal every later slot is
///     turned away, for good.
///
/// Once a credential is proven the sweep runs wide on purpose: with a working
/// password, a concurrent request can only repeat what the device has already
/// accepted, which is not a failed login.
actor DecisionGate {
    private enum Credential { case unknown, validated, rejected }

    private var credential: Credential = .unknown
    /// True while the one allowed question is in someone's hands.
    private var tokenHeld = false
    private var parked: [Permission] = []

    /// Ask to probe one slot. Await the result before touching the device.
    func enter() async -> GatePermission {
        switch credential {
        case .rejected:
            return .stop
        case .validated:
            return .go
        case .unknown:
            if tokenHeld {
                let permission = Permission()
                parked.append(permission)
                return await permission.resolveOrWait()
            }
            tokenHeld = true
            return .go
        }
    }

    /// Report what the device said. The first settling answer wins, and every
    /// parked slot is answered from that one decision.
    func report(_ answer: SlotAnswer) {
        switch answer {
        case .unresolved:
            // Empty slot: nothing proven. The token moves on, and a parked slot
            // takes its turn as the one allowed question.
            tokenHeld = false
            let next = parked.first
            parked.removeAll { $0 === next }
            if let next {
                tokenHeld = true
                next.settle(.go)
            }
        case .validated:
            credential = .validated
            release(.go)
        case .rejected:
            credential = .rejected
            release(.stop)
        }
    }

    /// Close the gate: every parked slot answered, nothing parked stays parked.
    private func release(_ permission: GatePermission) {
        tokenHeld = false
        let waiting = parked
        parked.removeAll()
        for permission0 in waiting { permission0.settle(permission) }
    }
}

/// One slot's report to the gate.
enum SlotAnswer: Sendable {
    /// Empty slot (404): nothing proven, pass the token on.
    case unresolved
    /// The device served a stream: this credential works.
    case validated
    /// The device refused this credential. Ends the sweep.
    case rejected
}

// MARK: - One resume

/// Resumes one continuation, at most once.
///
/// A deadline and the work it bounds can finish on the same tick, and a
/// continuation resumed twice is a fatal error rather than a race — so "who got
/// there first" has to live in one place with a lock, not in two closures that
/// each assume they won.
private final class OnceResume: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CheckedContinuation<ProbedSlot, Error>?

    init(_ pending: CheckedContinuation<ProbedSlot, Error>) {
        self.pending = pending
    }

    /// True when this call was the one that resumed — its caller owns any side
    /// effect that belongs to winning.
    func resume(with result: Result<ProbedSlot, Error>) -> Bool {
        lock.lock()
        let cont = pending
        pending = nil
        lock.unlock()
        cont?.resume(with: result)
        return cont != nil
    }
}

// MARK: - The sweep

/// Discovers the channels of a device that answers nothing but RTSP.
///
/// `probeChannels(device:secrets:guard:)` asks at most four slots at a time and
/// returns every channel of the device, empty slots included.
public struct RTSPProbe: Sendable {
    /// Slots answered at once — the plan's cap. A 16-channel sweep is 32
    /// requests, and a device with no HTTP API is usually also a device with a
    /// small embedded stack.
    public static let maxInFlight = 4

    /// How long one slot may take before it counts as no answer at all: the
    /// HTTP client's 5 s whole-request budget, plus room for a four-request
    /// RTSP handshake (OPTIONS, DESCRIBE, SETUP, PLAY) over one connection.
    public static let slotTimeout: TimeInterval = 8.0

    let slots: any RTSPSlotProbing
    let timeout: TimeInterval

    /// The production sweep.
    public init() {
        self.init(slots: IPCamKitSlotProbe())
    }

    /// A sweep whose per-slot request is someone else's — the seam that lets
    /// the two hard rules (a gap continues, a refusal ends everything) be
    /// tested against an answer sheet, and against a device that counts.
    public init(slots: any RTSPSlotProbing, timeout: TimeInterval = RTSPProbe.slotTimeout) {
        self.slots = slots
        self.timeout = timeout
    }

    /// Sweep `<n>01` and `<n>02` for every channel of `device`.
    ///
    /// The plan's signature. `guard` is the lockout guard every credential path
    /// in this project passes through: the first rejection writes it, and it is
    /// written before the rejection reaches the caller.
    public func probeChannels(device: DeviceConfig, secrets: any SecretStore,
                              guard gate: LockoutGuard) async throws -> [ProbedChannel] {
        guard let password = try secrets.password(for: device.id), !password.isEmpty else {
            // Nothing has been sent, so nothing is marked rejected — the same
            // rule the HTTP client holds to.
            throw RTSPProbeError.missingCredential(deviceId: device.id)
        }
        let base = try Self.streamBase(for: device)
        return try await sweep(device: device, base: base,
                               username: device.username, password: password,
                               guard: gate)
    }

    // MARK: - The sweep body

    /// The two rules, in code.
    ///
    /// An empty slot is recorded and the sweep moves on. A rejected credential
    /// is recorded ONCE, on the lockout guard, and nothing after it may reach
    /// the device again.
    func sweep(device: DeviceConfig, base: String, username: String, password: String,
               guard lockout: LockoutGuard) async throws -> [ProbedChannel] {
        let total = max(0, device.maxChannels) * 2
        var profiles: [String: ProbedSlot] = [:]
        let decision = DecisionGate()

        try await withThrowingTaskGroup(of: (String, ProbedSlot?).self) { group in
            var launched = 0
            var reaped = 0
            // Never more than `Self.maxInFlight` added without one reaped, so
            // never more than that many live requests on the device.
            while reaped < total {
                if launched < total, launched - reaped < Self.maxInFlight {
                    let streamID = Self.streamID(slot: launched)
                    launched += 1
                    group.addTask {
                        let profile = try await self.attempt(streamID: streamID, base: base,
                                                             deviceID: device.id,
                                                             username: username,
                                                             password: password,
                                                             gate: decision,
                                                             lockout: lockout)
                        return (streamID, profile)
                    }
                }
                guard let done = try await group.next() else { break }
                profiles[done.0] = done.1
                reaped += 1
            }
        }
        return Self.channels(slots: total, profiles: profiles)
    }

    /// One slot, with the decision gate in front of the request.
    private func attempt(streamID: String, base: String, deviceID: String,
                         username: String, password: String, gate: DecisionGate,
                         lockout: LockoutGuard) async throws -> ProbedSlot? {
        if await gate.enter() == .stop {
            // Turned away before the socket, by the gate the first rejection
            // closed. Not an error of its own: the sweep's failure is the
            // rejection, thrown by the slot that observed it.
            throw DeviceError.credentialRejected(deviceId: deviceID)
        }

        do {
            let profile = try await Self.bounded(timeout) {
                try await self.slots.describe(base: base, streamID: streamID,
                                              username: username, password: password,
                                              timeout: timeout)
            }
            await gate.report(.validated)
            return profile
        } catch RTSPSlotError.emptySlot {
            // The device answered, and there is nothing at this path. An empty
            // NVR slot: recorded as nothing, and the sweep continues.
            await gate.report(.unresolved)
            return nil
        } catch RTSPSlotError.authRejected {
            // The FIRST rejection, and the only one: the gate closes and the
            // guard is written before this throws, so a slot that was already
            // queued behind it never reaches the wire.
            await gate.report(.rejected)
            try await lockout.markRejected(deviceID)
            throw DeviceError.credentialRejected(deviceId: deviceID)
        } catch RTSPSlotError.timeout {
            let (channel, role) = Self.slot(streamID)
            throw RTSPProbeError.timeout(channel: channel, role: role)
        } catch let error as DeviceError {
            // A sibling turning itself away on the gate's answer: not a device
            // event, and it must not close the gate a second time.
            if case .credentialRejected = error { throw error }
            throw Self.slotFailure(streamID, error)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.slotFailure(streamID, error)
        }
    }

    private static func slotFailure(_ streamID: String, _ error: Error) -> RTSPProbeError {
        let (channel, role) = slot(streamID)
        return .slotFailed(channel: channel, role: role, reason: String(describing: error))
    }

    /// One slot's request, bounded.
    ///
    /// A child task, because cancelling a task is the only lever IPCamKit's
    /// `start()` answers to: the deadline cancels the child and reports
    /// `.timeout`, and the child's own cancellation handler lets go of the
    /// session. A child that had already opened a session when the deadline
    /// won is cancelled too and stops it on the way out; if it had already
    /// returned from `start()`, IPCamKit stops a released session by itself.
    private static func bounded(
        _ seconds: TimeInterval,
        work: @escaping @Sendable () async throws -> ProbedSlot
    ) async throws -> ProbedSlot {
        try await withCheckedThrowingContinuation {
            (cont: CheckedContinuation<ProbedSlot, Error>) in
            let settled = OnceResume(cont)
            let child = Task { try await work() }
            let deadline = Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                if settled.resume(with: .failure(RTSPSlotError.timeout)) {
                    // Only the winner cancels: the work that already answered
                    // must not be cut off mid-TEARDOWN by a late deadline.
                    child.cancel()
                }
            }
            Task {
                let result = await child.result
                deadline.cancel()
                settled.resume(with: result)
            }
        }
    }

    // MARK: - Numbering

    /// The stream id of a slot: `<n>01` for a main, `<n>02` for a sub.
    ///
    /// The only place the `<n>01` shape is written, and it is written because a
    /// sweep has to ASK for something — the plan's "ids are read from the
    /// device, never computed" rule is about the ids a driver RETURNS, and an
    /// RTSP-only device has no document to read them from. What comes back out
    /// of a sweep is only ever an id the device confirmed by serving it.
    public static func streamID(slot: Int) -> String {
        let channel = slot / 2 + 1
        let role = slot % 2
        return "\(channel)0\(role + 1)"
    }

    /// The (channel, role) a stream id names, for error payloads.
    static func slot(_ streamID: String) -> (channel: Int, role: StreamRole) {
        guard let number = Int(streamID), number >= 101 else { return (0, .main) }
        return (channelNumber(of: number), roleSuffix(of: number))
    }

    public static func channelNumber(of id: Int) -> Int { id / 100 }

    public static func roleSuffix(of id: Int) -> StreamRole {
        switch id % 100 {
        case 1: .main
        case 2: .sub
        default: .third
        }
    }

    /// Group the answered slots into channels, in channel order, gaps included.
    ///
    /// A channel with nothing answered for it is absent from the result, and a
    /// channel the device refused to serve at both slots is absent too — an
    /// RTSP-only device cannot tell "input with no camera" from "input that
    /// does not exist", and this does not invent a row for a gap it cannot
    /// name.
    static func channels(slots: Int,
                         profiles: [String: ProbedSlot]) -> [ProbedChannel] {
        var grouped: [Int: (main: ProbedSlot?, sub: ProbedSlot?)] = [:]
        for slot in 0..<max(0, slots) {
            let id = streamID(slot: slot)
            guard let profile = profiles[id], let number = Int(id) else { continue }
            var entry = grouped[channelNumber(of: number)] ?? (nil, nil)
            switch roleSuffix(of: number) {
            case .main: entry.main = profile
            case .sub: entry.sub = profile
            case .third: break   // only <n>01 and <n>02 are ever probed
            }
            grouped[channelNumber(of: number)] = entry
        }
        return grouped.keys.sorted().map { number in
            let entry = grouped[number]
            return ProbedChannel(number: number,
                                 main: entry?.main?.profile,
                                 sub: entry?.sub?.profile,
                                 mainParameterSets: entry?.main?.parameterSets,
                                 subParameterSets: entry?.sub?.parameterSets)
        }
    }

    // MARK: - Addressing

    /// The scheme + host + port every slot's path is appended to.
    ///
    /// Throws rather than substituting an address. A fallback URL is never
    /// played: an attempt against a name that can never resolve ends as a
    /// timeout, and a timeout is reported as an unreachable device — the most
    /// misleading thing this command can print about a malformed config line.
    ///
    /// Carries NO credentials, and never can: they are passed to the session as
    /// a separate value, so no printable string in this path holds a secret.
    ///
    /// An IPv6 literal comes out BRACKETED, never double-bracketed, so a
    /// link-local host reaches the wire as `rtsps://[fe80::1]:322`.
    /// Unbracketed, that string is not a host and a port, it is nothing, and
    /// every RTSP client — this one included — will refuse to parse it.
    public static func streamBase(for device: DeviceConfig) throws -> String {
        let scheme = device.tls ? "rtsps" : "rtsp"
        guard let host = legalHost(device.host) else {
            throw RTSPProbeError.invalidConfig(deviceId: device.id,
                                               detail: "host '\(device.host)' is not a hostname")
        }
        guard device.rtspPort > 0, device.rtspPort <= 65535 else {
            throw RTSPProbeError.invalidConfig(deviceId: device.id,
                                               detail: "rtsp_port \(device.rtspPort) is out of range")
        }
        let base = "\(scheme)://\(host):\(device.rtspPort)"
        // Compose-and-read-back: the string that goes to IPCamKit is one this
        // process has already parsed, and one that names no user. A host that
        // would only fail at connect time fails here, before the socket.
        guard let url = URL(string: base), url.host != nil,
              url.user == nil, url.password == nil else {
            throw RTSPProbeError.invalidConfig(deviceId: device.id,
                                               detail: "host '\(device.host)' is not a hostname")
        }
        return base
    }

    /// A host this process will dial, already bracketed if it is an IPv6
    /// literal. `nil` for anything that is not a hostname at all.
    ///
    /// Purely lexical — reachability is the device's business. What it refuses
    /// is a string that cannot be a host: empty, containing a path, a space or
    /// a credential separator, or carrying a single colon without being an
    /// IPv6 literal.
    static func legalHost(_ host: String) -> String? {
        guard !host.isEmpty else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") {
            // Already bracketed: its contents must still look like v6.
            return host.dropFirst().dropLast().contains(":") ? host : nil
        }
        let colons = host.filter { $0 == ":" }.count
        if colons == 0 {
            let illegal = CharacterSet.whitespacesAndNewlines
                .union(CharacterSet(charactersIn: "/@"))
            return host.rangeOfCharacter(from: illegal) == nil ? host : nil
        }
        // A host with colons is only a host if it is an IPv6 literal, and every
        // legal one either compresses (`::`) or spells out at least two pairs.
        guard host.contains("::") || colons >= 2 else { return nil }
        return "[\(host)]"
    }
}
