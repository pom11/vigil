import Foundation

// The vendor-blind contract every driver implements and every command speaks.
//
// Nothing in this file may know a vendor: no ISAPI path, no VAPIX parameter, no
// port that is not in `DeviceConfig`. `VigilHikvision` and `VigilAxis` translate
// their own documents into these types; the CLI (Task 1.9), the wall grid and
// every later surface then stay vendor-blind, because these five shapes are all
// they ever see. Adding a field here costs every driver a rework, so a field
// earns its place only when a caller genuinely needs it.

// MARK: - Shared types

/// Which of a channel's stream slots a profile describes.
///
/// Deliberately three cases and no more: the devices disagree about how many
/// streams exist, what their ids are and whether a "third stream" is offered at
/// all, so the shared contract names the roles a caller can actually rely on
/// asking for. Raw values are the snake_case words used in `--json` output.
public enum StreamRole: String, Codable, Sendable, CaseIterable {
    case main
    case sub
    case third
}

/// What a device says about itself, as returned by `DeviceDriver.probe`.
///
/// Every field is device-reported, never config-derived: `model`, `serial` and
/// `firmware` are the strings the device's own document carries, so an operator
/// can tell a stale config entry from the device actually on the wire.
///
/// It must never carry a credential, a token, a keychain reference, a username
/// or a secret-store value of any kind, because probe output is printed,
/// written to `--json` files and pasted into bug reports. It has no field for a
/// password and no driver may put one anywhere near these five.
public struct DeviceInfo: Codable, Equatable, Sendable {
    /// Which driver family this device answered as — the config's `Vendor`,
    /// echoed back so a probe result is self-describing. Not a string read off
    /// the device: the two vendor families are what this enum enumerates.
    public var vendor: Vendor
    /// Device-reported model number, verbatim (`DS-SYNTH0000-T`).
    public var model: String
    /// Device-reported serial number, verbatim. The identity used for support
    /// and for detecting a swapped device; never synthesized or defaulted.
    public var serial: String
    /// Device-reported firmware version, verbatim (`V9.5.99-...`).
    public var firmware: String
    /// The device's own name as configured on it, not the operator's label for
    /// it in `vigil.toml` (`DeviceConfig.name`). Never invented when the device
    /// does not report one — a driver throws instead of substituting.
    public var name: String

    public init(vendor: Vendor, model: String, serial: String, firmware: String, name: String) {
        self.vendor = vendor
        self.model = model
        self.serial = serial
        self.firmware = firmware
        self.name = name
    }
}

/// One addressable input on a device: a camera's single channel, or one NVR
/// input. `number` is the number a caller passes back to `streams(for:)` and to
/// the CLI's `<device>/<channel>` reference.
///
/// A driver reports a channel that is present-but-down with `online == false`.
/// It must never filter one out: an NVR with four inputs where two cameras are
/// offline, unplugged or misaddressed returns four channels, two of them
/// flagged. Dropping the dead ones is how a wall grid comes up looking healthy
/// with half the site missing, and it is the failure mode this type exists to
/// make impossible. Equally, an unknown state is `false` — a channel is never
/// reported online on the strength of no contradicting answer.
public struct Channel: Codable, Equatable, Sendable {
    /// 1-based channel number as the device numbers it.
    public var number: Int
    /// Channel name as configured on the device.
    public var name: String
    /// Whether the device itself reports this input up. `false` covers
    /// offline, unknown and unqueried alike.
    public var online: Bool

    public init(number: Int, name: String, online: Bool) {
        self.number = number
        self.name = name
        self.online = online
    }
}

/// One stream a channel offers, as the device configures it.
///
/// `id` is the device's own stream identifier as a string, verbatim, and is the
/// only thing a driver may build an RTSP path from. The plan's rule — stream
/// ids are read from the device, never computed — exists because NVR numbering
/// differs by model and firmware, so a driver that reassembles an id from a
/// channel number will eventually build a URL that addresses nothing, or
/// something else. A driver must never normalize, re-pad or re-derive it.
public struct StreamProfile: Codable, Equatable, Sendable {
    /// Device-side stream id, verbatim (`"101"`, `"102"`, `"3"`).
    public var id: String
    /// Which role this slot fills on its channel.
    public var role: StreamRole
    /// Codec name as the device spells it (`h264`, `h265`, `mpeg4`). Kept as
    /// the device's string, not an enum, because the set is firmware-specific.
    public var codec: String
    /// Frame width in pixels as the device configures it.
    public var width: Int
    /// Frame height in pixels as the device configures it.
    public var height: Int
    /// Frames per second, already unscaled. ISAPI reports it in hundredths
    /// (`2500`); a driver divides before it returns, so nothing downstream
    /// needs to know that.
    public var fps: Int

    public init(id: String, role: StreamRole, codec: String, width: Int, height: Int, fps: Int) {
        self.id = id
        self.role = role
        self.codec = codec
        self.width = width
        self.height = height
        self.fps = fps
    }
}

// MARK: - The contract

/// One device's control surface, as far as the rest of vigil is concerned.
///
/// Implementations live in the vendor modules and hold a
/// `DeviceHTTPClient`, which owns the credential, the timeout budget and the
/// lockout guard. A driver therefore never sees a password and cannot leak
/// one, and it must not open a socket of its own, retry on its own, or cache
/// an answer across calls — every rule Task 1.4 proved belongs to the client,
/// and a driver that bypasses it spends the device's lockout budget.
///
/// Read-only by contract. The one write anywhere in this project is PTZ, which
/// is opt-in and is not part of this protocol.
public protocol DeviceDriver: Sendable {
    /// What the device says about itself.
    ///
    /// Returns all five fields or throws — a partly-filled `DeviceInfo` is a
    /// bug, because an empty `serial` in a support ticket reads like a device
    /// with no serial rather than a device nobody asked correctly.
    ///
    /// Must not synthesize a field when the device omits it, must not report a
    /// guess as a fact, and must never throw an error whose payload carries a
    /// credential or a challenge string.
    func probe() async throws -> DeviceInfo

    /// Every input the device has, offline ones included, in the device's own
    /// channel order.
    ///
    /// Returns one `Channel` per input the device lists — never a filtered
    /// "usable" subset, never an empty list standing in for "not answering".
    /// Must not let one bad channel fail the whole call: a per-channel read
    /// that fails is reported as that channel being offline, and the rest of
    /// the list still comes back.
    func channels() async throws -> [Channel]

    /// The streams one channel offers, in the device's own order.
    ///
    /// Returns the profiles the device configures, with the ids the device
    /// uses — including ids that do not match the `<channel>01` pattern.
    /// Must not compute ids, and must not return a disabled or unconfigured
    /// stream as if it were selectable; an empty array means this channel
    /// genuinely offers nothing, which is a legal answer for an empty NVR slot.
    func streams(for channel: Channel) async throws -> [StreamProfile]

    /// One JPEG from the device, as raw bytes.
    ///
    /// `profile == nil` means "the channel's main stream", and the id used for
    /// it is the one `streams(for:)` reports for that channel — never a
    /// computed `<channel>01`. Returns the bytes the device answers with,
    /// untouched, whatever the device's content type says.
    ///
    /// Must not decode, resize, transcode or write to disk (that is the
    /// caller's), must not write the image into an error payload, and must not
    /// fall back to a different channel or device when the answer is empty —
    /// an empty or refused snapshot is an error, not a silent substitute.
    func snapshot(channel: Channel, profile: StreamProfile?) async throws -> Data

    /// The RTSP URL for one profile, on the device's `rtspPort`.
    ///
    /// Synchronous and non-throwing by design: it is assembled from the
    /// config plus a device-reported id, so it needs no round trip, and the
    /// status bar and `--json` output that call it have no way to handle a
    /// failure.
    ///
    /// Carries NO credentials — no `user:pass@`, ever. A URL is logged,
    /// rendered in a status bar, copied into a shell and pasted into a bug
    /// report; the credential belongs in the RTSP request, where it is sent
    /// once per challenge like every other credential this project has.
    func rtspURL(for profile: StreamProfile) -> URL
}
