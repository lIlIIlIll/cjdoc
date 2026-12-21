package oros.concurrent

import std.collection.ArrayList
import std.sync.{AtomicInt64, Monitor}

class CancellationEntry {
    private let gate = Monitor()
    private var callback: Option<() -> Unit>
    private var runningOn: ?Thread = None

    init(callback: () -> Unit) { this.callback = Some(callback) }

    func deliver(): Unit {
        let action = synchronized(gate) {
            let saved = callback
            callback = None
            if (saved.isSome()) { runningOn = Some(Thread.currentThread) }
            saved
        }
        if (let Some(f) <- action) {
            try { f() } finally { synchronized(gate) { runningOn = None; gate.notifyAll() } }
        }
    }

    func quiet(): Unit {
        synchronized(gate) {
            callback = None
            // A successful unsubscribe is a quiescence guarantee. Reject an
            // attempt to wait on this very callback rather than returning a
            // false guarantee or deadlocking the entire notification list.
            if (let Some(owner) <- runningOn && owner.id == Thread.currentThread.id) {
                throw IllegalStateException("Cancellation callback cannot unsubscribe itself")
            }
            while (runningOn.isSome()) { gate.wait() }
        }
    }
}

class CancellationState {
    private let gate = Monitor()
    private var entries: Option<ArrayList<CancellationEntry>> = Some(ArrayList<CancellationEntry>())

    func requested(): Bool { synchronized(gate) { entries.isNone() } }

    func prepare(callback: () -> Unit): CancellationRegistration {
        CancellationRegistration(Some(this), Some(CancellationEntry(callback)))
    }

    func activate(entry: CancellationEntry): Unit {
        let immediately = synchronized(gate) {
            if (let Some(list) <- entries) { list.add(entry); false } else { true }
        }
        if (immediately) { entry.deliver() }
    }

    func unlink(entry: CancellationEntry): Unit {
        synchronized(gate) {
            if (let Some(list) <- entries) {
                var index: Int64 = 0
                while (index < list.size) {
                    if (refEq(list[index], entry)) { list.remove(at: index); break }
                    index++
                }
            }
        }
    }

    private func detachLocked(): ?ArrayList<CancellationEntry> {
        let saved = entries
        entries = None
        saved
    }

    func cancel(): Unit { deliverCancellation(synchronized(gate) { detachLocked() }) }

    func publish(ticket: CancellationPublication): Bool {
        synchronized(gate) {
            if (let Some(saved) <- detachLocked()) { ticket.accept(saved); true } else { false }
        }
    }

    func take(ticket: CancellationPublication): ?ArrayList<CancellationEntry> {
        synchronized(gate) { ticket.take() }
    }
}

public class CancellationRegistration {
    private let state: Option<CancellationState>
    private let entry: Option<CancellationEntry>

    init(state: Option<CancellationState>, entry: Option<CancellationEntry>) {
        this.state = state
        this.entry = entry
    }

    func activate(): Unit {
        if (let Some(e) <- entry) { state.getOrThrow().activate(e) }
    }

    public func unsubscribe(): Unit {
        if (let Some(e) <- entry) {
            state.getOrThrow().unlink(e)
            e.quiet()
        }
    }
}

let emptyRegistration = CancellationRegistration(None, None)

public struct CancellationToken {
    private let state: Option<CancellationState>
    public static let none = CancellationToken(None)

    init(state: Option<CancellationState>) { this.state = state }

    public prop isCancellationRequested: Bool {
        get() {
            if (let Some(active) <- state) { active.requested() } else { false }
        }
    }

    func prepare(onCancel: () -> Unit): CancellationRegistration {
        if (let Some(active) <- state) { active.prepare(onCancel) } else { emptyRegistration }
    }

    public func subscribe(onCancel: () -> Unit): CancellationRegistration {
        let registration = prepare(onCancel)
        registration.activate()
        registration
    }
}

public class CancellationSource {
    private let state = CancellationState()
    public let token: CancellationToken

    public init() { token = CancellationToken(Some(state)) }

    public func cancel(): Unit { state.cancel() }

    /** Preallocate a publication ticket without requesting cancellation.
     * A true publish transfers delivery responsibility to its winning caller. */
    public func preparePublication(): CancellationPublication { CancellationPublication(state) }
}

let installedScope = ThreadLocal<TaskScope>()
let continuationScope = ThreadLocal<Bool>()
let scopeSequence = AtomicInt64(0)

public class TaskScope {
    public let identity: Int64
    private let gate = Monitor()
    private let cancellation = CancellationSource()
    private var draining = false
    private var remaining: Int64 = 0
    @When[test]
    private var nextRegistrationError: Option<Error> = None

    init() { identity = scopeSequence.fetchAdd(1) + 1 }

    public static func current(): Option<TaskScope> { installedScope.get() }

    public prop isCancellationRequested: Bool {
        get() { cancellation.token.isCancellationRequested }
    }

    public func registerRetirement(onStop: () -> Unit): RetirementRegistration {
        register(onStop, false)
    }

    protected func registerIORetirement(onStop: () -> Unit): RetirementRegistration {
        register(onStop, true)
    }

    private func register(onStop: () -> Unit, continuationAllowed: Bool): RetirementRegistration {
        synchronized(gate) {
            if (!canRegisterHere(continuationAllowed)) {
                throw IllegalStateException("Scope registration requires its active owner task")
            }
            remaining++
        }
        var result: Option<RetirementRegistration> = None
        var stop: Option<CancellationRegistration> = None
        try {
            let subscriber = cancellation.token.prepare(onStop)
            stop = Some(subscriber)
            checkRetirementRegistration()
            let registration = RetirementRegistration(this, subscriber)
            /* Already-stopped activation can synchronously call user code.
             * Everything needed for the successful return now exists. */
            subscriber.activate()
            result = Some(registration)
            registration
        } finally {
            if (result.isNone()) {
                if (let Some(subscriber) <- stop) { subscriber.unsubscribe() }
                unregistered()
            }
        }
    }

    @When[test]
    private func checkRetirementRegistration(): Unit {
        let injected = synchronized(gate) {
            let failure = nextRegistrationError
            nextRegistrationError = None
            failure
        }
        if (let Some(error) <- injected) { throw error }
    }

    @When[!test]
    private func checkRetirementRegistration(): Unit { () }

    @When[test]
    public func failNextRetirementRegistrationForTest(error: Error): Unit {
        synchronized(gate) {
            if (nextRegistrationError.isSome()) {
                throw IllegalStateException("A retirement registration error is already armed")
            }
            nextRegistrationError = Some(error)
        }
    }

    private func canRegisterHere(continuationAllowed: Bool): Bool {
        if (let Some(current) <- installedScope.get()) {
            return refEq(current, this) && (!draining ||
                (continuationAllowed && remaining != 0 && continuationScope.get().getOrDefault({ => false })))
        }
        false
    }

    /*
     * Only an already registered composition may dispatch a continuation.
     * Its parent registration pins the original owner during draining; each
     * nested request still creates its own retirement entry on that owner.
     */
    protected func continueIO(body: () -> Unit): Unit {
        if (let Some(current) <- installedScope.get()) {
            if (!refEq(current, this)) { throw IllegalStateException("Foreign continuation owner") }
        } else {
            throw IllegalStateException("Missing continuation owner")
        }
        spawn {
            installedScope.set(Some(this))
            continuationScope.set(Some(true))
            try { body() } finally {
                continuationScope.set(None)
                installedScope.set(None)
            }
        }
        ()
    }


    func requestCancel(): Unit { cancellation.cancel() }

    func drain(): Unit {
        synchronized(gate) { draining = true }
        try { cancellation.cancel() }
        finally { synchronized(gate) { while (remaining != 0) { gate.wait() } } }
    }

    func unregistered(): Unit {
        synchronized(gate) {
            remaining--
            if (remaining == 0) { gate.notifyAll() }
        }
    }
}

public class RetirementRegistration {
    private let gate = Monitor()
    private let owner: TaskScope
    private let subscriber: CancellationRegistration
    private var done = false

    init(owner: TaskScope, subscriber: CancellationRegistration) {
        this.owner = owner
        this.subscriber = subscriber
    }

    public func retired(): Unit {
        subscriber.unsubscribe()
        synchronized(gate) {
            if (done) { return }
            owner.unregistered()
            done = true
        }
    }
}

/* Crossing the SDK Future with an uncaught Error can replace its object and
 * emit diagnostics. Carry the original outcome as data after scope drain. */
private enum ScopedOutcome<T> {
    | Value(T)
    | Failed(Exception)
    | Panicked(Error)

    func value(): T {
        match (this) {
            case Value(result) => result
            case Failed(problem) => throw problem
            case Panicked(problem) => throw problem
        }
    }
}

public class ScopeTask<T> {
    private let task: Future<ScopedOutcome<T>>
    private let owner: TaskScope

    /* The join handle exists before the SDK can start executing the body.
     * Once spawn returns, storing its Future cannot lose the task. */
    init(owner: TaskScope, body: () -> T, drained!: ?() -> Unit = None) {
        this.owner = owner
        this.task = spawn {
            try {
                installedScope.set(Some(owner))
                let result = try { body() }
                    finally {
                        try { owner.drain() }
                        finally {
                            installedScope.set(None)
                            if (let Some(notify) <- drained) { notify() }
                        }
                    }
                ScopedOutcome<T>.Value(result)
            } catch (failure: Exception) { ScopedOutcome<T>.Failed(failure) }
              catch (failure: Error) { ScopedOutcome<T>.Panicked(failure) }
        }
    }

    public func requestCancel(): Unit { owner.requestCancel() }

    public func await(): T { task.get().value() }

    /** Observes the SDK future without waiting. A value proves that the task
     * returned and its owned retirements drained; propagates a task failure. */
    public func tryAwait(): ?T { task.tryGet().map { result => result.value() } }
}

public func spawnScoped<T>(body: () -> T): ScopeTask<T> {
    ScopeTask<T>(TaskScope(), body)
}

/** Signals after the task's owned registrations drain, before the task
 * becomes joinable. `notify` must not throw, block or join this task. */
public func spawnScopedAfterDrain<T>(body: () -> T, notify: () -> Unit): ScopeTask<T> {
    ScopeTask<T>(TaskScope(), body, drained: Some(notify))
}

/*
 * A cooperative concurrency limiter. `acquire` blocks the calling task until a
 * permit is free; the returned token releases it exactly once, including when
 * the caller throws. This is not an I/O admission decision: a provider that
 * cannot take work reports Busy instead of waiting.
 */
public class Limiter {
    private let gate = Monitor()
    private let capacity: Int64
    private var inUse: Int64 = 0
    @When[test]
    private var nextPermitError: Option<Error> = None

    public init(capacity: Int64) {
        if (capacity <= 0) { throw IllegalArgumentException("Limiter capacity must be positive") }
        this.capacity = capacity
    }

    public prop available: Int64 {
        get() { synchronized(gate) { capacity - inUse } }
    }

    public func acquire(): Permit {
        synchronized(gate) {
            while (inUse >= capacity) { gate.wait() }
            reservePermit()
        }
    }

    /*
     * Non-blocking form for callers that must not wait (for example a backend
     * that reports capacity exhaustion instead of queuing). Returns None when
     * every permit is in use.
     */
    public func tryAcquire(): Option<Permit> {
        synchronized(gate) {
            if (inUse >= capacity) { return None }
            Some(reservePermit())
        }
    }

    /* The monitor is held. Do not charge a permit until allocation succeeds. */
    private func reservePermit(): Permit {
        let permit = allocatePermit()
        inUse++
        permit
    }

    @When[!test]
    private func allocatePermit(): Permit { Permit(this) }

    @When[test]
    private func allocatePermit(): Permit {
        if (let Some(error) <- nextPermitError) { nextPermitError = None; throw error }
        Permit(this)
    }

    @When[test]
    func failNextPermitForTest(error: Error): Unit {
        synchronized(gate) { nextPermitError = Some(error) }
    }

    func release(): Unit {
        synchronized(gate) {
            if (inUse <= 0) { throw IllegalStateException("Limiter permit released twice") }
            inUse--
            gate.notifyAll()
        }
    }
}

public class Permit <: Resource {
    private let gate = Monitor()
    private let limiter: Option<Limiter>
    private var released = false

    init(limiter: Limiter) { this.limiter = Some(limiter) }

    public func isClosed(): Bool { synchronized(gate) { released } }

    /*
     * Idempotent, including under concurrent callers: the "released" latch and
     * the single return of quota happen under one lock, so two tasks closing
     * the same permit cannot free quota twice.
     */
    public func close(): Unit {
        let first = synchronized(gate) {
            if (released) {
                false
            } else {
                released = true
                true
            }
        }
        if (first) {
            if (let Some(owner) <- limiter) { owner.release() }
        }
    }
}
