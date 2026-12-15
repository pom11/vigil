import MetalKit
import SwiftUI

/// The pixel host for one live tile: an `MTKView` bound to the default
/// device, drawing a solid clear color through a real render pass.
///
/// This is the host, not the renderer. What 2.4b nails down and nothing
/// more: the view exists, owns a device and a command queue, presents
/// every redraw, and the one place 2.5's pixel path will attach is
/// `TileSurfacePresenter.present` — a decompressed `CVPixelBuffer`
/// becomes a texture there and gets drawn over the clear. Until that
/// lands, the honest on-screen state is the chip word (card 2.0b: an
/// empty surface with a visible chip is a designed state, a faked frame
/// is not).
///
/// Why the presenter exists at all: an `MTKView` with no delegate never
/// acquires a drawable, so a delegate-less host would show an
/// undefined — not black — surface. The clear pass is what makes
/// "black, waiting" a drawn fact.
///
/// Redraw policy: `isPaused = true`, `enableSetNeedsDisplay = true` —
/// a live tile draws when something changed (a new frame, a resize),
/// never on a display-link timer that burns a GPU while nothing moves.
struct TileSurfaceView: NSViewRepresentable {
    func makeCoordinator() -> TileSurfacePresenter {
        TileSurfacePresenter()
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = context.coordinator.device
        view.delegate = context.coordinator
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm   // VigilDecode's output format
        view.clearColor = TileSurfacePresenter.clearColor
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        // Nothing dynamic yet: a future frame write reaches the
        // presenter, which flags the view for redraw. No state flows
        // SwiftUI -> here, because there is no frame state to flow.
    }
}

/// One surface's renderer: the Metal plumbing the host needs, kept off
/// the SwiftUI value type so device/queue lifetimes live in one object.
@MainActor
final class TileSurfacePresenter: NSObject, MTKViewDelegate {
    /// The waiting color — dark, neutral, unmistakably "no picture".
    static let clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.06, alpha: 1.0)

    /// The system default device, created once. `nil` on a machine with
    /// no Metal device (CI's headless VMs are that machine) — every
    /// draw path is guard-skipped, never fatal.
    let device: MTLDevice?

    private let commandQueue: MTLCommandQueue?

    override init() {
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        self.commandQueue = device?.makeCommandQueue()
        super.init()
    }

    // MTKViewDelegate: size changes need no bookkeeping until a texture
    // exists to re-fit; the render pass descriptor is rebuilt per draw.
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        present(clearedSurfaceIn: view)
    }

    /// The one present path, and the one hook 2.5 needs: a decoded
    /// buffer becomes a drawable-sized texture here and this pass draws
    /// it over the clear. Until then: clear, present, commit.
    private func present(clearedSurfaceIn view: MTKView) {
        guard let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue?.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        else { return }
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
