package oros.io

import oros.time.Clock

/** Only a TCP binding may opt in. Delegate before issuing the syscall. */
public interface AttachedTcpReadShutdown <: AttachedProvider {
    func invokeShutdownRead(admission: Admission, context: CallContext, nativeBytes: Int64): Unit
}

/** Actual execution, independent of stop arbitration and cleanup failures. */
public enum TcpReadShutdownOutcome {
    | NotExecuted
    | Succeeded
    | Failed(Int32)
}

/** Replaces publish for receive shutdown. After delegation, release the
 * authority and call ProviderHost.authorityRetired only after sealing here. */
public interface ProviderTcpReadShutdown {
    func publishReadShutdown(admission: Admission, completion: Completion, outcome: TcpReadShutdownOutcome): Unit
}

protected class TcpReadShutdownControl <: ClockedIO {
    private let state: FileState

    init(state: FileState) { this.state = state }

    public prop clock: Clock { get() { state.engine.clockSource() } }

    public func shutdownRead(options!: IOOptions = IOOptions()): Unit {
        state.engine.shutdownRead(state, options)
    }
}

protected func tcpReadShutdownControl(views: StreamViews): Option<TcpReadShutdownControl> {
    if (let Some(state) <- views.direct.tcpOptionState()) {
        if (state.readShutdownBound) { return Some(TcpReadShutdownControl(state)) }
    }
    None
}

func validReceiveRecord(a: Admission, completion: Completion, outcome: ?TcpReadShutdownOutcome): Bool {
    if (!a.shuttingRead) { return outcome.isNone() }
    if (completion.value != 0 || a.invalidReadRecord) { return false }
    if (let Some(fact) <- outcome) {
        return validShutdownOutcome(fact, completion, a.delegated)
    }
    false
}

func validShutdownOutcome(fact: TcpReadShutdownOutcome, result: Completion, delegated: Bool): Bool {
    if (let NotExecuted <- fact) { return !result.succeeded }
    if (!delegated || result.raised.isSome() || result.raisedError.isSome()) { return false }
    let stopped = result.status == IOErrorKind.Cancelled.statusCode || result.status == IOErrorKind.Closed.statusCode ||
        result.status == IOErrorKind.TimedOut.statusCode
    if (let Failed(code) <- fact) {
        if (code <= 0) { return false }
        if (result.status == code) { return result.causeNativeStatus == 0 || result.causeNativeStatus == code }
        if (!stopped || result.laterCauseCount == 0) { return false }
        let (kind, native, _) = result.laterCause(result.laterCauseCount - 1)
        return result.causeNativeStatus == 0 && kind == IOErrorKind.Other.statusCode && native == code
    }
    result.causeNativeStatus == 0 && (result.succeeded || stopped)
}
