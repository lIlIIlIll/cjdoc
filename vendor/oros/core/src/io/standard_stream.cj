package oros.io

import oros.bytes.ByteView
import std.io.OutputStream

private class WriterOutputStream <: OutputStream {
    private let writer: Writer
    private let flusher: Flusher

    init(writer: Writer, flusher: Flusher) {
        this.writer = writer
        this.flusher = flusher
    }

    public func write(buffer: Array<Byte>): Unit {
        writeAll(ByteView(buffer), to: writer)
    }

    public func flush(): Unit { flusher.flush() }
}

/* Projects a flusher writer into a borrowed streaming output; close stays with the caller. */
public func asOutputStream<W>(writer: W): OutputStream where W <: Writer & Flusher {
    WriterOutputStream(writer, writer)
}
