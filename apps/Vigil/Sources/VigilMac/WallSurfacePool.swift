import MetalKit
import SwiftUI

/// The 2.5 surface pool: one set of `MTKView` + presenter instances per
/// arrangement, created ONCE per arrangement and reused across every
/// device change thereafter — the card's law in type form: never per
/// frame, never per re-assignment.
///
/// "Per arrangement" is literal: switching 2 ⇄ 4 shows two distinct
/// sets, each with stable identity, each created on first use and
/// never rebuilt. The expensive per-surface work (Metal device/queue,
/// render pipeline, texture cache — `TileSurfacePresenter.init`) is
/// exactly the work the pool exists to do once.
///
/// Creation is a COUNTED fact (`createdSurfaceCount`), not an
/// inference from counts elsewhere: a test asserts identity of two
/// `surface(...)` calls AND that the creation counter never moved.
@MainActor
final class WallSurfacePool {
    /// One pooled cell surface: the view and the one presenter it will
    /// ever have. The presenter re-BINDS (`bind(frames:)`) across
    /// device changes; neither object is ever replaced.
    struct PooledSurface {
        let view: MTKView
        let presenter: TileSurfacePresenter
    }

    /// Every surface this pool has EVER built. Stays flat across
    /// arrangement re-selection and re-assignment — any rise while a
    /// cell is being re-pointed is the bug this card forbids.
    private(set) var createdSurfaceCount = 0

    private var sets: [WallArrangement: [PooledSurface]] = [:]

    /// The surface for `cell` of `arrangement`. First call per
    /// (arrangement, cell) creates; every later call returns THE SAME
    /// instance — identity, not equality, is the contract.
    func surface(arrangement: WallArrangement, cell: Int) -> PooledSurface {
        precondition(arrangement.cells.contains(cell),
                     "cell \(cell) is not part of arrangement \(arrangement)")
        if let set = sets[arrangement] { return set[cell] }
        let made: [PooledSurface] = arrangement.cells.map { _ in
            createdSurfaceCount += 1
            // The presenter is built first so the view can name its
            // device and delegate at creation (no post-hoc wiring:
            // an MTKView without a delegate never draws its clear).
            let presenter = TileSurfacePresenter(frames: EmptyFrameRelay.shared)
            let view = MTKView()
            view.device = presenter.device
            view.delegate = presenter
            view.isPaused = true
            view.enableSetNeedsDisplay = true
            view.colorPixelFormat = .bgra8Unorm   // VigilDecode's output format
            view.clearColor = TileSurfacePresenter.clearColor
            presenter.attach(view)
            return PooledSurface(view: view, presenter: presenter)
        }
        sets[arrangement] = made
        return made[cell]
    }

    /// 2.5C defect 4: THE updateNSView path. When the arrangement
    /// changes, SwiftUI may keep the cell and hand `updateNSView` the
    /// view of the OLD pooled surface — whose delegate is the OLD
    /// presenter. Attaching that foreign view to the new presenter
    /// would leave a presenter drawing a view nothing shows.
    ///
    /// The pairing law, mechanical: a presenter is only ever attached
    /// to the view it was BUILT with. A foreign view is refused (false)
    /// and the own pairing is re-asserted; the view's own delegate
    /// still owns it, and the cell's real view arrives once SwiftUI
    /// builds the new identity (WallView ids every cell by
    /// (arrangement, cell), so it must).
    @discardableResult
    func attach(_ nsView: MTKView, arrangement: WallArrangement, cell: Int) -> Bool {
        let surface = self.surface(arrangement: arrangement, cell: cell)
        guard nsView === surface.view else {
            surface.presenter.attach(surface.view)   // keep the built pairing
            return false
        }
        surface.presenter.attach(nsView)
        return true
    }
}

/// The relay a never-yet-pointed pooled surface draws from: a mailbox
/// nobody writes and nobody reads — "black, waiting" until
/// `PooledTileSurface.updateNSView` binds the cell's real tile relay.
///
/// A shared instance: it holds nothing per-instance, and a fresh one
/// per surface would be a mailbox with no address and no meaning.
@MainActor
enum EmptyFrameRelay {
    static let shared = DecodedFrameRelay()
}

/// One wall cell's surface, drawn from the pool.
///
/// `makeNSView` fires once per cell identity (SwiftUI keeps a cell's
/// identity across device re-assignment because the cell index is the
/// id); the pooled view is RETURNED, not built, so no re-assignment
/// can construct an `MTKView`. Re-assignment lands in
/// `updateNSView`, which rebinds the pooled presenter to the new
/// tile's relay and re-attaches the (same) view.
struct PooledTileSurface: NSViewRepresentable {
    let pool: WallSurfacePool
    let arrangement: WallArrangement
    let cell: Int
    /// The tile whose decoded frames this cell shows. Changing it is
    /// the re-assignment the pool absorbs — no view is rebuilt.
    let frames: DecodedFrameRelay?

    func makeNSView(context: Context) -> MTKView {
        let surface = pool.surface(arrangement: arrangement, cell: cell)
        bind(surface)
        return surface.view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        // 2.5C: the attach goes THROUGH the pool, which refuses a view
        // that is not this cell's own (arrangement-change survival).
        pool.attach(nsView, arrangement: arrangement, cell: cell)
        bind(pool.surface(arrangement: arrangement, cell: cell))
    }

    @MainActor
    private func bind(_ surface: WallSurfacePool.PooledSurface) {
        surface.presenter.bind(frames: frames ?? EmptyFrameRelay.shared)
    }
}
