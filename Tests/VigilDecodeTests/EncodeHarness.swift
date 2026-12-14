import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
@testable import VigilDecode

/// A VTCompressionSession that produces what a device produces: framed H.264
/// and H.265 access units, real parameter sets, real sample sizes.
///
/// Every offline decode test runs on bytes a real encoder wrote. Synthetic
/// NALs would test the parser and nothing else — an encoder writing a
/// slightly different SPS is exactly the drift the decoder must survive,
/// and a fixture transcribing one day's encoder output would age silently.
enum EncodeHarness {

    struct Output {
        let codec: VigilCodec
        let width: Int
        let height: Int
        /// Raw parameter-set NALs in stream order (`[SPS, PPS]` /
        /// `[VPS, SPS, PPS]`), as an SDP's sprop would carry them.
        let parameterSets: [Data]
        /// One `.avcc`-framed sample per encoded frame.
        let samples: [EncodedSample]
    }

    /// Encodes `frames` frames of a moving gradient. Frame 0 is forced
    /// keyframe and the rest are P frames — a real GOP, because a decoder
    /// that only swallows all-intra input has not been tested.
    static func encode(codec: VigilCodec, width: Int, height: Int,
                       frames: Int) throws -> Output {
        let collector = FrameCollector()
        var session: VTCompressionSession?
        let codecType: CMVideoCodecType = switch codec {
        case .h264: kCMVideoCodecType_H264
        case .h265: kCMVideoCodecType_HEVC
        }
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: codecType,
            encoderSpecification: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: vigilEncodeCollectCallback,
            refcon: Unmanaged.passUnretained(collector).toOpaque(),
            compressionSessionOut: &session)
        guard status == noErr, let session else {
            throw DecodeError.sessionCreation(status)
        }
        defer { VTCompressionSessionInvalidate(session) }

        for index in 0 ..< frames {
            let frame = try patternFrame(width: width, height: height, seed: index)
            let properties: CFDictionary?
            properties = index == 0
                ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
                : nil
            let encodeStatus = VTCompressionSessionEncodeFrame(
                session,
                imageBuffer: frame,
                presentationTimeStamp: CMTime(value: CMTimeValue(index) * 200, timescale: 6000),
                duration: CMTime(value: 200, timescale: 6000),
                frameProperties: properties,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil)
            XCTAssertEqual(encodeStatus, noErr, "encode frame \(index)")
        }
        // Blocks until every output callback has run — the collector is
        // complete the moment this returns, which is what makes the
        // assertions below meaningful.
        let flushStatus = VTCompressionSessionCompleteFrames(
            session,
            untilPresentationTimeStamp: CMTime(value: .max, timescale: 1))
        XCTAssertEqual(flushStatus, noErr, "flush")

        let encoded = collector.drain()
        XCTAssertEqual(encoded.count, frames, "one sample buffer per input frame")
        guard encoded.count == frames else {
            throw HarnessFailure(label: "encoded count")
        }

        var parameterSets: [Data] = []
        var samples: [EncodedSample] = []
        for (index, item) in encoded.enumerated() {
            let formatDescription = try harnessUnwrap(
                CMSampleBufferGetFormatDescription(item), "format description at \(index)")
            parameterSets = try parameterSetsFrom(formatDescription, codec: codec)
            let data = try avccData(of: item)
            samples.append(EncodedSample(bytes: data, framing: .avcc,
                                         isKeyframe: !notSync(item),
                                         presentationTime: CMTimeGetSeconds(
                                            CMSampleBufferGetOutputPresentationTimeStamp(item))))
        }
        return Output(codec: codec, width: width, height: height,
                      parameterSets: parameterSets, samples: samples)
    }

    /// The access unit's bytes. Every sample is verified to split as
    /// 4-byte AVCC before it is returned — an encoder that ever starts
    /// writing a different NAL length field fails here, at the number it
    /// chose, rather than feeding the decoder samples that split into
    /// nonsense.
    private static func avccData(of sampleBuffer: CMSampleBuffer) throws -> Data {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw HarnessFailure(label: "data buffer")
        }
        var pointer: UnsafeMutablePointer<CChar>?
        var length = 0
        let status = CMBlockBufferGetDataPointer(block, atOffset: 0,
                                                lengthAtOffsetOut: nil,
                                                totalLengthOut: &length,
                                                dataPointerOut: &pointer)
        guard status == kCMBlockBufferNoErr, let pointer else {
            throw DecodeError.blockBuffer(status)
        }
        let data = Data(bytes: pointer, count: length)
        _ = try NALUnits.split(data, framing: .avcc)
        return data
    }

    /// Pulls the encoder's own parameter sets — the bytes an SDP sprop
    /// would have carried for this stream.
    private static func parameterSetsFrom(_ description: CMVideoFormatDescription,
                                          codec: VigilCodec) throws -> [Data] {
        var sets: [Data] = []
        switch codec {
        case .h264:
            var index = 0
            var count = 0
            var headerLength: Int32 = 0
            while true {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    description, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: &count,
                    nalUnitHeaderLengthOut: &headerLength)
                guard status == noErr, let pointer, size > 0 else { break }
                sets.append(Data(bytes: pointer, count: size))
                index += 1
            }
        case .h265:
            var index = 0
            while true {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    description, parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil)
                guard status == noErr, let pointer, size > 0 else { break }
                sets.append(Data(bytes: pointer, count: size))
                index += 1
            }
        }
        XCTAssertFalse(sets.isEmpty, "\(codec.rawValue) parameter sets read back")
        return sets
    }

    /// One BGRA frame of a moving two-tone gradient, distinct per seed so
    /// an encoder could not deduplicate frames away.
    static func patternFrame(width: Int, height: Int, seed: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
            &buffer)
        guard status == kCVReturnSuccess, let buffer else {
            throw DecodeError.emptyPixelBuffer
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddress(buffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        for row in 0 ..< height {
            let value = UInt8((row &* 7 &+ seed &* 61) & 0xFF)
            memset(base! + row &* rowBytes, Int32(value), rowBytes)
        }
        return buffer
    }

    // MARK: - Sample buffer facts

    static func notSync(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer,
                                                                        createIfNecessary: false)
                as? [[String: Any]] else { return false }
        // The key is absent on a sync sample — absent means sync.
        return attachments.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
    }

    /// Collector box for the output callback: appended from whichever
    /// queue VideoToolbox chooses, drained after `CompleteEncoding`, which
    /// the docs guarantee has quiesced every callback first.
    fileprivate final class FrameCollector: @unchecked Sendable {
        private var buffers: [CMSampleBuffer] = []
        private let lock = NSLock()

        func append(_ buffer: CMSampleBuffer) {
            lock.lock()
            buffers.append(buffer)
            lock.unlock()
        }

        func drain() -> [CMSampleBuffer] {
            lock.lock()
            defer { lock.unlock() }
            return buffers
        }
    }
}

/// The compression side's output callback, a top-level function for the
/// same function-pointer reason as the decompression one.
private func vigilEncodeCollectCallback(userContext: UnsafeMutableRawPointer?,
                                        sourceFrameRefCon: UnsafeMutableRawPointer?,
                                        status: OSStatus,
                                        flags: VTEncodeInfoFlags,
                                        sampleBuffer: CMSampleBuffer?) {
    guard status == noErr, let sampleBuffer, let userContext else { return }
    let collector = Unmanaged<EncodeHarness.FrameCollector>
        .fromOpaque(userContext).takeUnretainedValue()
    collector.append(sampleBuffer)
}

/// The harness's own failure: a step that cannot proceed, named, with no
/// borrowed status code.
private struct HarnessFailure: Error {
    let label: String
}

private func harnessUnwrap<T>(_ value: T?, _ label: String) throws -> T {
    guard let value else { throw HarnessFailure(label: label) }
    return value
}

func XCTThrowUnwrapOptional<T>(_ value: T?, _ label: String) throws -> T {
    guard let value else { throw DecodeError.emptyPixelBuffer }
    return value
}
