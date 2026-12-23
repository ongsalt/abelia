public enum EventLoopError: Error, Sendable, CustomStringConvertible {
    case systemCallFailed(call: String, errno: Int32)

    public var description: String {
        switch self {
        case .systemCallFailed(let call, let code):
            return "\(call) failed with errno \(code)"
        }
    }
}

/// Lightweight handle identifying a scheduled timer on an `EventLoop`.
public struct TimerToken: Hashable, Sendable {
    let rawValue: UInt64

    init(rawValue: UInt64) {
        self.rawValue = rawValue
    }
}

/// Thread-safe handle that wakes an `EventLoop` from any thread.
public struct EventLoopWakeup: Sendable {
    private let _wake: @Sendable () -> Void

    init(_ wake: @escaping @Sendable () -> Void) {
        self._wake = wake
    }

    public func wake() {
        _wake()
    }
}

/// Platform-neutral main-thread event loop abstraction.
///
/// Backends:
/// - Linux: `EpollEventLoop` (`epoll` + `eventfd` + `timerfd` + `libdispatch` 4CF)
/// - Future: Android `ALooper`, Windows `MsgWaitForMultipleObjects`, headless `TestEventLoop`
@MainActor
public protocol EventLoop: AnyObject {
    var wakeup: EventLoopWakeup { get }

    /// Enqueue work to execute on the loop's main thread and wake the loop.
    func post(_ work: @escaping @MainActor () -> Void)

    /// Schedule one-shot work to run after `delay`.
    @discardableResult
    func schedule(after delay: Duration, _ work: @escaping @MainActor () -> Void) -> TimerToken

    /// Cancel a previously scheduled timer (no-op if already fired or cancelled).
    func cancel(_ token: TimerToken)

    /// Run the loop until `stop()` is called.
    func run() throws(EventLoopError)

    /// Request loop termination after the current iteration.
    func stop()
}
