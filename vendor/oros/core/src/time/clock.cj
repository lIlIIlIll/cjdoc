package oros.time

import std.core.Duration
import std.sync.Monitor
import std.time.{DateTime, MonoTime}

/// Calendar time for absolute UTC dates, never for measuring elapsed time.
/// Implementations shared by multiple callers must be safe for concurrent reads.
public interface UtcClock {
    func nowUTC(): DateTime
}

/*
 * Identity token for one monotonic clock domain. Two instants may be compared
 * only when they were produced from the same token, which is why equality here
 * is reference identity rather than a numeric value.
 *
 * Public construction exists so an external clock implementation can create a
 * domain of its own. It cannot be used to relabel a raw MonoTime as belonging
 * to a domain it came from; wrapping is trusted interoperability, not proof of
 * provenance.
 */
public class ClockDomain {
    /*
     * The one domain every SystemClock reads. A process-wide token makes two
     * independent SystemClock instances interoperable without a registry.
     */
    private static let systemDomain: ClockDomain = ClockDomain()

    public init() {}

    public static func system(): ClockDomain { systemDomain }
}

/*
 * A point on one monotonic clock domain, with the standard Duration
 * arithmetic. It is not a wall-clock timestamp, and values from different
 * domains are never comparable.
 */
public struct MonotonicInstant <: Comparable<MonotonicInstant> {
    private let origin: ClockDomain
    private let at: MonoTime

    public init(at: MonoTime, domain!: ClockDomain = ClockDomain.system()) {
        this.origin = domain
        this.at = at
    }

    public prop domain: ClockDomain {
        get() { origin }
    }

    /* Raw interoperability. Callers must not mix domains through this value. */
    public func toMonoTime(): MonoTime { at }

    public operator func +(right: Duration): MonotonicInstant { MonotonicInstant(at + right, domain: origin) }

    public operator func -(right: Duration): MonotonicInstant { MonotonicInstant(at - right, domain: origin) }

    /* Signed elapsed time. Cross-domain subtraction is an argument error. */
    public operator func -(right: MonotonicInstant): Duration {
        requireSameDomain(right, "subtract")
        at - right.at
    }

    public func compare(other: MonotonicInstant): Ordering {
        requireSameDomain(other, "compare")
        at.compare(other.at)
    }

    private func requireSameDomain(other: MonotonicInstant, operation: String): Unit {
        if (!refEq(origin, other.origin)) {
            throw IllegalArgumentException("Cannot ${operation} instants from different clock domains")
        }
    }
}

/* A cancellation handle for one scheduled wake. */
public interface WakeToken {
    func cancelWake(): Unit
}

/*
 * The clock an I/O host reads "now" from and schedules deadlines on. One
 * implementation must drive both, or an injected clock could not settle a
 * deadline when its own notion of time advances.
 */
public interface Clock {
    func now(): MonotonicInstant
    func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken
}

class ClockAlarm <: WakeToken {
    private let gate = Monitor()
    private var cancelled = false
    private var running = false

    init(at: MonoTime, onDue: () -> Unit) {
        spawn {
            let deliver = synchronized(gate) {
                var remaining = at - MonoTime.now()
                while (!cancelled && remaining > Duration.Zero) {
                    gate.wait(timeout: remaining)
                    remaining = at - MonoTime.now()
                }
                if (cancelled) { false } else { running = true; true }
            }
            if (deliver) {
                try { onDue() } finally {
                    synchronized(gate) { running = false; gate.notifyAll() }
                }
            }
        }
    }

    /* Suppresses an unclaimed callback; waits for a claimed one to exit. */
    public func cancelWake(): Unit {
        synchronized(gate) {
            cancelled = true
            gate.notifyAll()
            while (running) { gate.wait() }
        }
    }
}

/* The real monotonic clock. Accepts only system-domain deadlines. */
public class SystemClock <: Clock & UtcClock {
    public init() {}

    public func nowUTC(): DateTime { DateTime.nowUTC() }

    public func now(): MonotonicInstant { MonotonicInstant(MonoTime.now()) }

    public func scheduleWake(at: MonotonicInstant, onDue: () -> Unit): WakeToken {
        if (!refEq(at.domain, ClockDomain.system())) {
            throw IllegalArgumentException("SystemClock cannot wait on a foreign clock domain")
        }
        ClockAlarm(at.toMonoTime(), onDue)
    }
}
