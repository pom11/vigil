import CoreVideo
import Foundation

/// The one-slot mailbox between a decode pump (background task) and one
/// tile's presenter (main).
///
/// One slot, not a queue: a tile shows the LATEST decoded frame, never a
/// backlog — a wall tile that renders a queue is a wall tile running
/// behind live. The draw path takes the frame, the pump path replaces it;
/// whoever is slower simply sees one frame less (or one frame older),
/// which is exactly what "live" costs and what 2.4's tiles agreed to pay.
///
/// Locking: the repo's own pattern (`VigilCore.MemorySecretStore`) —
/// NSLock behind SYNC methods only, never held across an await, and the
/// arrived-handler is fired OUTSIDE the lock (a handler may hop to the
/// main actor; resuming anything under this lock would invert it).
final class DecodedFrameRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var arrived: (@Sendable () -> Void)?

    /// Install (or clear) the redraw nudge. The presenter sets this to a
    /// closure that hops to main and marks its view dirty; the closure
    /// must not block — it runs on the pump task.
    func setArrivedHandler(_ handler: (@Sendable () -> Void)?) {
        lock.lock(); arrived = handler; lock.unlock()
    }

    /// The pump's write point: replace the slot, then nudge the drawer.
    func deliver(_ buffer: CVPixelBuffer) {
        lock.lock()
        latest = buffer
        let nudge = arrived
        lock.unlock()
        nudge?()
    }

    /// The draw path's read point (main, per frame): the current picture.
    func latestFrame() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }
}
