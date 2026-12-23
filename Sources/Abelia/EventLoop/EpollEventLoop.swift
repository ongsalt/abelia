#if os(Linux)
import CLinuxSys
import Glibc
import Synchronization

struct FdWatchToken: Hashable, Sendable {
    let rawValue: UInt64
}

struct PollHookToken: Hashable, Sendable {
    let rawValue: UInt64
}

/// Generic Linux `EventLoop` built on `epoll` + `eventfd` + `timerfd` + `libdispatch` 4CF.
///
/// Intentionally decoupled from Wayland; platform sources (Wayland, DBus, etc.) attach via
/// `watchFd` and `addPollHook`.
@MainActor
public final class EpollEventLoop: EventLoop {
    private enum InternalTag: UInt64 {
        case wake = 1
        case timer = 2
        case dispatchMain = 3
        case firstUserToken = 1024
    }

    private struct TimerEntry {
        let id: UInt64
        let deadline: ContinuousClock.Instant
        let work: @MainActor () -> Void
    }

    private struct FdWatch {
        let fd: Int32
        let handler: @MainActor (UInt32) -> Void
    }

    private struct PollHook {
        let beforePoll: @MainActor () -> Void
        let afterPoll: @MainActor () -> Void
    }

    private final class WakeState: Sendable {
        let fd: Mutex<Int32?>

        init(fd: Int32) {
            self.fd = Mutex(fd)
        }

        func signal() {
            fd.withLock { fd in
                guard let fd else { return }
                var value: UInt64 = 1
                _ = Glibc.write(fd, &value, MemoryLayout<UInt64>.size)
            }
        }

        func invalidate() {
            fd.withLock { $0 = nil }
        }
    }

    private let epollFd: OwnedFd
    private let wakeFd: OwnedFd
    private let timerFd: OwnedFd
    private let dispatchFd: Int32
    private let wakeState: WakeState

    private let postedWork = Mutex<[@MainActor () -> Void]>([])
    private var timers: [TimerEntry] = []
    private var watches: [UInt64: FdWatch] = [:]
    private var pollHooks: [(id: UInt64, hook: PollHook)] = []

    private var nextTokenId: UInt64 = InternalTag.firstUserToken.rawValue
    private var running = false
    private var stopRequested = false

    public var wakeup: EventLoopWakeup {
        let state = wakeState
        return EventLoopWakeup { state.signal() }
    }

    public init() throws(EventLoopError) {
        let efd = epoll_create1(Int32(EPOLL_CLOEXEC))
        guard efd >= 0 else {
            throw .systemCallFailed(call: "epoll_create1", errno: Glibc.errno)
        }
        self.epollFd = OwnedFd(raw: efd)

        let wfd = eventfd(0, Int32(EFD_NONBLOCK | EFD_CLOEXEC))
        guard wfd >= 0 else {
            throw .systemCallFailed(call: "eventfd", errno: Glibc.errno)
        }
        self.wakeFd = OwnedFd(raw: wfd)

        let tfd = timerfd_create(CLOCK_MONOTONIC, Int32(TFD_NONBLOCK | TFD_CLOEXEC))
        guard tfd >= 0 else {
            throw .systemCallFailed(call: "timerfd_create", errno: Glibc.errno)
        }
        self.timerFd = OwnedFd(raw: tfd)

        self.dispatchFd = DispatchMainBridge.isMainThread ? DispatchMainBridge.mainQueueFd : -1
        self.wakeState = WakeState(fd: wfd)

        try registerEpoll(fd: wakeFd.raw, events: EPOLLIN.rawValue, tag: InternalTag.wake.rawValue)
        try registerEpoll(fd: timerFd.raw, events: EPOLLIN.rawValue, tag: InternalTag.timer.rawValue)
        if dispatchFd >= 0 {
            try registerEpoll(
                fd: dispatchFd,
                events: EPOLLIN.rawValue,
                tag: InternalTag.dispatchMain.rawValue
            )
        }
    }

    deinit {
        wakeState.invalidate()
    }

    public func post(_ work: @escaping @MainActor () -> Void) {
        postedWork.withLock { $0.append(work) }
        wakeState.signal()
    }

    @discardableResult
    public func schedule(
        after delay: Duration,
        _ work: @escaping @MainActor () -> Void
    ) -> TimerToken {
        let id = allocateTokenId()
        let deadline = ContinuousClock.now + delay
        timers.append(TimerEntry(id: id, deadline: deadline, work: work))
        rearmTimerFd()
        return TimerToken(rawValue: id)
    }

    public func cancel(_ token: TimerToken) {
        let before = timers.count
        timers.removeAll { $0.id == token.rawValue }
        if timers.count != before {
            rearmTimerFd()
        }
    }

    public func stop() {
        stopRequested = true
        wakeState.signal()
    }

    func watchFd(
        _ fd: Int32,
        events: UInt32 = EPOLLIN.rawValue,
        handler: @escaping @MainActor (UInt32) -> Void
    ) throws(EventLoopError) -> FdWatchToken {
        let id = allocateTokenId()
        try registerEpoll(fd: fd, events: events, tag: id)
        watches[id] = FdWatch(fd: fd, handler: handler)
        return FdWatchToken(rawValue: id)
    }

    func unwatchFd(_ token: FdWatchToken) {
        guard let watch = watches.removeValue(forKey: token.rawValue) else { return }
        _ = epoll_ctl(epollFd.raw, EPOLL_CTL_DEL, watch.fd, nil)
    }

    func addPollHook(
        beforePoll: @escaping @MainActor () -> Void,
        afterPoll: @escaping @MainActor () -> Void
    ) -> PollHookToken {
        let id = allocateTokenId()
        pollHooks.append((id: id, hook: PollHook(beforePoll: beforePoll, afterPoll: afterPoll)))
        return PollHookToken(rawValue: id)
    }

    func removePollHook(_ token: PollHookToken) {
        pollHooks.removeAll { $0.id == token.rawValue }
    }

    public func run() throws(EventLoopError) {
        running = true
        stopRequested = false
        defer { running = false }

        var events = Array(repeating: epoll_event(), count: 32)

        while !stopRequested {
            drainPostedWork()
            if dispatchFd >= 0 {
                DispatchMainBridge.drain()
            }
            fireDueTimers()
            if stopRequested { break }

            let hooksSnapshot = pollHooks
            for entry in hooksSnapshot {
                entry.hook.beforePoll()
            }
            if stopRequested {
                for entry in hooksSnapshot {
                    entry.hook.afterPoll()
                }
                break
            }

            let count = events.withUnsafeMutableBufferPointer { buf in
                epoll_wait(epollFd.raw, buf.baseAddress!, Int32(buf.count), -1)
            }

            for entry in hooksSnapshot {
                entry.hook.afterPoll()
            }

            if count < 0 {
                let err = Glibc.errno
                if err == EINTR { continue }
                throw .systemCallFailed(call: "epoll_wait", errno: err)
            }

            for i in 0..<Int(count) {
                let ev = events[i]
                let tag = ev.data.u64
                switch tag {
                case InternalTag.wake.rawValue:
                    drainEventFd(wakeFd.raw)
                    drainPostedWork()
                case InternalTag.timer.rawValue:
                    drainTimerFd()
                    fireDueTimers()
                case InternalTag.dispatchMain.rawValue:
                    DispatchMainBridge.drain()
                default:
                    if let watch = watches[tag] {
                        watch.handler(ev.events)
                    }
                }
            }
        }
    }

    private func allocateTokenId() -> UInt64 {
        let id = nextTokenId
        nextTokenId &+= 1
        return id
    }

    private func registerEpoll(fd: Int32, events: UInt32, tag: UInt64) throws(EventLoopError) {
        var ev = epoll_event()
        ev.events = events
        ev.data.u64 = tag
        guard epoll_ctl(epollFd.raw, EPOLL_CTL_ADD, fd, &ev) == 0 else {
            throw .systemCallFailed(call: "epoll_ctl(ADD)", errno: Glibc.errno)
        }
    }

    private func drainEventFd(_ fd: Int32) {
        var value: UInt64 = 0
        while Glibc.read(fd, &value, MemoryLayout<UInt64>.size) > 0 {}
    }

    private func drainTimerFd() {
        var expirations: UInt64 = 0
        while Glibc.read(timerFd.raw, &expirations, MemoryLayout<UInt64>.size) > 0 {}
    }

    private func drainPostedWork() {
        while true {
            let batch = postedWork.withLock { queue -> [@MainActor () -> Void] in
                if queue.isEmpty { return [] }
                let taken = queue
                queue.removeAll(keepingCapacity: true)
                return taken
            }
            if batch.isEmpty { break }
            for work in batch {
                work()
            }
        }
    }

    private func fireDueTimers() {
        guard !timers.isEmpty else { return }
        let now = ContinuousClock.now
        var due: [TimerEntry] = []
        timers.removeAll { entry in
            if entry.deadline <= now {
                due.append(entry)
                return true
            }
            return false
        }
        if !due.isEmpty {
            due.sort { $0.deadline < $1.deadline }
            for entry in due {
                entry.work()
            }
            rearmTimerFd()
        }
    }

    private func rearmTimerFd() {
        var spec = itimerspec()
        if let earliest = timers.min(by: { $0.deadline < $1.deadline }) {
            let remaining = ContinuousClock.now.duration(to: earliest.deadline)
            let (secs, attos) = remaining.components
            if secs < 0 || (secs == 0 && attos <= 0) {
                spec.it_value.tv_sec = 0
                spec.it_value.tv_nsec = 1
            } else {
                spec.it_value.tv_sec = Int(secs)
                let nanos = Int(attos / 1_000_000_000)
                spec.it_value.tv_nsec = (secs == 0 && nanos == 0) ? 1 : nanos
            }
        }
        _ = timerfd_settime(timerFd.raw, 0, &spec, nil)
    }
}
#endif
