package oros.io

import oros.time.{Clock, MonotonicInstant, SystemClock, WakeToken}
import std.sync.AtomicInt64

/*
 * Async/Direct chain and limit readers (async interfaces §6.6). Both carry one
 * composition slot: the constructor copies the input references only, the
 * first normal empty read from a member advances the chain permanently, and
 * the limited view caps every lower request to the remaining allowance.
 * Neither wrapper closes its members.
 */

/* The first clock drives wakeups. Its internal view also carries the complete
 * deadline footprint through single-input wrappers without a new public API. */
class ChainClock <: Clock {
    private let first: Clock
    let size: Int64
    let memberAt: (Int64) -> Clock

    init(first: Clock, size: Int64, memberAt: (Int64) -> Clock) {
        this.first = first
        this.size = size
        this.memberAt = memberAt
    }

    public func now(): MonotonicInstant { first.now() }
    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken { first.scheduleWake(at, onDue) }
    func checkMembers(options: IOOptions): Unit {
        for (i in 0..size) { options.checkClock(memberAt(i)) }
    }
}

private func chainClockOf<R>(inputs: Array<R>): Clock where R <: ClockedIO {
    if (inputs.size == 0) { return SystemClock() }
    let first = inputs[0].clock
    if (inputs.size == 1) { return first }
    ChainClock(first, inputs.size, { i => inputs[i].clock })
}

/*
 * Sequential read shared by both facades: `read` awaits or calls the current
 * member, `advance` stores the new index under the call gate. A normal empty
 * read advances and continues; a failure leaves the index where it was.
 */
func runChainRead<R>(call: CompositeCall, inputs: Array<R>, current: Int64, destination: Array<Byte>,
    read: (R, Array<Byte>) -> Int64, advance: (Int64) -> Unit): Int64 {
    var index = current
    while (index < inputs.size) {
        call.check()
        let count = try {
            read(inputs[index], destination)
        } catch (error: IOException) {
            /* Child order still matters: the index never advances on failure. */
            throw call.failure(error, error.transferred)
        }
        requireToolCount(count, destination.size, "Reader")
        if (count != 0) { return commitToolResult(call, count, count) }
        /*
         * Only a normal request that observed an empty member advances, and it
         * advances even if a stop latched meanwhile: the child EOF already
         * happened while the slot was held, so never revisiting it is not a
         * post-stop data action. Failures above never reach here.
         */
        advance(index + 1)
        index++
    }
    commitToolResult(call, 0, Int64(0))
}

public class AsyncChainReader<R> <: AsyncReader where R <: AsyncReader {
    private let inputs: Array<R>
    private let clockValue: Clock
    private let slot: CompositeResource
    private var next: Int64 = 0

    public init(inputs: Array<R>) {
        this.inputs = inputs.clone()
        this.clockValue = chainClockOf(this.inputs)
        this.slot = CompositeResource(clockValue, ownsTerminal: false)
    }

    public prop clock: Clock {
        get() { clockValue }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        let empty: Option<Int64> = if (destination.size == 0) { Some(0) } else { None }
        slot.start(options, empty, { call =>
            runChainRead(call, inputs, next, destination,
                { input, target => input.read(target, options: call.options).await() },
                { index => this.next = index })
        })
    }
}

public class DirectChainReader<R> <: DirectReader where R <: DirectReader {
    private let inputs: Array<R>
    private let clockValue: Clock
    private let slot: CompositeResource
    private var next: Int64 = 0

    public init(inputs: Array<R>) {
        this.inputs = inputs.clone()
        this.clockValue = chainClockOf(this.inputs)
        this.slot = CompositeResource(clockValue, ownsTerminal: false)
    }

    public prop clock: Clock {
        get() { clockValue }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let empty: Option<Int64> = if (destination.size == 0) { Some(0) } else { None }
        slot.run(options, empty, { call =>
            runChainRead(call, inputs, next, destination,
                { input, target => input.read(target, options: call.options) },
                { index => this.next = index })
        })
    }
}

/*
 * One bounded read shared by both facades. The lower request never exceeds the
 * remaining allowance; the allowance is reduced by the logically delivered
 * amount on both success and progress-bearing failure. Consuming a probe byte
 * past the limit is impossible because the request is capped, not merely
 * checked afterwards.
 */
func runLimitedRead(call: CompositeCall, destination: Array<Byte>, remaining: Int64,
    read: (Array<Byte>) -> Int64, deduct: (Int64) -> Unit): Int64 {
    /*
     * §5.1 entry order: the stop check precedes the current EOF, so an
     * exhausted limit still reports Cancelled/TimedOut for a non-empty legal
     * request rather than a healthy 0. Only a genuinely empty request bypassed
     * the slot above.
     */
    call.check()
    if (remaining == 0) { return commitToolResult(call, 0, Int64(0)) }
    let want = if (destination.size <= remaining) { destination.size } else { remaining }
    /* Array.slice shares storage, so the bounded view writes the caller prefix. */
    let target = if (want == destination.size) { destination } else { destination.slice(0, want) }
    let count = try {
        read(target)
    } catch (error: IOException) {
        requireToolPrefix(error.transferred, want, "Reader")
        deduct(error.transferred)
        throw call.failure(error, error.transferred)
    }
    requireToolCount(count, want, "Reader")
    deduct(count)
    commitToolResult(call, count, count)
}

public class AsyncLimitedReader<R> <: AsyncReader where R <: AsyncReader {
    private let input: R
    private let clockValue: Clock
    private let slot: CompositeResource
    private let remaining: AtomicInt64

    public init(input: R, limit: Int64) {
        if (limit < 0) { throw IllegalArgumentException("Negative read limit") }
        this.input = input
        this.clockValue = input.clock
        this.slot = CompositeResource(clockValue, ownsTerminal: false)
        this.remaining = AtomicInt64(limit)
    }

    public prop clock: Clock {
        get() { clockValue }
    }

    /* Instantaneous count, not a claim about how much the source can deliver. */
    public prop remainingLimit: Int64 {
        get() { remaining.load() }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Operation<Int64> {
        /*
         * Only a genuinely empty request bypasses the slot. Reaching the limit
         * is not an empty request: a cancelled or closed call still reports
         * its own class before the current EOF (§6.6).
         */
        let empty: Option<Int64> = if (destination.size == 0) { Some(0) } else { None }
        slot.start(options, empty, { call =>
            runLimitedRead(call, destination, remaining.load(),
                { target => input.read(target, options: call.options).await() },
                { amount => this.remaining.fetchAdd(-amount); () })
        })
    }
}

public class DirectLimitedReader<R> <: DirectReader where R <: DirectReader {
    private let input: R
    private let clockValue: Clock
    private let slot: CompositeResource
    private let remaining: AtomicInt64

    public init(input: R, limit: Int64) {
        if (limit < 0) { throw IllegalArgumentException("Negative read limit") }
        this.input = input
        this.clockValue = input.clock
        this.slot = CompositeResource(clockValue, ownsTerminal: false)
        this.remaining = AtomicInt64(limit)
    }

    public prop clock: Clock {
        get() { clockValue }
    }

    public prop remainingLimit: Int64 {
        get() { remaining.load() }
    }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        /* Same entry order as Async: limit zero is not an empty request. */
        let empty: Option<Int64> = if (destination.size == 0) { Some(0) } else { None }
        slot.run(options, empty, { call =>
            runLimitedRead(call, destination, remaining.load(),
                { target => input.read(target, options: call.options) },
                { amount => this.remaining.fetchAdd(-amount); () })
        })
    }
}
