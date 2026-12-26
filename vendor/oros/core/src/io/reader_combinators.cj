package oros.io

/* Reads each source to its observed EOF before permanently advancing. */
public class ChainReader<R> <: Reader where R <: Reader {
    private let inputs: Array<R>
    private var currentIndex: Int64 = 0

    public init(inputs: Array<R>) {
        this.inputs = inputs.clone()
    }

    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0) { return 0 }
        while (currentIndex < inputs.size) {
            let count = inputs[currentIndex].read(destination)
            if (count < 0 || count > destination.size) {
                throw IllegalStateException("Reader returned an invalid byte count")
            }
            if (count == 0) {
                currentIndex++
                continue
            }
            return count
        }
        0
    }
}

/* Caps a borrowed reader without exposing its position or ownership. */
public class LimitedReader<R> <: Reader where R <: Reader {
    private let input: R
    private var remaining: Int64

    public init(input: R, limit: Int64) {
        if (limit < 0) { throw IllegalArgumentException("Negative read limit") }
        this.input = input
        this.remaining = limit
    }

    public prop remainingLimit: Int64 {
        get() { remaining }
    }

    public func read(destination: Array<Byte>): Int64 {
        if (destination.size == 0 || remaining == 0) { return 0 }
        if (destination.size <= remaining) {
            return readDirect(destination)
        }
        readLimited(destination, remaining)
    }

    private func readDirect(destination: Array<Byte>): Int64 {
        try {
            let count = input.read(destination)
            validateCount(count, destination.size)
            remaining -= count
            count
        } catch (e: IOException) {
            validateCount(e.transferred, destination.size)
            remaining -= e.transferred
            throw e
        }
    }

    private func readLimited(destination: Array<Byte>, requested: Int64): Int64 {
        /* Array.slice shares storage, so the bounded view writes into the caller's prefix. */
        let target = destination.slice(0, requested)
        try {
            let count = input.read(target)
            validateCount(count, requested)
            remaining -= count
            count
        } catch (e: IOException) {
            validateCount(e.transferred, requested)
            remaining -= e.transferred
            throw e
        }
    }
    private func validateCount(count: Int64, requested: Int64): Unit {
        if (count < 0 || count > requested) {
            throw IllegalStateException("Reader returned an invalid byte count")
        }
    }

}
