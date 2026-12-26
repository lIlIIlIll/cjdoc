package oros.concurrent

import std.collection.ArrayList

/** Reserve before an owning subsystem commits a state transition. Publishing
 * never calls observers; the winner must deliver outside its subsystem locks.
 * Neither step waits for consumers or proves their resources retired. */
public class CancellationPublication {
    private let source: CancellationState
    private var pending: ?ArrayList<CancellationEntry> = None
    private var won = false

    init(source: CancellationState) { this.source = source }

    // Called only by the source under the same monitor that protects its list.
    func accept(entries: ArrayList<CancellationEntry>): Unit {
        pending = Some(entries)
        won = true
    }

    func take(): ?ArrayList<CancellationEntry> {
        if (!won) { throw IllegalStateException("This ticket did not publish cancellation") }
        let claimed = pending
        pending = None
        claimed
    }

    /** Returns true once, when the source first becomes requested via this ticket. */
    public func publish(): Bool { source.publish(this) }

    /** Deliver the claimed registrations, preserving the first callback failure.
     * On a winning ticket, subsequent or reentrant deliveries are no-ops, not joins.
     * Throws IllegalStateException on a ticket that never won. */
    public func deliver(): Unit { deliverCancellation(source.take(this)) }
}

func deliverCancellation(pending: ?ArrayList<CancellationEntry>): Unit {
    if (let Some(list) <- pending) {
        // A throwing observer must not strand any later callback or waiter.
        var firstException: ?Exception = None
        var firstError: ?Error = None
        for (entry in list) {
            try { entry.deliver() }
            catch (failure: Exception) {
                if (firstException.isNone() && firstError.isNone()) { firstException = Some(failure) }
            } catch (failure: Error) {
                if (firstException.isNone() && firstError.isNone()) { firstError = Some(failure) }
            }
        }
        if (let Some(failure) <- firstException) { throw failure }
        if (let Some(failure) <- firstError) { throw failure }
    }
}
