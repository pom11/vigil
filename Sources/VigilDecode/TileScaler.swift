import Accelerate
import CoreVideo
import Foundation

/// vImage scaling for tile sizing: a decoded frame in, a resized BGRA frame
/// out, sized to the wall tile that will draw it.
///
/// The scaler is BGRA in, BGRA out — the format `VideoDecoder` emits and a
/// tile renders. Scaling to tile size before a tile draws is the whole
/// point: one decoded 1080p frame shared across a grid of 320x180 tiles
/// costs one scale each, not one blit-and-resample per draw.
public enum TileScaler {

    /// Rescales to `width` x `height`.
    ///
    /// The source is locked read-only — a decoded buffer may still be
    /// referenced by the decompressor unless VT flagged it modifiable, and
    /// a scaler that takes `.readOnly` cannot be the thing that corrupts a
    /// shared IOSurface. High-quality resampling is deliberate: tiles are
    /// large images shrunk hard, and bilinear defaults visibly alias.
    public static func scale(_ source: CVPixelBuffer,
                             width: Int, height: Int) throws -> CVPixelBuffer {
        guard width > 0, height > 0 else {
            throw DecodeError.invalidScaleSize(width: width, height: height)
        }
        let sourceFormat = CVPixelBufferGetPixelFormatType(source)
        guard sourceFormat == VideoDecoder.outputPixelFormat else {
            throw DecodeError.unsupportedSourceFormat(sourceFormat)
        }
        let sourceWidth = CVPixelBufferGetWidth(source)
        let sourceHeight = CVPixelBufferGetHeight(source)
        guard sourceWidth > 0, sourceHeight > 0 else {
            throw DecodeError.emptyPixelBuffer
        }

        var destination: CVPixelBuffer?
        let createStatus = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, VideoDecoder.outputPixelFormat,
            // IOSurface-backed so the result can go straight to a drawable
            // later (2.4's MTKView) without a copy.
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
            &destination)
        guard createStatus == kCVReturnSuccess, let destination else {
            throw DecodeError.emptyPixelBuffer
        }

        let lockFlags: CVPixelBufferLockFlags = [.readOnly]
        CVPixelBufferLockBaseAddress(source, lockFlags)
        defer { CVPixelBufferUnlockBaseAddress(source, lockFlags) }
        CVPixelBufferLockBaseAddress(destination, [])
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }

        guard let sourceBase = CVPixelBufferGetBaseAddress(source),
              let destinationBase = CVPixelBufferGetBaseAddress(destination) else {
            throw DecodeError.emptyPixelBuffer
        }
        var sourceBuffer = vImage_Buffer(
            data: sourceBase,
            height: vImagePixelCount(sourceHeight),
            width: vImagePixelCount(sourceWidth),
            rowBytes: CVPixelBufferGetBytesPerRow(source))
        var destinationBuffer = vImage_Buffer(
            data: destinationBase,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: CVPixelBufferGetBytesPerRow(destination))
        let error = vImageScale_ARGB8888(&sourceBuffer, &destinationBuffer, nil,
                                         vImage_Flags(kvImageHighQualityResampling))
        guard error == kvImageNoError else {
            throw DecodeError.scaling(error)
        }
        return destination
    }
}
