#if os(Linux)
import Glibc
import Skia

public struct FrameInfo: Sendable {
    public let logicalSize: SurfaceSize
    public let physicalSize: SurfaceSize
    public let scale: Double
    public let elapsedSeconds: Float
    public let fps: Float
}

@MainActor
private final class WaylandSkiaSession {
    let loop: EpollEventLoop
    let window: WaylandWindow
    var vulkan: VulkanContext
    var swapchain: VulkanSwapchain?

    private let continuous: Bool
    private let maxFrames: Int?
    private let draw: @MainActor (borrowing SKCanvas, FrameInfo) -> Void
    private let clock = ContinuousClock()
    private let startTime: ContinuousClock.Instant
    private var lastFrameTime: ContinuousClock.Instant
    private var fps: Float = 0
    private var renderedFrames: Int = 0
    private var needsRedraw = true
    private var closed = false

    init(
        title: String,
        size: SurfaceSize,
        continuous: Bool,
        maxFrames: Int?,
        draw: @escaping @MainActor (borrowing SKCanvas, FrameInfo) -> Void
    ) throws {
        self.loop = try EpollEventLoop()
        self.window = try WaylandWindow(loop: loop, title: title, size: size)
        let enableValidation = getenv("ABELIA_VK_VALIDATION") != nil
        self.vulkan = try VulkanContext(
            waylandDisplay: window.rawDisplay,
            enableValidation: enableValidation
        )
        self.swapchain = try VulkanSwapchain(
            context: vulkan,
            waylandDisplay: window.rawDisplay,
            waylandSurface: window.rawSurface
        )
        self.continuous = continuous
        self.maxFrames = maxFrames
        self.draw = draw
        let now = clock.now
        self.startTime = now
        self.lastFrameTime = now

        print("Abelia: Skia Graphite on \(vulkan.deviceName)")
        wireCallbacks()
    }

    private func wireCallbacks() {
        window.onCloseRequested = { [weak self] in
            guard let self else { return }
            self.closed = true
            self.loop.stop()
        }

        window.onConfigured = { [weak self] _, _ in
            guard let self, !self.closed else { return }
            self.needsRedraw = true
            // Always present on configure so resize acks aren't stalled.
            self.renderFrame(ignoreFrameCallback: true)
        }

        window.onFrameReady = { [weak self] in
            guard let self, !self.closed else { return }
            if self.continuous || self.needsRedraw {
                self.renderFrame(ignoreFrameCallback: false)
            }
        }
    }

    private func renderFrame(ignoreFrameCallback: Bool) {
        guard !closed, window.isConfigured else { return }
        guard ignoreFrameCallback || !window.frameCallbackPending else { return }
        guard swapchain != nil else { return }

        needsRedraw = false

        let now = clock.now
        let dt = Self.seconds(lastFrameTime.duration(to: now))
        if dt > 1e-6 {
            fps = fps == 0 ? (1.0 / dt) : (0.9 * fps + 0.1 / dt)
        }
        lastFrameTime = now

        let info = FrameInfo(
            logicalSize: window.logicalSize,
            physicalSize: window.physicalSize,
            scale: window.scaleFactor,
            elapsedSeconds: Self.seconds(startTime.duration(to: now)),
            fps: fps
        )

        do {
            let presented = try swapchain!.renderFrame(
                context: &vulkan,
                desiredExtent: info.physicalSize,
                beforePresent: { [window] in
                    window.ackPendingConfigure()
                    window.requestFrameCallback()
                },
                draw: { [draw] canvas in
                    _ = canvas.save()
                    if info.scale != 1.0 {
                        let s = Float(info.scale)
                        canvas.scale(s, s)
                    }
                    draw(canvas, info)
                    canvas.restore()
                }
            )
            window.flush()
            if !presented {
                // Swapchain was out-of-date; retry on next loop turn.
                needsRedraw = true
                loop.post { [weak self] in
                    self?.renderFrame(ignoreFrameCallback: true)
                }
            } else {
                renderedFrames += 1
                if let maxFrames, renderedFrames >= maxFrames {
                    closed = true
                    loop.stop()
                }
            }
        } catch {
            print("Abelia render error: \(error)")
            closed = true
            loop.stop()
        }
    }

    func run() throws {
        defer { shutdown() }
        try loop.run()
    }

    func shutdown() {
        closed = true
        if let sc = swapchain.take() {
            sc.destroy(in: &vulkan)
        }
        window.destroy()
    }

    private static func seconds(_ duration: Duration) -> Float {
        Float(duration.components.seconds) + Float(duration.components.attoseconds) / 1e18
    }
}

/// Opens a Wayland toplevel window and presents Skia Graphite frames until closed.
@MainActor
public func runSkiaWindow(
    title: String = "Abelia",
    size: SurfaceSize = SurfaceSize(width: 800, height: 500),
    continuous: Bool = true,
    maxFrames: Int? = nil,
    draw: @escaping @MainActor (borrowing SKCanvas, FrameInfo) -> Void
) throws {
    let session = try WaylandSkiaSession(
        title: title,
        size: size,
        continuous: continuous,
        maxFrames: maxFrames,
        draw: draw
    )
    try session.run()
}
#endif
