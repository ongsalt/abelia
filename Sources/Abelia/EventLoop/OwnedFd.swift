#if os(Linux) || os(Android)
import Glibc

/// RAII wrapper around an owned POSIX file descriptor (`~Copyable`, closed on `deinit`).
struct OwnedFd: ~Copyable {
    let raw: Int32

    init(raw: Int32) {
        precondition(raw >= 0, "OwnedFd requires a valid file descriptor")
        self.raw = raw
    }

    consuming func intoRaw() -> Int32 {
        let fd = raw
        discard self
        return fd
    }

    deinit {
        _ = Glibc.close(raw)
    }
}
#endif
