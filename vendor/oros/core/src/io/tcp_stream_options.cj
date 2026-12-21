package oros.io

import oros.time.Clock

/*
 * Closed provider protocol for socket options on an already connected TCP
 * stream. The application-facing names, units and batch policy belong to
 * `oros.net`; this package carries only what a provider must execute, so
 * `oros.io` never depends on `oros.net`.
 *
 * A binding opts in through `ProviderEngine.bindTcpStream`; the adapter it
 * returns must implement `AttachedTcpStreamOptions`. A plain duplex binding has
 * no option capability, and the host exposes none for it.
 */
public enum ProviderTcpOption {
    | NoDelay
    | KeepAlive
    | ReceiveBuffer
    | SendBuffer
}

/** One typed setting. Buffer cases are positive `Int32` byte requests, not
 * promised kernel values. */
public enum ProviderTcpSetting {
    | NoDelay(Bool)
    | KeepAlive(Bool)
    | ReceiveBuffer(Int32)
    | SendBuffer(Int32)
}

/**
 * The option facet of one TCP binding. Each call carries one admitted control
 * request on the binding's dedicated control slot. The provider claims its
 * native permit per syscall and settles through the ordinary host completion
 * port: `publish` seals, `authorityRetired` returns the slot.
 *
 * `admitted.request` is only a carrier (`Flush`); the call itself names the
 * closed query or ordered batch. The settings array is borrowed for this
 * synchronous call only; a provider that keeps work in flight must encode it
 * before returning.
 */
public interface AttachedTcpStreamOptions <: AttachedProvider {
    /** Reports the effective kernel value in `Completion.value` with zero
     * transferred bytes: `0`/`1` for booleans, bytes for buffers. */
    func invokeTcpOptionQuery(admitted: AdmittedRequest, option: ProviderTcpOption): Unit

    /** Applies the list in order. A refusal keeps the already applied prefix
     * and reports the real failure with zero transferred bytes. */
    func invokeTcpOptionBatch(admitted: AdmittedRequest, settings: Array<ProviderTcpSetting>): Unit
}

/* Which closed control call an admission dispatches. Host-internal. */
enum TcpControlCall {
    | Query(ProviderTcpOption)
    | Batch(Array<ProviderTcpSetting>)
}

/**
 * The connected TCP option capability projected from an opted-in stream
 * binding. It holds no separate resource: every call uses one short-lived
 * control admission on the binding's own stop, deadline and retirement, so
 * `close`/`abort` still owns the only termination path.
 */
public struct TcpStreamSocketOptions {
    private let state: FileState

    init(state: FileState) { this.state = state }

    public prop clock: Clock { get() { state.engine.clockSource() } }

    /** Queries one option; returns the effective kernel value. */
    public func query(option: ProviderTcpOption, options!: IOOptions = IOOptions()): Int64 {
        state.engine.tcpOptionQuery(state, option, options)
    }

    /** Applies the ordered settings. A stop or native refusal keeps the
     * successfully applied prefix. */
    public func configure(settings: Array<ProviderTcpSetting>, options!: IOOptions = IOOptions()): Unit {
        configureFrom(settings.size, { index => settings[index] }, options: options)
    }

    /**
     * Materializes and applies `count` settings produced by `at`, without an
     * intermediate caller-owned packet. Values are read once, before the
     * admission installs the caller's deadline, and the closed packet's own
     * validation runs on exactly the materialized values.
     */
    public func configureFrom(count: Int64, at: (Int64) -> ProviderTcpSetting,
        options!: IOOptions = IOOptions()): Unit {
        state.engine.tcpOptionBatchFrom(state, count, at, options)
    }
}

/** The capability of a binding assembled by `bindTcpStream`, or `None` for any
 * ordinary stream binding. */
public func tcpStreamSocketOptions(views: StreamViews): Option<TcpStreamSocketOptions> {
    match (views.direct.tcpOptionState()) {
        case Some(state) => Some(TcpStreamSocketOptions(state))
        case None => None<TcpStreamSocketOptions>
    }
}
