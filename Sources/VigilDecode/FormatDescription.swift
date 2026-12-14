import CoreMedia
import Foundation

/// The SDP's `sprop-*` parameter sets, taken to a `CMVideoFormatDescription`.
///
/// This is the only place VigilDecode reads parameter-set syntax; the
/// transport's job (IPCamKit, already behind `VigilStream`'s probe) ends at
/// handing over the raw NAL bytes it base64-decoded from the SDP. What
/// arrives here is one bare NAL per element — no start codes, no length
/// prefixes — which is what an SDP carries and nothing else.
public enum SDPParameterSets {

    /// Parses one comma-separated `sprop-*` field value, e.g. an H.264
    /// `sprop-parameter-sets` ("`<sps b64>,<pps b64>`").
    ///
    /// Each field is one base64-encoded NAL. Whitespace between fields is
    /// tolerated because SDP lines wrap; a field that is not base64, is
    /// empty, or decodes to a start-coded sequence is refused with its
    /// index, so a mangled line names itself instead of becoming a corrupt
    /// format description.
    public static func parse(_ sprop: String) throws -> [Data] {
        let fields = sprop.split(separator: ",", omittingEmptySubsequences: false)
        guard sprop.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw DecodeError.spropEmpty
        }
        var sets: [Data] = []
        sets.reserveCapacity(fields.count)
        for (index, field) in fields.enumerated() {
            let trimmed = field.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                throw DecodeError.spropEmptyParameterSet(field: index)
            }
            guard let nal = Data(base64Encoded: trimmed) else {
                throw DecodeError.spropNotBase64(field: index)
            }
            guard !nal.isEmpty else {
                throw DecodeError.spropEmptyParameterSet(field: index)
            }
            guard nal.firstRange(of: Data([0x00, 0x00, 0x01])) == nil else {
                throw DecodeError.spropCarriesStartCodes(field: index)
            }
            sets.append(nal)
        }
        return sets
    }

    /// The H.265 spelling: `sprop-vps`, `sprop-sps`, `sprop-pps` are three
    /// separate attributes, each a single base64 NAL. Assembled here in the
    /// order VideoToolbox takes them (VPS, SPS, PPS), with the VPS dropped
    /// when the SDP carried none.
    public static func h265ParameterSets(vps: String?, sps: String, pps: String) throws -> [Data] {
        var sets: [Data] = []
        if let vps, !vps.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = try parse(vps)
            sets.append(contentsOf: parsed)
        }
        sets.append(contentsOf: try parse(sps))
        sets.append(contentsOf: try parse(pps))
        return sets
    }

    /// Builds the format description a `VideoDecoder` session is created
    /// from, with 4-byte length-prefixed NALs — the framing every sample
    /// this decoder takes is written in.
    ///
    /// `parameterSets` are raw NALs in stream order: `[SPS, PPS]` for H.264,
    /// `[VPS?, SPS, PPS]` for H.265. The order is checked, not assumed: a
    /// PPS leading the list is an SDP somebody assembled wrong, and
    /// VideoToolbox's own answer to that is an opaque status code.
    public static func formatDescription(codec: VigilCodec,
                                         parameterSets: [Data]) throws -> CMVideoFormatDescription {
        guard !parameterSets.isEmpty else { throw DecodeError.noParameterSets }
        // The accepted orders, spelled once: H.264 is [SPS, PPS, ...] (only
        // the SPS-first position is pinned; SVC extras may follow); H.265 is
        // [VPS, SPS, PPS, ...] — CoreMedia requires at least one of each of
        // the three, so anything shorter never reaches the API.
        switch codec {
        case .h264:
            break
        case .h265:
            guard parameterSets.count >= 3 else {
                throw DecodeError.h265NeedsVpsSPSPPS(count: parameterSets.count)
            }
        }
        for (index, nal) in parameterSets.enumerated() {
            guard let header = nal.first else {
                throw DecodeError.spropEmptyParameterSet(field: index)
            }
            let kind = codec == .h264 ? Int(header & 0x1F) : Int((header >> 1) & 0x3F)
            let allowed: Bool
            switch codec {
            case .h264:
                allowed = (kind == 7 || kind == 8) && (index > 0 || kind == 7)
            case .h265:
                allowed = index < 3 ? kind == 32 + index : (32...34).contains(kind)
            }
            guard allowed else {
                throw DecodeError.unexpectedParameterSetNAL(field: index, header: header)
            }
        }

        // One allocation per set, filled at its own base. (A single shared
        // buffer looks cheaper, but `copyBytes(from:)` writes from a
        // buffer's start, not an appended cursor — a shared buffer here
        // silently overlaps the sets and CoreMedia rightly refuses the
        // mangled SPS. Verified against
        // CMVideoFormatDescriptionCreateFromH264ParameterSets.)
        let count = parameterSets.count
        var pointers: [UnsafePointer<UInt8>] = []
        pointers.reserveCapacity(count)
        let storages = parameterSets.map { set -> UnsafeMutableRawPointer in
            let storage = UnsafeMutableRawPointer.allocate(
                byteCount: max(set.count, 1), alignment: MemoryLayout<UInt8>.alignment)
            set.withUnsafeBytes { raw in
                storage.copyMemory(from: raw.baseAddress!, byteCount: set.count)
            }
            pointers.append(storage.assumingMemoryBound(to: UInt8.self))
            return storage
        }
        defer {
            for storage in storages { storage.deallocate() }
        }
        var sizes = parameterSets.map(\.count)

        var description: CMVideoFormatDescription?
        let status: OSStatus
        switch codec {
        case .h264:
            status = pointers.withUnsafeMutableBufferPointer { pointerArray in
                sizes.withUnsafeMutableBufferPointer { sizeArray in
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: nil,
                        parameterSetCount: count,
                        parameterSetPointers: pointerArray.baseAddress!,
                        parameterSetSizes: sizeArray.baseAddress!,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &description)
                }
            }
        case .h265:
            status = pointers.withUnsafeMutableBufferPointer { pointerArray in
                sizes.withUnsafeMutableBufferPointer { sizeArray in
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: nil,
                        parameterSetCount: count,
                        parameterSetPointers: pointerArray.baseAddress!,
                        parameterSetSizes: sizeArray.baseAddress!,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &description)
                }
            }
        }
        guard status == noErr, let description else {
            throw DecodeError.formatDescription(status)
        }
        return description
    }
}
