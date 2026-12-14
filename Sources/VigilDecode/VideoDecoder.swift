import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// One VideoToolbox decompression session: encoded samples in,
/// `CVPixelBuffer` out, synchronously.
///
/// The session is created against a `CMVideoFormatDescription` — built by
/// `SDPParameterSets` from the SDP's sprop, or from any equivalent source —
/// and every sample's picture data is re-framed to 4-byte AVCC and decoded
/// on the calling thread. Synchronous decoding is a deliberate choice for
/// this phase: a wall tile or a CLI frame wants "give me the next picture"
/// to return the picture, and reordering is not a latency problem until
/// something needs one.
///
/// Frames are decoded one at a time from a single caller. Not thread-safe
/// by design — one session belongs to one consumer; 2.1's StreamHub owns
/// fan-out above this type.
public final class VideoDecoder {

    /// The session's output callback and the synchronous decode share this
    /// box: a top-level C function cannot name a private nested type, so
    /// the box is internal and the nesting is a naming convention. One
    /// decode on the stack at a time; a session is single-caller by
    /// contract.
    struct DecodeReturn {
        var imageBuffer: CVImageBuffer?
        var status: OSStatus = noErr
    }

    private let codec: VigilCodec
    private let formatDescription: CMVideoFormatDescription
    private var session: VTDecompressionSession?
    private var sawKeyframe = false

    /// The pixel format every output buffer arrives in. BGRA because it is
    /// what a tile draws and what the vImage scaler reads, and paying one
    /// GPU/CPU conversion inside VT beats threading YUV through every
    /// consumer downstream.
    public static let outputPixelFormat: OSType = kCVPixelFormatType_32BGRA

    public init(codec: VigilCodec,
                formatDescription: CMVideoFormatDescription) throws {
        self.codec = codec
        self.formatDescription = formatDescription
        var session: VTDecompressionSession?
        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: vigilDecodeOutputCallback,
            decompressionOutputRefCon: nil)
        let status = VTDecompressionSessionCreate(
            allocator: nil,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Self.outputPixelFormat,
            ] as CFDictionary,
            outputCallback: &record,
            decompressionSessionOut: &session)
        guard status == noErr, let session else {
            throw DecodeError.sessionCreation(status)
        }
        self.session = session
    }

    /// Decodes one access unit and returns its frame, or `nil` when the
    /// sample held no picture — a pure parameter-set or SEI unit after the
    /// strip. A first sample must be a keyframe: starting mid-GOP is a
    /// consumer bug, so it is reported as one (`awaitingKeyframe`) instead
    /// of a decode-status soup.
    public func decode(_ sample: EncodedSample) throws -> CVPixelBuffer? {
        guard let session else { throw DecodeError.closed }
        if !sawKeyframe {
            guard sample.isKeyframe else { throw DecodeError.awaitingKeyframe }
            sawKeyframe = true
        }

        let nalus = try NALUnits.split(sample.bytes, framing: sample.framing)
        let pictureNALUs = nalus.filter { !isParameterSet($0) }
        guard pictureNALUs.isEmpty == false else { return nil }

        // AVCC re-frame: always rebuilt, never passed through — so an
        // Annex-B input becomes a valid VideoToolbox sample and an
        // already-AVCC input loses its stripped parameter sets cleanly.
        var block = Data()
        for nal in pictureNALUs {
            block.appendAVCCLength(nal.count)
            block.append(nal)
        }

        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: nil,
            memoryBlock: nil,
            blockLength: block.count,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: block.count,
            flags: 0,
            blockBufferOut: &blockBuffer)
        guard status == noErr, let blockBuffer else {
            throw DecodeError.blockBuffer(status)
        }
        status = block.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: block.count)
        }
        guard status == noErr else {
            throw DecodeError.blockBuffer(status)
        }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(seconds: sample.presentationTime,
                                          preferredTimescale: 1000),
            decodeTimeStamp: .invalid)
        var sampleSizes = [block.count]
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: nil,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSizes,
            sampleBufferOut: &sampleBuffer)
        guard status == noErr, let sampleBuffer else {
            throw DecodeError.sampleBuffer(status)
        }

        var returned = DecodeReturn()
        let decodeStatus = withUnsafeMutablePointer(to: &returned) { box in
            VTDecompressionSessionDecodeFrame(
                session,
                sampleBuffer: sampleBuffer,
                flags: [], // no kVTDecodeFrame_EnableAsynchronousDecompression: synchronous
                frameRefcon: box,
                infoFlagsOut: nil)
        }
        guard decodeStatus == noErr else {
            throw DecodeError.decode(decodeStatus)
        }
        guard returned.status == noErr else {
            throw DecodeError.decode(returned.status)
        }
        // VT only ever emits CVPixelBuffer when the destination attributes
        // ask for a pixel format; a CVImageBuffer of any other kind would
        // be VT breaking its own contract.
        guard let image = returned.imageBuffer else { return nil }
        return unsafeDowncast(image, to: CVPixelBuffer.self)
    }

    /// Tears the session down. Decode after `close()` throws `.closed` —
    /// naming the mistake beats letting it surface as a status code from a
    /// session that is no longer there.
    public func close() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    private func isParameterSet(_ nal: Data) -> Bool {
        guard let header = nal.first else { return true }
        switch codec {
        case .h264:
            let kind = Int(header & 0x1F)
            return kind == 7 || kind == 8 // SPS, PPS
        case .h265:
            let kind = Int((header >> 1) & 0x3F)
            return (32...34).contains(kind) // VPS, SPS, PPS
        }
    }
}

/// The session's output callback. A top-level C function, not a closure:
/// it must convert to a function pointer, and a captureless function is
/// the only form that does. The imageBuffer arrives owned by nothing else
/// for this call's duration; the box holds it, and decode() hands it to
/// the caller as this session's frame.
private func vigilDecodeOutputCallback(
    outputRefCon: UnsafeMutableRawPointer?,
    sourceRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    flags: VTDecodeInfoFlags,
    imageBuffer: CVImageBuffer?,
    presentationTimeStamp: CMTime,
    presentationDuration: CMTime) {
    guard let sourceRefCon else { return }
    let box = sourceRefCon.assumingMemoryBound(to: VideoDecoder.DecodeReturn.self)
    box.pointee.status = status
    box.pointee.imageBuffer = imageBuffer
}
