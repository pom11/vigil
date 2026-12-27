import Foundation
import VigilCore
import VigilStream

/// What one session needs before its first sample: the profile to dial
/// and the SDP parameter sets a decoder must be described from.
///
/// `parameterSets` is nil when the probe's SDP carried none for the
/// chosen slot. That is a visible outcome, not a crash: the production
/// consumer reports `.blocked` with the sentence for it (2.2's law — a
/// `VideoDecoder` with no format description cannot honestly decode
/// anything, and a tile that pretends otherwise is the defect 2.4c was
/// written against, in new clothes).
struct TilePlan: Sendable {
    var profile: StreamProfile
    var parameterSets: StreamParameterSets?
}

/// Where a tile gets its plan.
///
/// Production is the RTSP probe — `RTSPProbe.probeChannels`, i.e. the
/// `RTSPSlotProbing.describe` path, the only place in the project that
/// sees SDP parameter sets honestly (a live session surfaces them late,
/// in band, per frame). Tests script the seam directly, or script the
/// slot prober INSIDE a real `RTSPProbe` and let the real sweep run.
///
/// Errors speak the tile's start vocabulary, because a plan failure and
/// a connect failure demand identical tile behaviour: a refusal locks,
/// a missing secret reads not-imported, a bad config is a sentence,
/// anything else re-dials.
protocol TilePlanProviding: Sendable {
    /// Resolve `device`'s plan. May open requests to the device
    /// (never more than the probe's own no-retry rules allow); a
    /// rejection lands on the shared lockout guard before it throws.
    func plan(for device: DeviceConfig) async throws -> TilePlan
}

/// The production plan: a real `RTSPProbe` sweep, mapped onto a plan.
///
/// The selection rule, stated once: the SUB stream of the lowest
/// answered channel wins, main is the fallback. A tile is a wall tile —
/// a wall of full-resolution mains is a wall that saturates its own
/// network, and the probe already reports both roles per channel.
struct RTSPProbePlanProvider: TilePlanProviding {
    let secrets: any SecretStore
    let lockout: LockoutGuard
    let probe: RTSPProbe

    init(secrets: any SecretStore, lockout: LockoutGuard, probe: RTSPProbe = RTSPProbe()) {
        self.secrets = secrets
        self.lockout = lockout
        self.probe = probe
    }

    func plan(for device: DeviceConfig) async throws -> TilePlan {
        let channels: [ProbedChannel]
        do {
            channels = try await probe.probeChannels(device: device, secrets: secrets,
                                                     guard: lockout)
        } catch let error as RTSPProbeError {
            switch error {
            case .missingCredential(let deviceId):
                throw TileStartError.missingCredential(deviceId: deviceId)
            case .invalidConfig(let deviceId, let detail):
                throw TileStartError.invalidConfig(deviceId: deviceId, detail: detail)
            case .slotFailed(let channel, let role, let reason):
                throw TileStartError.transient(reason: "slot c\(channel)/\(role.rawValue): \(reason)")
            case .timeout(let channel, let role):
                throw TileStartError.transient(reason: "slot c\(channel)/\(role.rawValue) did not answer")
            }
        }
        // `DeviceError.credentialRejected` (and anything else) rides
        // through unmapped — the loop's own catches read those words,
        // exactly as for a connect.
        for channel in channels {
            if let sub = channel.sub {
                return TilePlan(profile: sub, parameterSets: channel.subParameterSets)
            }
        }
        for channel in channels {
            if let main = channel.main {
                return TilePlan(profile: main, parameterSets: channel.mainParameterSets)
            }
        }
        throw TileStartError.invalidConfig(
            deviceId: device.id,
            detail: "the probe answered, but no slot carried a video stream")
    }
}
