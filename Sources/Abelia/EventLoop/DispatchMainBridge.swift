#if os(Linux) || os(Android)
#if os(Linux)
import CLinuxSys
#endif
import Dispatch
import Glibc

@_silgen_name("_dispatch_get_main_queue_handle_4CF")
private func _abelia_dispatch_get_main_queue_handle_4CF() -> Int32

@_silgen_name("_dispatch_main_queue_callback_4CF")
private func _abelia_dispatch_main_queue_callback_4CF(_ msg: UnsafeMutableRawPointer?)

/// Bridges Swift's `@MainActor` / `libdispatch` main queue into a native event loop.
///
/// `_dispatch_main_queue_callback_4CF` asserts it is invoked on the process's main OS thread;
/// callers must guard with `isMainThread` (important when an `EpollEventLoop` runs on a
/// worker thread, such as under Swift Testing).
enum DispatchMainBridge {
    /// True only on the process's initial OS thread (tid == pid on Linux/Android).
    static var isMainThread: Bool {
        #if os(Linux)
        return abelia_is_main_thread() != 0
        #else
        return gettid() == getpid()
        #endif
    }

    /// Pollable file descriptor that becomes readable whenever work is enqueued on `DispatchQueue.main`.
    static var mainQueueFd: Int32 {
        _abelia_dispatch_get_main_queue_handle_4CF()
    }

    /// Drains all pending work on `DispatchQueue.main` / `@MainActor`.
    @MainActor
    static func drain() {
        guard isMainThread else { return }
        _abelia_dispatch_main_queue_callback_4CF(nil)
    }
}
#endif
