package oros.concurrent

import std.collection.ArrayQueue
import std.sync.Monitor

/*
 * Fixed-capacity handoff channel. It holds at most `capacity` values; a send
 * that would exceed it waits for a receive, and a receive waits for a value.
 * Closing ends the channel for new sends, lets already queued values drain, and
 * then makes receives observe End. Capacity is hard: there is no internal
 * unbounded queue and no threshold-based backpressure.
 */
public class Channel<T> {
    private let gate = Monitor()
    private let capacity: Int64
    private let values = ArrayQueue<T>()
    private var closed = false

    public init(capacity: Int64) {
        if (capacity <= 0) { throw IllegalArgumentException("Channel capacity must be positive") }
        this.capacity = capacity
    }

    public prop size: Int64 {
        get() { synchronized(gate) { values.size } }
    }

    public prop isClosed: Bool {
        get() { synchronized(gate) { closed } }
    }

    /*
     * Waits for room, then stores one value. A closed channel rejects without
     * storing. The wait is cooperative and observes the caller's cancellation
     * only through the channel closing; it does not poll.
     */
    public func send(value: T): Unit {
        synchronized(gate) {
            while (values.size >= capacity && !closed) { gate.wait() }
            if (closed) { throw IllegalStateException("Channel is closed") }
            values.add(value)
            gate.notifyAll()
        }
    }

    /*
     * Non-blocking send: stores the value and returns true, or returns false
     * when the channel is full or closed. Useful where the caller must decide
     * instead of waiting.
     */
    public func trySend(value: T): Bool {
        synchronized(gate) {
            if (closed || values.size >= capacity) { return false }
            values.add(value)
            gate.notifyAll()
            true
        }
    }

    /*
     * Waits for one value. Returns the value while any queued value remains,
     * then None once closed and drained. `None` on an open, empty channel is
     * impossible: the call blocks instead.
     */
    public func receive(): Option<T> {
        synchronized(gate) {
            while (values.size == 0 && !closed) { gate.wait() }
            if (values.size == 0) { return None }
            let value = values.remove()
            gate.notifyAll()
            value
        }
    }

    /*
     * Ends new sends. Already queued values stay available to receivers; a
     * repeated close is a no-op. Blocked senders wake and observe the close.
     */
    public func close(): Unit {
        synchronized(gate) {
            closed = true
            gate.notifyAll()
        }
    }
}
