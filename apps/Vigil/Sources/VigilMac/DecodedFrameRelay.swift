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
/// arrived-handlers are fired OUTSIDE the lock (a handler may hop to the
/// main actor; resuming anything under this lock would invert it).
///
/// 2.5C handlers are KEYED BY OWNER, not one slot: a wall may show the
/// same tile in two cells (one tile, one relay, two presenters), and a
/// presenter that LEAVES a relay must clear only its own key. The
/// aacc1f5 single slot made the leaving presenter's clear erase whoever
/// had just arrived — the reviewer's swap / 2⇄4 freeze.
final class DecodedFrameRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var handlers: [ObjectIdentifier: @Sendable () -> Void] = [:]

    /// Install (or replace) `owner`'s redraw nudge. The presenter sets
    /// this to a closure that hops to main and marks its view dirty; the
    /// closure must not block — it runs on the pump task. Re-installing
    /// the same owner REPLACES its handler, never stacks.
    ///
    /// Lifecycle law: an owner that is done with this relay removes its
    /// own key (`removeArrivedHandler`). The dictionary keeps a dead
    /// owner's entry until then — one bounded entry per presenter, the
    /// app's surface count, and every handler holds only `weak self`.
    func installArrivedHandler(owner: AnyObject, _ handler: @escaping @Sendable () -> Void) {
        lock.lock(); handlers[ObjectIdentifier(owner)] = handler; lock.unlock()
    }

    /// Clear ONLY this owner's nudge. Idempotent.
    func removeArrivedHandler(owner: AnyObject) {
        lock.lock(); handlers.removeValue(forKey: ObjectIdentifier(owner)); lock.unlock()
    }

    /// Installed-handler count — the observation point for the
    /// ownership law (a presenter's wake is otherwise invisible without
    /// a drawable surface).
    var handlerCount: Int {
        lock.lock(); defer { lock.unlock() }
        return handlers.count
    }

    /// The pump's write point: replace the slot, then nudge every drawer.
    func deliver(_ buffer: CVPixelBuffer) {
        lock.lock()
        latest = buffer
        let nudges = Array(handlers.values)
        lock.unlock()
        for nudge in nudges { nudge() }
    }

    /// The draw path's read point (main, per frame): the current picture.
    func latestFrame() -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        return latest
    }
}
