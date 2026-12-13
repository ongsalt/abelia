import Abelia
import Raylib
import Foundation

SetConfigFlags(FLAG_WINDOW_RESIZABLE.rawValue)
InitWindow(1280, 720, "raylib window")

while !WindowShouldClose() {
    RunLoop.main.run(until: .now)
    BeginDrawing()
    ClearBackground(.white)

    DrawText("fps=\(GetFPS())", 190, 280, 20, .black)

    DrawRectangle(0, 0, 100, 100, .red)
    BeginBlendMode(Int32(BLEND_ADDITIVE.rawValue))
    DrawRectangle(25, 25, 100, 100, .blue)
    EndBlendMode()

    EndDrawing()
}

CloseWindow()
