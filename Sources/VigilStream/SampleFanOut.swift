import Foundation

// The consumer fan-out: one live session's samples, mirrored to every
// attached consumer.
//
// Why a hand-rolled broadcaster and not N AsyncStreams: an `AsyncStream` is
// single-consumer by construction (its continuation resumes one iterator),
// and re-spawning a stream per consumer from the session task means N
// independent buffers with N independent failure modes. This type has one
// job — hold a list of continuations, call each — so the interesting
// property ("both consumers saw the same sample") is a fact about one
// obvious loop, not an emergent behaviour of several channels.
//
// Boundedness is deliberately absent: a consumer that is not parked simply
// misses the live sample (the next one catches it). Buffering live video to
// a shared, unbounded queue would grow without limit behind one stalled
// consumer and hand a decoder a jagged history; dropping for a consumer
// that is not asking is what a live feed means.
//
// `@unchecked Sendable`, and it earns it: every field below is behind one
// NSLock, and the only value that ever crosses (a gate) resumes at most
// once under that lock. Swift 6's `sending`-closure rule for
// `withTaskCancellationHandler` requires Sendable on `self` regardless —
// this class is the one lock-guarded island the design genuinely needs.

/// One consumer's parked `next()`, resumable at most once, ever.
///
/// `yield`, `detach` and `finish` race by design (a consumer cancelling
/// while a sample is in flight is normal), and a second resume is a fatal
/// error, so "who won" lives behind the fan-out's own lock — the
/// `OnceResume` shape from `RTSPProbe`, applied to `Sample?`.
final class ConsumerGate: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CheckedContinuation<Sample?, Never>?

    init(_ pending: CheckedContinuation<Sample?, Never>) {
        self.pending = pending
    }

    /// True when this call was the one that resumed — a sample delivered to
    /// a consumer that already left reads as false, which is how the yield
    /// loop counts real deliveries.
    @discardableResult
    func resume(with sample: Sample?) -> Bool {
        lock.lock()
        let cont = pending
        pending = nil
        lock.unlock()
        cont?.resume(returning: sample)
        return cont != nil
    }
}

/// An attached-consumer's identity: a stateless, Sendable token whose only
/// content is its address (`ObjectIdentifier`). Consumers never inspect it;
/// the fan-out keys everything off identity, so an empty class is enough —
/// and a Sendable one is *required*, because the cancellation handler that
/// detaches is a `sending` closure and may capture nothing non-Sendable.
final class ConsumerToken: @unchecked Sendable {}

/// The attached-consumer list of one live session.
final class SampleFanOut: @unchecked Sendable {
    private let lock = NSLock()
    /// Parked per token: a consumer has at most one waiter, the invariant
    /// the hub holds by consuming its stream sequentially.
    private var parked: [ObjectIdentifier: ConsumerGate] = [:]
    /// Tokens that have already detached — the memory that makes `detach`
    /// idempotent PER CONSUMER, so the refcount decrement happens exactly
    /// once no matter which of its two callers (explicit release, iterator
    /// deinit, cancel handler) arrives first or in what combination.
    private var detached: Set<ObjectIdentifier> = []
    private var finished = false
    private(set) var consumerCount = 0

    /// Register a consumer. Returns its token, the only handle `detach` takes.
    func attach() -> ConsumerToken {
        lock.lock()
        defer { lock.unlock() }
        consumerCount += 1
        return ConsumerToken()
    }

    /// Remove a consumer and end its `next()`. PER-TOKEN IDEMPOTENT: a
    /// second (third, tenth) detach of the same token changes nothing —
    /// neither the count nor the parked table. This is what lets a
    /// cancelled consumer's release path and the hub's own release path
    /// both run without double-counting.
    func detach(_ token: ConsumerToken) { detachNow(token) }

    /// Park one consumer's `next()`. Returns immediately with nil once the
    /// consumer has detached or the fan-out has finished, so a consumer on
    /// a dead or departed path can never hang.
    func next(for token: ConsumerToken) async -> Sample? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Sample?, Never>) in
                lock.lock()
                let id = ObjectIdentifier(token)
                if finished || detached.contains(id) {
                    lock.unlock()
                    cont.resume(returning: nil)
                    return
                }
                // One waiter per token: a second next() while one is parked
                // is a contract violation by the consumer, and the honest
                // answer is to end the stale wait, not to queue two.
                parked[id]?.resume(with: nil)
                parked[id] = ConsumerGate(cont)
                lock.unlock()
            }
        } onCancel: {
            // NO `await` may exist in this handler (the runtime traps on
            // one), and this handler is a `sending` closure — so it may
            // only touch Sendable state. Everything it needs is behind
            // SampleFanOut's own lock, and the class is @unchecked
            // Sendable for exactly that reason.
            self.detachNow(token)
        }
    }

    /// `detach` without any suspension: safe to call from a cancellation
    /// handler, where an `await` would crash the process.
    private func detachNow(_ token: AnyObject) {
        lock.lock()
        let id = ObjectIdentifier(token)
        guard !detached.contains(id) else { lock.unlock(); return }
        detached.insert(id)
        consumerCount -= 1
        let waiting = parked.removeValue(forKey: id)
        lock.unlock()
        waiting?.resume(with: nil)   // one-shot: a racing yield already won, harmless
    }

    /// Mirror one sample to every parked consumer. Returns the number that
    /// actually took it — the session's counter, and the evidence a test
    /// reads when it asks "did BOTH consumers see this".
    @discardableResult
    func yield(_ sample: Sample) -> Int {
        lock.lock()
        guard !finished else { lock.unlock(); return 0 }
        // Only parked consumers take a sample now; the rest catch the next
        // one. A consumer that was not awaiting `next()` simply hasn't
        // asked yet — nothing is queued for it, and a decoder that reads
        // late skips the lag it caused, which is the honest live rule.
        let waiting = parked
        parked.removeAll()
        lock.unlock()
        var delivered = 0
        for (_, gate) in waiting {
            if gate.resume(with: sample) { delivered += 1 }
        }
        return delivered
    }

    /// End every consumer's stream, now and forever. Idempotent.
    func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let waiting = parked
        parked.removeAll()
        lock.unlock()
        for (_, gate) in waiting { gate.resume(with: nil) }
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }
}
