import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import XCTest
import VigilCore
import VigilDecode
import VigilStream
@testable import VigilMac

/// 2.4c decode teeth: the production consumer, fed samples a REAL
/// encoder wrote (2.2's law, kept: offline decode tests run on encoder
/// bytes, never synthetic NALs), answering `.decoded` with a frame the
/// relay actually holds.
@MainActor
final class VigilTileDecoderTests: XCTestCase {
    private static let harness = try! TileDecodeHarness.encode(codec: .h264,
                                                               width: 64, height: 64,
                                                               frames: 4)

    private func plan(harness output: TileDecodeHarness.Output) -> TilePlan {
        TilePlan(profile: StreamProfile(id: "101", role: .main, codec: "h264",
                                        width: 64, height: 64, fps: 5),
                 parameterSets: StreamParameterSets(vps: nil,
                                                    sps: output.parameterSets[0],
                                                    pps: output.parameterSets[1]))
    }

    // Teeth #2: the whole production decode path — plan from the
    // probe's shape, samples from a real encoder — yields at least one
    // decoded CVPixelBuffer, in the relay, at the encoded size.
    func testProductionDecodeYieldsRealPixelBuffersIntoTheRelay() throws {
        let output = Self.harness
        let relay = DecodedFrameRelay()
        var consumer = makeVigilConsumer(plan: plan(harness: output), frames: relay)

        var outcomes: [FrameOutcome] = []
        for sample in output.samples {
            let tileSample = TileSample(codec: "h264", data: sample.bytes,
                                        timestamp: sample.presentationTime,
                                        isKeyframe: sample.isKeyframe)
            let outcome = consumer.consume(tileSample)
            outcomes.append(outcome)
            if case .blocked = outcome { break }
        }
        XCTAssertEqual(outcomes.first, .decoded,
                       "a real encoder's IDR did not decode: \(outcomes)")
        XCTAssertEqual(outcomes.filter { $0 == .decoded }.count, output.samples.count,
                       "a real GOP did not decode clean: \(outcomes)")

        let frame = try XCTUnwrap(relay.latestFrame(), "nothing reached the relay")
        XCTAssertEqual(CVPixelBufferGetWidth(frame), 64)
        XCTAssertEqual(CVPixelBufferGetHeight(frame), 64)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame),
                       VideoDecoder.outputPixelFormat)
        consumer.close()
    }

    // The pre-IDR law, across the seam: a delta before the first
    // keyframe is `.awaitingKeyframe` INSIDE, `.skipped` OUT — 2.2's
    // reading of its own error, carried, not swallowed.
    func testPreKeyframeSampleSkipsRatherThanBlocks() {
        let output = Self.harness
        let relay = DecodedFrameRelay()
        var consumer = makeVigilConsumer(plan: plan(harness: output), frames: relay)
        // The second harness sample is a P frame; offered first, no
        // decoder has seen its keyframe.
        let p = output.samples[1]
        let outcome = consumer.consume(TileSample(codec: "h264", data: p.bytes,
                                                  timestamp: p.presentationTime,
                                                  isKeyframe: false))
        XCTAssertEqual(outcome, .skipped, "awaitingKeyframe leaked as blocked/decoded")
    }

    // The honest refusal: a codec VigilDecode does not speak is a
    // sentence, on the first sample — never silence, never a spinner.
    func testUnknownCodecRefusesWithASentence() {
        let plan = TilePlan(profile: StreamProfile(id: "101", role: .main, codec: "mpeg4",
                                                   width: 64, height: 64, fps: 5),
                            parameterSets: nil)
        var consumer = makeVigilConsumer(plan: plan, frames: DecodedFrameRelay())
        let outcome = consumer.consume(TileSample(codec: "mpeg4", data: Data([0x01]),
                                                  timestamp: 0, isKeyframe: true))
        guard case .blocked(let sentence) = outcome else {
            return XCTFail("an unspeakable codec answered \(outcome)")
        }
        XCTAssertTrue(sentence.contains("mpeg4"), sentence)
    }

    // 2.4's law, now load-bearing: parameter sets missing is a visible
    // sentence — the plan's nil case, at the consumer boundary.
    func testPlanWithoutParameterSetsRefusesVisibly() {
        let plan = TilePlan(profile: StreamProfile(id: "102", role: .sub, codec: "h264",
                                                   width: 64, height: 64, fps: 5),
                            parameterSets: nil)
        var consumer = makeVigilConsumer(plan: plan, frames: DecodedFrameRelay())
        let outcome = consumer.consume(TileSample(codec: "h264", data: Data([0x01]),
                                                  timestamp: 0, isKeyframe: true))
        guard case .blocked(let sentence) = outcome else {
            return XCTFail("a parameter-less plan answered \(outcome)")
        }
        XCTAssertTrue(sentence.contains("parameter sets"), sentence)
    }
}

// MARK: - App-local encode harness (2.2's discipline, re-expressed here)

/// A VTCompressionSession that produces what a device produces: framed
/// H.264 access units, real parameter sets. Copied in from 2.2's own
/// harness on purpose — root-package test code is not a product, and
/// an app test may not reach into another target's fixtures; importing
/// nothing but the public VigilDecode types is the seam doing its job.
enum TileDecodeHarness {
    struct Output {
        let codec: VigilCodec
        let parameterSets: [Data]
        let samples: [EncodedSample]
    }

    static func encode(codec: VigilCodec, width: Int, height: Int,
                       frames: Int) throws -> Output {
        let collector = FrameCollector()
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: collectCallback,
            refcon: Unmanaged.passUnretained(collector).toOpaque(),
            compressionSessionOut: &session)
        guard status == noErr, let session else {
            throw DecodeError.sessionCreation(status)
        }
        defer { VTCompressionSessionInvalidate(session) }

        for index in 0 ..< frames {
            let frame = try patternFrame(width: width, height: height, seed: index)
            let properties: CFDictionary? = index == 0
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
            guard encodeStatus == noErr else {
                throw HarnessFailure(label: "encode frame \(index): \(encodeStatus)")
            }
        }
        // Blocks until every output callback has run — the collector is
        // complete the moment this returns.
        let flushStatus = VTCompressionSessionCompleteFrames(
            session, untilPresentationTimeStamp: CMTime(value: .max, timescale: 1))
        guard flushStatus == noErr else {
            throw HarnessFailure(label: "flush: \(flushStatus)")
        }

        let encoded = collector.drain()
        guard encoded.count == frames else {
            throw HarnessFailure(label: "encoded count \(encoded.count)")
        }

        var parameterSets: [Data] = []
        var samples: [EncodedSample] = []
        for item in encoded {
            let description = try unwrap(CMSampleBufferGetFormatDescription(item),
                                         "format description")
            parameterSets = try h264ParameterSets(from: description)
            samples.append(EncodedSample(bytes: try avccData(of: item), framing: .avcc,
                                         isKeyframe: !notSync(item),
                                         presentationTime: CMTimeGetSeconds(
                                            CMSampleBufferGetOutputPresentationTimeStamp(item))))
        }
        return Output(codec: codec, parameterSets: parameterSets, samples: samples)
    }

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
        // Every sample verifies as 4-byte AVCC before it is ever
        // offered — the encoder's framing contract, checked at the
        // encoder, per 2.2's harness rule.
        _ = try NALUnits.split(data, framing: .avcc)
        return data
    }

    private static func h264ParameterSets(from description: CMVideoFormatDescription)
        throws -> [Data] {
        var sets: [Data] = []
        var index = 0
        while true {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            var count = 0
            var headerLength: Int32 = 0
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
        guard sets.count >= 2 else { throw HarnessFailure(label: "parameter sets") }
        return sets
    }

    private static func notSync(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer,
                                                                        createIfNecessary: false)
                as? [[String: Any]] else { return false }
        // The key is ABSENT on a sync sample — absent means sync.
        return attachments.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false
    }

    private static func unwrap<T>(_ value: T?, _ label: String) throws -> T {
        guard let value else { throw HarnessFailure(label: label) }
        return value
    }

    fileprivate final class FrameCollector: @unchecked Sendable {
        private var buffers: [CMSampleBuffer] = []
        private let lock = NSLock()

        func append(_ buffer: CMSampleBuffer) {
            lock.lock(); buffers.append(buffer); lock.unlock()
        }

        func drain() -> [CMSampleBuffer] {
            lock.lock(); defer { lock.unlock() }
            return buffers
        }
    }
}

/// The compression output callback, a top-level function pointer
/// (VideoToolbox takes C function pointers; a closure cannot carry
/// context anyway).
private func collectCallback(userContext: UnsafeMutableRawPointer?,
                             sourceFrameRefCon: UnsafeMutableRawPointer?,
                             status: OSStatus,
                             flags: VTEncodeInfoFlags,
                             sampleBuffer: CMSampleBuffer?) {
    guard status == noErr, let sampleBuffer, let userContext else { return }
    let collector = Unmanaged<TileDecodeHarness.FrameCollector>
        .fromOpaque(userContext).takeUnretainedValue()
    collector.append(sampleBuffer)
}

private struct HarnessFailure: Error {
    let label: String
}
