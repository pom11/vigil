import CoreVideo
import Metal
import MetalKit
import SwiftUI

/// The pixel host for one live tile: an `MTKView` bound to the default
/// device, drawing the LATEST decoded frame through a real render pass.
///
/// 2.4b shipped the host and the clear; 2.4c feeds it. Frames arrive
/// through a `DecodedFrameRelay` — the decode pump (any task) writes the
/// one-slot mailbox, the presenter (main) reads it per draw. Nothing
/// polls: the relay's arrived-handler marks the view dirty, and the
/// paused MTKView draws exactly when a frame (or a resize) happened.
struct TileSurfaceView: NSViewRepresentable {
    let frames: DecodedFrameRelay

    func makeCoordinator() -> TileSurfacePresenter {
        TileSurfacePresenter(frames: frames)
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.device
        view.delegate = context.coordinator
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm   // VigilDecode's output format
        view.clearColor = TileSurfacePresenter.clearColor
        context.coordinator.attach(view)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.attach(nsView)   // idempotent; keeps the weak handle fresh
    }
}

/// One surface's renderer: the Metal plumbing the host needs, kept off
/// the SwiftUI value type so device/queue/cache lifetimes live in one
/// object.
///
/// The 2.4b law holds verbatim: an `MTKView` with no delegate never
/// acquires a drawable, so the clear pass still runs when there is no
/// frame — a black, waiting surface is a drawn fact, not an undefined
/// one. And the honesty rule survives 2.4c: `device == nil` on a
/// machine with no Metal device (CI's headless VMs are that machine),
/// every draw path is guard-skipped, never fatal, never faked.
@MainActor
final class TileSurfacePresenter: NSObject, MTKViewDelegate {
    /// The waiting color — dark, neutral, unmistakably "no picture".
    /// Also the letterbox color behind an aspect-fit frame.
    static let clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0)

    /// The system default device, created once. `nil` on a machine with
    /// no Metal device — every draw path is guard-skipped, never fatal.
    let device: MTLDevice?

    private let commandQueue: MTLCommandQueue?

    /// The relay this presenter draws from. A `var` on purpose: the 2.5
    /// surface pool reuses one presenter (and its pipeline/texture
    /// setup) across device changes — `bind(frames:)` is the re-point,
    /// and the one-time work in `init` is exactly why the card forbids
    /// recreating surfaces per re-assignment.
    private var frames: DecodedFrameRelay

    private let pipelineState: MTLRenderPipelineState?
    private let textureCache: CVMetalTextureCache?

    /// The current draw target — readable (`private(set)`) because the
    /// 2.5C pool-attachment law ("a view is only ever attached to the
    /// presenter it was built with") has no other honest observation
    /// point from a headless test.
    private(set) weak var view: MTKView?

    init(frames: DecodedFrameRelay) {
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        self.commandQueue = device?.makeCommandQueue()
        self.frames = frames

        // The blit pipeline: a 4-vertex strip, the shader in
        // TileSurface.metal, the default.metallib the app target builds.
        // No sampler binding: the fragment function carries its own
        // `constexpr sampler`, which is the point of shipping the shader
        // source at all.
        var pipeline: MTLRenderPipelineState?
        if let device, let library = device.makeDefaultLibrary(),
           let vertex = library.makeFunction(name: "tile_vertex_default"),
           let fragment = library.makeFunction(name: "tile_fragment_bgra") {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = fragment
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try? device.makeRenderPipelineState(descriptor: descriptor)
        }
        self.pipelineState = pipeline

        // Zero attributes: the cache exists to pin CVBuffers as Metal
        // textures, nothing more. Flushed lazily per draw — one live
        // frame per tile, so the cache holds at most a handful of
        // entries before each flush.
        var cache: CVMetalTextureCache?
        if let device,
           CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
            == kCVReturnSuccess {
            self.textureCache = cache
        } else {
            self.textureCache = nil
        }

        super.init()

        installArrivedHandler()
    }

    /// 2.5's reuse hook: point this presenter at a different tile's
    /// mailbox, keeping everything expensive (device, queue, pipeline,
    /// texture cache, the `MTKView` itself) exactly where it is.
    ///
    /// 2.5C: the PREVIOUS relay loses ONLY this presenter's key — two
    /// cells may share one relay (one tile shown twice), and clearing
    /// the relay wholesale froze the cell that stayed (aacc1f5).
    func bind(frames newFrames: DecodedFrameRelay) {
        guard newFrames !== frames else { return }
        frames.removeArrivedHandler(owner: self)
        frames = newFrames
        installArrivedHandler()
    }

    /// The one handler install, shared by `init` and `bind`.
    ///
    /// Pump -> main, the relay's whole job: the handler runs on the
    /// pump task, so it must only hop — the view touch is main-actor
    /// law (`MTKView` is UI-actor), and a Task is exactly the hop.
    private func installArrivedHandler() {
        frames.installArrivedHandler(owner: self) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let view = self.view else { return }
                view.setNeedsDisplay(view.bounds)
            }
        }
    }

    /// Keep the weak draw target. Idempotent, called from both NSView
    /// lifecycle hooks — and only EVER through `WallSurfacePool.attach`
    /// on the wall, which enforces the pairing law.
    func attach(_ view: MTKView) {
        self.view = view
    }

    // MTKViewDelegate: size changes need no bookkeeping — the draw
    // re-fits from `drawableSize` every time; the render pass descriptor
    // is rebuilt per draw.
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue?.makeCommandBuffer()
        else { return }
        // Frame first: texture blit over the clear, aspect-fit.
        // No frame (or no pipeline on a no-shader build): the 2.4b
        // clear-only pass, which still presents — "black, waiting"
        // stays a drawn fact.
        //
        // 2.5C reviewer law: the CVMetalTexture token must OUTLIVE this
        // function — `CVMetalTextureGetTexture` does not retain it, so
        // dropping it at the end of `texture(for:)` can return the
        // backing storage while the pass is still sampling (torn
        // frames). It is pinned into the completion handler below, the
        // documented retention point.
        var pinnedImage: CVMetalTexture?
        if let frame = frames.latestFrame(),
           let texture = texture(for: frame, pinning: &pinnedImage),
           let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor),
           let pipeline = pipelineState {
            var vertices = Self.fitQuad(frameSize: CGSize(
                width: CVPixelBufferGetWidth(frame),
                height: CVPixelBufferGetHeight(frame)),
                drawableSize: view.drawableSize)
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&vertices,
                                   length: MemoryLayout<TileVertex>.stride * 4, index: 0)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
        } else if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor) {
            encoder.endEncoding()
        }
        // The block is owned by the command buffer until it fires after
        // the GPU is done, and the capture keeps the token alive that
        // long — the earliest legal release point for the sampled
        // texture's CV token.
        commandBuffer.addCompletedHandler { _ in
            withExtendedLifetime(pinnedImage) {}
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// Pin one decoded CVBuffer as a Metal texture through the cache.
    /// The CVMetalTexture is the cache's token for the frame; the
    /// MTLTexture it yields is what the pass samples. The token is
    /// written to `pinning` so the CALLER can keep it alive through
    /// command-buffer completion — see the draw path.
    private func texture(for buffer: CVPixelBuffer, pinning: inout CVMetalTexture?) -> MTLTexture? {
        guard let textureCache else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width > 0, height > 0 else { return nil }
        var imageRef: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, buffer, nil,
            .bgra8Unorm, width, height, 0, &imageRef)
        guard status == kCVReturnSuccess, let imageRef else { return nil }
        pinning = imageRef
        return CVMetalTextureGetTexture(imageRef)
    }

    /// One vertex: NDC position (already aspect-scaled) and texture uv.
    /// Layout matches `TileVertexIn` in TileSurface.metal exactly —
    /// two float2s, 8-byte aligned, no padding.
    struct TileVertex {
        var position: SIMD2<Float>
        var uv: SIMD2<Float>
    }

    /// Aspect-fit quad, triangle-strip order. v runs 1→0 with y −1→+1 so
    /// texture row 0 (the CVBuffer's top row) lands at the drawable's
    /// top: Metal's NDC y is up, CoreVideo's rows are top-down, this is
    /// the only place the two conventions meet.
    private static func fitQuad(frameSize: CGSize,
                                drawableSize: CGSize) -> [TileVertex] {
        var scale = SIMD2<Float>(1, 1)
        if frameSize.width > 0, frameSize.height > 0,
           drawableSize.width > 0, drawableSize.height > 0 {
            let fit = min(Float(drawableSize.width / frameSize.width),
                          Float(drawableSize.height / frameSize.height))
            scale = SIMD2<Float>(fit * Float(frameSize.width) / Float(drawableSize.width),
                                 fit * Float(frameSize.height) / Float(drawableSize.height))
        }
        let s = scale
        return [
            TileVertex(position: SIMD2<Float>(-s.x, -s.y), uv: SIMD2<Float>(0, 1)),
            TileVertex(position: SIMD2<Float>(-s.x,  s.y), uv: SIMD2<Float>(0, 0)),
            TileVertex(position: SIMD2<Float>( s.x, -s.y), uv: SIMD2<Float>(1, 1)),
            TileVertex(position: SIMD2<Float>( s.x,  s.y), uv: SIMD2<Float>(1, 0)),
        ]
    }
}
