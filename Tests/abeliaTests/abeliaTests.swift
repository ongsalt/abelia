import Testing
@testable import Abelia

@MainActor
@Test func epollEventLoopRunsPostedWorkAndTimers() throws {
    #if os(Linux)
    let loop = try EpollEventLoop()
    var events: [String] = []

    loop.post {
        events.append("posted")
    }

    let cancelled = loop.schedule(after: .milliseconds(5)) {
        events.append("should-not-run")
    }
    loop.cancel(cancelled)

    _ = loop.schedule(after: .milliseconds(15)) {
        events.append("timer")
        loop.stop()
    }

    try loop.run()
    #expect(events == ["posted", "timer"])
    #endif
}
