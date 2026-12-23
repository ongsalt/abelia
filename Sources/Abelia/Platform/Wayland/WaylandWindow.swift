#if os(Linux)
import Glibc
import WaylandClient
import WaylandClientProtocols

@_silgen_name("wl_display_get_fd")
private func _abelia_wl_display_get_fd(_ display: OpaquePointer) -> Int32

@_silgen_name("wl_display_get_error")
private func _abelia_wl_display_get_error(_ display: OpaquePointer) -> Int32

public struct SurfaceSize: Equatable, Sendable {
    public var width: Int32
    public var height: Int32

    public init(width: Int32, height: Int32) {
        self.width = width
        self.height = height
    }
}

public enum WaylandWindowError: Error, CustomStringConvertible {
    case missingRequiredGlobal(String)
    case protocolError(any Error)
    case eventLoopError(EventLoopError)

    public var description: String {
        switch self {
        case .missingRequiredGlobal(let name):
            return "Missing required Wayland global: \(name)"
        case .protocolError(let err):
            return "Wayland protocol error: \(err)"
        case .eventLoopError(let err):
            return "Event loop error: \(err)"
        }
    }
}

/// Attaches a `WaylandClient.Connection` to an `EpollEventLoop` using libwayland's
/// `prepareRead` / `flush` / `read` / `dispatchPending` protocol.
@MainActor
final class WaylandEventSource {
    private let connection: Connection
    private weak var loop: EpollEventLoop?
    private let wlFd: Int32

    private var watchToken: FdWatchToken?
    private var hookToken: PollHookToken?
    private var pendingRead: ReadGuard?
    private var onDisconnect: (@MainActor () -> Void)?

    init(
        connection: Connection,
        loop: EpollEventLoop,
        onDisconnect: @escaping @MainActor () -> Void
    ) throws(EventLoopError) {
        self.connection = connection
        self.loop = loop
        self.wlFd = _abelia_wl_display_get_fd(connection.display.raw)
        self.onDisconnect = onDisconnect

        // The fd watch only wakes epoll_wait; actual reading happens deterministically
        // in beforePoll/afterPoll so ReadGuard is never held while callbacks run.
        self.watchToken = try loop.watchFd(wlFd) { _ in }
        self.hookToken = loop.addPollHook(
            beforePoll: { [weak self] in self?.beforePoll() },
            afterPoll: { [weak self] in self?.afterPoll() }
        )
    }

    func detach() {
        pendingRead = nil
        if let token = hookToken.take() {
            loop?.removePollHook(token)
        }
        if let token = watchToken.take() {
            loop?.unwatchFd(token)
        }
        onDisconnect = nil
    }

    isolated deinit {
        detach()
    }

    private func beforePoll() {
        guard pendingRead == nil else { return }
        while true {
            if let read = connection.prepareRead() {
                pendingRead = consume read
                break
            }
            if connection.dispatchPending() < 0 {
                handleFailure()
                return
            }
        }
        _ = connection.flush()
    }

    private func afterPoll() {
        guard let read = pendingRead.take() else { return }
        var pfd = pollfd(fd: wlFd, events: Int16(POLLIN), revents: 0)
        if poll(&pfd, 1, 0) > 0 {
            _ = read.read()
        }
        // Dropping `read` without calling `read()` cancels it via `ReadGuard.deinit`.
        if connection.dispatchPending() < 0 || _abelia_wl_display_get_error(connection.display.raw) != 0 {
            handleFailure()
        }
    }

    private func handleFailure() {
        let callback = onDisconnect
        detach()
        callback?()
    }
}

/// Minimal Wayland toplevel window (ignores GNOME CSD for now; requests SSD when advertised).
@MainActor
public final class WaylandWindow {
    public let connection: Connection
    private var eventSource: WaylandEventSource?

    private let compositor: WlCompositor
    private let xdgWmBase: XdgWmBase
    private let decorationManager: ZxdgDecorationManagerV1?
    private let fractionalScaleManager: WpFractionalScaleManagerV1?
    private let viewporter: WpViewporter?

    private let surface: WlSurface
    private let xdgSurface: XdgSurface
    private let toplevel: XdgToplevel
    private let decoration: ZxdgToplevelDecorationV1?
    private let fractionalScale: WpFractionalScaleV1?
    private let viewport: WpViewport?

    public private(set) var logicalSize: SurfaceSize
    public private(set) var scaleFactor: Double = 1.0
    public private(set) var isConfigured = false
    public private(set) var frameCallbackPending = false

    private var pendingLogicalSize: SurfaceSize
    private var pendingConfigureSerial: UInt32?
    private var destroyed = false

    public var physicalSize: SurfaceSize {
        SurfaceSize(
            width: max(1, Int32((Double(logicalSize.width) * scaleFactor).rounded())),
            height: max(1, Int32((Double(logicalSize.height) * scaleFactor).rounded()))
        )
    }

    public var rawDisplay: OpaquePointer { connection.display.raw }
    public var rawSurface: OpaquePointer { surface.raw }

    public var onConfigured: (@MainActor (_ physicalSize: SurfaceSize, _ scale: Double) -> Void)?
    public var onFrameReady: (@MainActor () -> Void)?
    public var onCloseRequested: (@MainActor () -> Void)?

    public init(
        loop: EpollEventLoop,
        title: String,
        size: SurfaceSize = SurfaceSize(width: 800, height: 500)
    ) throws(WaylandWindowError) {
        self.connection = Connection()
        self.logicalSize = size
        self.pendingLogicalSize = size

        let globals: Globals
        do {
            globals = try Globals(connection: connection)
            _ = connection.roundtrip()
        } catch {
            throw .protocolError(error)
        }

        do {
            self.compositor = try globals.bind(to: WlCompositor.self, version: 1...6)
        } catch {
            throw .missingRequiredGlobal("wl_compositor")
        }

        do {
            self.xdgWmBase = try globals.bind(to: XdgWmBase.self, version: 1...6)
        } catch {
            throw .missingRequiredGlobal("xdg_wm_base")
        }

        self.decorationManager = try? globals.bind(to: ZxdgDecorationManagerV1.self, version: 1...1)
        self.fractionalScaleManager = try? globals.bind(
            to: WpFractionalScaleManagerV1.self, version: 1...1)
        self.viewporter = try? globals.bind(to: WpViewporter.self, version: 1...1)

        do {
            self.surface = try compositor.createSurface()
            self.xdgSurface = try xdgWmBase.getXdgSurface(surface: surface)
            self.toplevel = try xdgSurface.getToplevel()
            try toplevel.setTitle(title)
            try toplevel.setAppId("dev.abelia.playground")

            if let decorationManager {
                let deco = try decorationManager.getToplevelDecoration(toplevel: toplevel)
                try deco.setMode(.serverSide)
                self.decoration = deco
            } else {
                self.decoration = nil
            }

            if let fractionalScaleManager, let viewporter {
                self.fractionalScale = try fractionalScaleManager.getFractionalScale(surface: surface)
                self.viewport = try viewporter.getViewport(surface: surface)
            } else {
                self.fractionalScale = nil
                self.viewport = nil
            }
        } catch {
            throw .protocolError(error)
        }

        setupCallbacks()

        do {
            self.eventSource = try WaylandEventSource(
                connection: connection,
                loop: loop,
                onDisconnect: { [weak self] in
                    self?.onCloseRequested?()
                }
            )
        } catch {
            throw .eventLoopError(error)
        }

        // Initial empty commit asks the compositor for the first xdg_surface.configure.
        do {
            try surface.commit()
            _ = connection.flush()
        } catch {
            throw .protocolError(error)
        }
    }

    private func setupCallbacks() {
        xdgWmBase.onEvent = { [weak self] event in
            if case .ping(let serial) = event {
                try? self?.xdgWmBase.pong(serial: serial)
            }
        }

        fractionalScale?.onEvent = { [weak self] event in
            guard let self else { return }
            if case .preferredScale(let scale120) = event, scale120 > 0 {
                let nextScale = Double(scale120) / 120.0
                if nextScale != self.scaleFactor {
                    self.scaleFactor = nextScale
                    if self.isConfigured {
                        self.onConfigured?(self.physicalSize, self.scaleFactor)
                    }
                }
            }
        }

        toplevel.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .configure(let w, let h, _):
                let nextW = w > 0 ? w : self.logicalSize.width
                let nextH = h > 0 ? h : self.logicalSize.height
                self.pendingLogicalSize = SurfaceSize(width: nextW, height: nextH)
            case .close:
                self.onCloseRequested?()
            default:
                break
            }
        }

        xdgSurface.onEvent = { [weak self] event in
            guard let self else { return }
            if case .configure(let serial) = event {
                self.logicalSize = self.pendingLogicalSize
                self.pendingConfigureSerial = serial
                self.isConfigured = true
                self.onConfigured?(self.physicalSize, self.scaleFactor)
            }
        }
    }

    /// Acknowledges any pending `xdg_surface.configure` and updates `wp_viewport` destination.
    /// Call right before presenting a frame matching `physicalSize`.
    public func ackPendingConfigure() {
        if let serial = pendingConfigureSerial.take() {
            try? xdgSurface.ackConfigure(serial: serial)
        }
        if let viewport {
            try? viewport.setDestination(width: logicalSize.width, height: logicalSize.height)
        }
    }

    /// Registers a `wl_surface.frame` callback for the upcoming commit/present.
    public func requestFrameCallback() {
        guard !frameCallbackPending, !destroyed else { return }
        frameCallbackPending = true
        do {
            try surface.frame { [weak self] _ in
                guard let self else { return }
                self.frameCallbackPending = false
                self.onFrameReady?()
            }
        } catch {
            frameCallbackPending = false
        }
    }

    public func flush() {
        _ = connection.flush()
    }

    public func destroy() {
        guard !destroyed else { return }
        destroyed = true
        eventSource?.detach()
        eventSource = nil
        try? decoration?.destroy()
        try? fractionalScale?.destroy()
        try? viewport?.destroy()
        try? toplevel.destroy()
        try? xdgSurface.destroy()
        try? surface.destroy()
        _ = connection.flush()
    }

    isolated deinit {
        destroy()
    }
}
#endif
