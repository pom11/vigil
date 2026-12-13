import Foundation
import VigilCore
import VigilStream

// The second channel path: a channel list recovered by asking for the streams.
//
// `ISAPIChannelSource` reads documents. This type asks instead — it runs
// `RTSPProbe.probeChannels`, which DESCRIBEs `<n>01` and `<n>02` per channel
// and reports the slots that served a stream. It is the only source a device
// with no `httpPort` can have, and it is what the `HikChannelSource` seam was
// reserved for in 1.6.
//
// What it cannot do is why the driver keeps its HTTP-shaped hole: an RTSP-only
// device has no `deviceInfo` document, so there are no five identity fields to
// return and no `/picture` endpoint to address. Those two members keep
// answering `DeviceError.unreachable` from the driver's own `client()` guard.
// Nothing here offers a substitute for them — a synthesized serial is a
// fabricated device identity, and a snapshot of nothing is a fake frame.

/// Channels discovered by an RTSP sweep rather than an HTTP read.
///
/// An actor, because one sweep answers both protocol calls and a sweep is 2 ×
/// `maxChannels` sessions on an embedded device: see `swept()`.
public actor RTSPChannelSource: HikChannelSource {
    private let device: DeviceConfig
    private let secrets: any SecretStore
    private let lockout: LockoutGuard
    private let probe: RTSPProbe

    /// One sweep, and the id that retires it.
    private struct Attempt: Sendable {
        let id: Int
        let task: Task<[ProbedChannel], Error>
    }

    /// The sweep this source is running, or the last one it ran.
    private var attempt: Attempt?

    /// Monotonic so a retired attempt is never confused with its successor.
    private var nextAttemptID = 0

    /// A sweep that succeeded, kept as the sweep found it.
    ///
    /// Only success is remembered. A failure has nothing a later call could
    /// reuse, and the next call may face a device that has woken up — except a
    /// rejection, which needs no cache at all: the lockout guard refuses that
    /// one before any socket, in every process, for as long as the record is
    /// there.
    private var memo: [ProbedChannel]?

    /// - Parameter probe: the sweep to run. The default is the production
    ///   sweep over IPCamKit; a caller that wants the slots to answer on
    ///   command — the tests, and anything that must not open a socket —
    ///   injects `RTSPProbe(slots:)`.
    public init(device: DeviceConfig, secrets: any SecretStore,
                guard lockout: LockoutGuard = .shared,
                probe: RTSPProbe = RTSPProbe()) {
        self.device = device
        self.secrets = secrets
        self.lockout = lockout
        self.probe = probe
    }

    // MARK: - HikChannelSource

    /// Every channel the sweep found, in the device's own numbering.
    ///
    /// A channel the device 404s at both slots is ABSENT, not offline. That is
    /// the one place this source departs from the ISAPI source's "report the
    /// dead input, flagged", and it departs because an RTSP-only device cannot
    /// tell an empty NVR input from an input that does not exist: there is no
    /// status document, and a 404 is the only answer a gap ever gives. A row
    /// invented for a gap would put a camera nobody can name on a wall grid,
    /// so a gap goes unreported and the sweep says nothing about it.
    public func channels() async throws -> [Channel] {
        try await swept().map {
            Channel(number: $0.number, name: Self.label(for: $0.number), online: true)
        }
    }

    /// The streams one channel served — main then sub, and only the slots that
    /// answered. An empty array is a channel the sweep found at neither slot,
    /// which is a legal answer and not an error.
    public func streams(for channel: Channel) async throws -> [StreamProfile] {
        let entry = try await swept().first { $0.number == channel.number }
        // Ordered, not filtered-then-sorted: `<n>01` is the main and `<n>02`
        // the sub, so the sweep's own slot order is the device's channel order.
        return [entry?.main, entry?.sub].compactMap { $0 }
    }

    // MARK: - One sweep

    /// The sweep's answer, running it once per source at most.
    ///
    /// Why memoized: the contract asks a driver for the channel list and then
    /// for each channel's streams, while an RTSP sweep produces both in one
    /// physical pass. Re-asking per call would put 2 × `maxChannels` RTSP
    /// sessions on the device for `channels()` and the same again for every
    /// `streams(for:)` — a `vigil streams <dev>/1` costing 64 sessions on
    /// hardware whose whole design is that it answers a few at a time. One
    /// sweep per source is the smallest answer that is not rude to the device.
    ///
    /// Why an id on the attempt: N callers can be parked on one sweep, and when
    /// it fails they all wake. Only the attempt a caller actually watched is
    /// retired, so one failure produces one error and at most one retry from
    /// the next call — not N concurrent retries, each up to four-wide on the
    /// device.
    private func swept() async throws -> [ProbedChannel] {
        if let memo { return memo }
        if let running = attempt { return try await watch(running) }

        // The guard sits before the sweep, not inside it. A sweep brings its
        // own `DecisionGate`, and that gate knows only about the rejection it
        // observes itself — so without this check a device rejected in an
        // earlier run (1.4c's whole point) would be asked again, once per
        // invocation, up to the lockout budget the guard exists to protect.
        if await lockout.isRejected(device.id) {
            throw DeviceError.credentialRejected(deviceId: device.id)
        }

        // Checked twice on purpose: `isRejected` is a suspension point, and
        // actor exclusivity ends at one. The second check sits with no await
        // between it and the assignment, so two callers that both read "not
        // rejected" cannot each install a sweep.
        if let running = attempt { return try await watch(running) }

        nextAttemptID += 1
        // Captured as locals, never read back through `self`: the sweep is
        // unstructured work outliving this call, and what it may hold is the
        // addressing, the store, the guard and the probe — nothing else.
        let probe = self.probe, device = self.device
        let secrets = self.secrets, lockout = self.lockout
        let started = Attempt(id: nextAttemptID, task: Task {
            try await probe.probeChannels(device: device, secrets: secrets, guard: lockout)
        })
        attempt = started
        return try await watch(started)
    }

    /// Await one attempt, keeping a success as this source's answer.
    private func watch(_ attempt: Attempt) async throws -> [ProbedChannel] {
        do {
            let probed = try await attempt.task.value
            memo = probed
            return probed
        } catch {
            if self.attempt?.id == attempt.id { self.attempt = nil }
            throw error
        }
    }

    // MARK: - Naming

    /// What a channel is called when the device says nothing.
    ///
    /// An RTSP-only device has no channel-name document of any kind: a sweep
    /// answers with a codec and a resolution, never a label. The contract's
    /// `Channel.name` has no "unknown" to hold, so it carries the number
    /// spelled out — 1.8's `Image source <n>` for the same situation — and
    /// reads as what it is: a position, not a name somebody typed into a
    /// device that has no way to tell us one.
    static func label(for number: Int) -> String { "Channel \(number)" }
}
