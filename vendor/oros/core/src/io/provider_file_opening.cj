package oros.io

import oros.time.Clock

/** A file adapter that can acquire its initially empty file slot. This is an
 * ordinary, strictly zero-transfer admission whose value is the opened length. */
public interface AttachedOpeningFile <: AttachedProvider {
    func invokeOpen(admission: Admission, context: CallContext, nativeBytes: Int64): Unit
}

/** A one-use provider acquisition receipt, not an I/O facade. Its binding is
 * already owned by the host. Failure of `open` joins that binding's release. */
public class ProviderFileOpening {
    private let state: FileState
    private let file: ProviderReadOnlyFile

    init(state: FileState) {
        this.state = state
        file = ProviderReadOnlyFile(state)
    }

    public func open(options!: IOOptions = IOOptions()): (ProviderReadOnlyFile, Int64) {
        let length = state.engine.openBoundFile(state, options)
        (file, length)
    }
}

/** Sequential bytes from one opened file; carries no seek or write capability. */
public class ProviderReadOnlyFile <: DirectReader & DirectResource {
    private let state: FileState

    init(state: FileState) { this.state = state }
    public prop clock: Clock { get() { state.engine.clockSource() } }

    public func read(destination: Array<Byte>, options!: IOOptions = IOOptions()): Int64 {
        let capacity = min(destination.size, state.capabilities.maxPayloadBytes)
        state.engine.start(state, OperationRequest.ReadSeq(destination, capacity), options, capacity == 0, { n => n }).await()
    }

    public func close(options!: IOOptions = IOOptions()): Unit { state.engine.terminal(state, options, false).await() }
    public func abort(): Unit { state.engine.terminal(state, IOOptions(), true).await() }
    public func isClosed(): Bool { state.engine.isClosed(state) }
}

/** File terminal for a provider-owned resource with no data operations. */
public class ProviderFileTerminal <: DirectResource {
    private let state: FileState

    init(state: FileState) { this.state = state }
    public prop clock: Clock { get() { state.engine.clockSource() } }
    /** Samples the host fence, not physical release. A provider using this
     * to admit a dependent lease must hold the same lock that its Close uses
     * to seal its native handle, until it owns the lease. */
    public func admitsDependents(): Bool { state.engine.admitsDependentAcquisitions(state) }
    public func close(options!: IOOptions): Unit { state.engine.terminal(state, options, false).await() }
    public func abort(): Unit { state.engine.terminal(state, IOOptions(), true).await() }
    public func isClosed(): Bool { state.engine.isClosed(state) }
}
