# Platform Layer Design Notes (Implications from Scenegraph)

*Under construction.* This file records only the constraints and contracts that follow directly from [scenegraph.md](scenegraph.md). See [platform-presentation.md](platform-presentation.md) for the per-platform resize and presentation mechanics.

---

## Implications from `AbeliaScene`

- **Public & standalone module (`AbeliaPlatform`):** Zero Skia, zero Scenegraph, and zero Signal dependencies. Exposes native surface handles, frame pacing, and `ResizeSync` directly so both `AbeliaScene` and raw GPU apps can build on it.
- **Callback-driven `EventLoop` & wakeup bridge:**
  - Must provide a thread-safe `EventLoopWakeup` (`Sendable`) so `Compositor` can wake the UI thread when `CompletionToken`s finish (triggering `scene.drainCompletions()`).
  - Inversion-of-control (callback-driven) loop so Win32/macOS modal resize loops can continue pumping timers, UI animations, and resizes without freezing.
  - Avoid locking the core loop API to `@MainActor` where not required by the OS.
- **1 `Scene` per surface role (`Toplevel` / `Popup`):**
  - Each OS surface backs one `Scene`, with independent vsync, resize sync, damage, and per-surface `Environment` (fractional scale, color space/HDR, safe area/IME insets).
  - Global `Environment` (locale, theme, contrast, `reducedMotion`) is published separately (with `reducedMotion` informing UI animation behavior).
- **Resize synchronization & Layer-1 coalescing:**
  - Surfaces deliver resize/configure updates as a move-only (`~Copyable`, `Sendable`) **`ResizeSync`** carrying authoritative `(logicalSize, physicalSize, scale)` plus `beforePresent()` / `afterPresent()` / `merged(with:)` hooks.
  - Platform dispatch must coalesce multiple configure events within a single read/dispatch batch and pace delivery to vsync when a frame is already in flight (firing immediately only when idle or on initial map).
- **On-demand frame pacing & off-thread Wayland safety:**
  - VSync callbacks (`wl_surface.frame`, `AChoreographer`, DComp/DXGI) must be on-demand (zero wakeups when `SceneRenderer` is idle and no commit is pending).
  - On Wayland with a render thread, `wl_surface.frame` should run on a render-thread `wl_event_queue` (`wl_proxy_create_wrapper`) so 120Hz render-thread animations do not wake the UI thread, and surface destruction must synchronize against concurrent `beforePresent()` calls.
  - Closing popups/windows with exit animations requires deferring OS surface unmap/destroy until the target's `hasActiveAnimations` drains to `false`.
- **Ephemeral native surfaces (Android):**
  - Native surface loss/recreation (background/resume) must be decoupled from `Scene` lifetime via surface detach/reattach hooks so `Scene` and the live render tree survive.
- **Direct UI-thread input:**
  - Because hit-testing and interactive gestures run strictly on the UI thread, input events (carrying opaque activation serials for Wayland `xdg_popup.grab`, interactive move/resize, clipboard, DnD) route directly to the UI layer with zero `Compositor` round-trips.
