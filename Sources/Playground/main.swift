import Abelia
import Glibc
import Skia

@MainActor
func runPlayground() throws {
    let args = CommandLine.arguments
    let maxFrames: Int? = args.firstIndex(of: "--frames").flatMap { idx in
        idx + 1 < args.count ? Int(args[idx + 1]) : nil
    }

    let titleFont = SKFont(SKTypeface.default(.bold), 36)
    let subtitleFont = SKFont(SKTypeface.default(.normal), 16)
    let paint = SKPaint()
    paint.isAntiAlias = true

    try runSkiaWindow(
        title: "Abelia · Skia Graphite · Wayland",
        size: SurfaceSize(width: 800, height: 500),
        maxFrames: maxFrames
    ) { canvas, frame in
        let width = Float(frame.logicalSize.width)
        let height = Float(frame.logicalSize.height)
        let t = frame.elapsedSeconds

        // Background gradient
        paint.color = 0xFF00_0000
        let bgColors: [SKColor] = [0xFF0F_172A, 0xFF1E_1B4B]
        paint.shader = SKShader.linearGradient(
            [SKPoint(x: 0, y: 0), SKPoint(x: width, y: height)],
            bgColors.span,
            nil,
            .clamp,
            nil
        )
        canvas.drawPaint(paint)
        paint.shader = nil

        // Orbiting circles
        let cx = width * 0.5
        let cy = height * 0.52
        let orbit = min(width, height) * 0.28
        let palette: [SKColor] = [0xE6F4_3F5E, 0xE6F5_9E0B, 0xE610_B981, 0xE638_BDF8]
        for i in 0..<8 {
            let angle = t * 1.2 + Float(i) * (.pi / 4)
            let radius = 22 + 7 * sin(t * 3 + Float(i))
            paint.color = palette[i % palette.count]
            canvas.drawCircle(
                cx + orbit * cos(angle),
                cy + orbit * sin(angle),
                radius,
                paint
            )
        }

        // HUD text
        paint.color = 0xFFFF_FFFF
        canvas.drawString("Abelia · Skia Graphite · Wayland", 28, 56, titleFont, paint)

        paint.color = 0xB3FF_FFFF
        let scaleStr = String(Int((frame.scale * 100).rounded()))
        let hud = "\(Int(frame.fps)) fps  \(frame.logicalSize.width)×\(frame.logicalSize.height) @ \(scaleStr)%"
        canvas.drawString(hud, 28, height - 24, subtitleFont, paint)
    }
}

do {
    try runPlayground()
} catch {
    print("Playground failed: \(error)")
    exit(1)
}
