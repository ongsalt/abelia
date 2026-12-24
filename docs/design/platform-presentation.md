# Platform & Presentation Architecture (Settled Seam)

This document captures the **settled** boundary between `AbeliaPlatform` and `AbeliaScene`, the cross-platform window resize + commit synchronization protocol, and the graphics presentation strategy per platform.

---

## 1. Module Layering

Both `AbeliaPlatform` and `AbeliaScene` are public modules:

```text
AbeliaPlatform  (public — zero Skia, zero Scenegraph, zero Signal imports)
  ├─ EventLoop       (callback-driven native loop: epoll / ALooper / Win32 + libdispatch 4CF bridge)
  ├─ Surface roles   (Toplevel, Popup — modeled after GDK4 GdkToplevel / GdkPopup)
  ├─ Input & Env     (input events w/ opaque activation serials, global vs per-surface Environment)
  └─ ResizeSync      (move-only one-shot synchronization token for atomic resize + present)
         │
         ▼
AbeliaScene  (public — Compositor, Scene, SceneNode, Modifier, Image, DisplayList)
  ├─ Compositor.makeScene(for: surface, wakeUI: ...) throws(CompositorError) -> Scene
  └─ scene.commit(sync: consuming ResizeSync? = nil)
         │
         ▼
AbeliaUI / Widget Host  (wires onResize, flush-on-entry/exit withAnimation, and commit)
```

Because `AbeliaPlatform` exposes `ResizeSync` and raw surface handles directly, it works cleanly both standalone (raw Vulkan / Skia apps) and underneath `AbeliaScene`. *(If `AbeliaScene` later wants zero compile-time dependency on `AbeliaPlatform` for third-party embedders like SDL3/`winit`, this boundary reduces to a minimal `PresentSurface` + `FrameSync` protocol seam.)*

---

## 2. `ResizeSync`: Cross-Platform Resize Synchronization Token

`ResizeSync` is a **move-only (`~Copyable`), `Sendable`** one-shot token produced by a platform surface on resize/configure:

- **Public geometry fields:** `logicalSize`, `physicalSize` (authoritative backbuffer pixels to avoid fractional-DPI rounding drift, matching SDL3's split), and `scale`.
- **Two opaque presentation hooks:**
  - `mutating func beforePresent()` — called on the render thread right **before** presenting (`vkQueuePresentKHR` / `Present`).
  - `consuming func afterPresent()` — called on the render thread right **after** presenting.
- **Coalescing:** `consuming func merged(with newer: consuming ResizeSync) -> ResizeSync` keeps `newer`'s dimensions and `beforePresent` (newer configure serials supersede older ones) while **chaining** both `afterPresent` callbacks so no OS completion barrier is ever dropped.
- **Deadlock safety:** `deinit` fires any unconsumed `afterPresent` hook automatically — dropping a `ResizeSync` without committing can never hang an OS resize barrier (Android `drawingFinished` or Windows `WM_SIZE`).

---

## 3. Two-Layer Coalescing (Surviving Resize Storms)

To collapse hundreds of OS resize events in a single frame into **1 layout + 1 swapchain resize + 1 GPU frame**, coalescing happens at two layers:

1. **Layer 1 — `AbeliaPlatform` (prevents redundant UI layouts):**
   - Never fire `onResize` mid-dispatch. Drain the entire event batch first, overwriting `pendingConfigure` with the latest state.
   - Pace delivery to platform vsync when a frame is already in flight (fire immediately when idle or on initial window map; otherwise deliver one `onResize(latestSync)` on the next frame tick).
2. **Layer 2 — `Compositor` render-thread mailbox (prevents redundant swapchain recreates / GPU draws):**
   - On each render wake, drain **all** queued `(SceneCommit, ResizeSync?)` packets in order.
   - Apply every `SceneCommit` to `SceneRenderer` sequentially (CPU-only, no draw).
   - Merge all `ResizeSync`s in the batch via `merged(with:)`.
   - Recreate swapchain (if physical size changed), draw, and present **once**.

---

## 4. Per-Platform Presentation & Resize Mechanics

### Linux / Wayland (Vulkan WSI + Skia Graphite)
- **Non-blocking atomic resize:**
  - Do **not** call `xdg_surface.ack_configure(serial)` eagerly on the UI thread during `xdg_surface.configure`.
  - UI lays out at `sync.logicalSize` and calls `scene.commit(sync: sync)`; UI thread returns immediately.
  - Render thread recreates `VkSwapchainKHR` at `sync.physicalSize`, draws with Skia Graphite, and invokes `sync.beforePresent()` right before `vkQueuePresentKHR`:
    1. `xdg_surface.ack_configure(serial)`
    2. `wp_viewport.set_destination(logicalWidth, logicalHeight)` *(must land on the same commit as the new physical buffer for fractional scale)*
    3. `xdg_surface.set_window_geometry(...)` *(when CSD shadow insets change)*
    4. `wl_display_flush(display)`
  - `vkQueuePresentKHR` attaches the new `wl_buffer` and calls `wl_surface.commit`, latching all state in **one atomic Wayland transaction**. `afterPresent` is a no-op.
- **Explicit GPU sync (`wp_linux_drm_syncobj_v1`):**
  - Handled automatically by Mesa (24.1+) and NVIDIA Vulkan WSI from our `renderFinished` `VkSemaphore` passed to `vkQueuePresentKHR`. Do **not** bind `wp_linux_drm_syncobj_surface_v1` manually on a Vulkan WSI `wl_surface` (one object per surface; doing so conflicts with the driver).
- **Separate render-thread safety (`libwayland-client`):**
  - Wrap `wl_surface` via `wl_proxy_create_wrapper` onto a dedicated render-thread `wl_event_queue` for `wl_surface.frame` callbacks (avoids the `wl_surface_frame` / `wl_callback_add_listener` race against the UI thread's default queue, and lets 120Hz render-thread animations tick with **zero UI-thread wakeups**).
  - Guard `beforePresent()` with a per-window mutex checking `!destroyed` so UI-thread `WaylandWindow.destroy()` cannot free proxies while the render thread marshals outgoing requests.

### Windows (Skia Graphite on Vulkan + D3D/DirectComposition Interop, No Dawn)
Skia Graphite has no native D3D12 backend (only Vulkan, Metal, Dawn) and Dawn will not be bundled. Therefore **Skia Graphite renders on Vulkan** while a thin companion D3D device (matched to the Vulkan physical device by **adapter `LUID`**) presents to DirectComposition:

- **Primary path (Windows 11 Build 22000+): Composition Swapchain (`presentation.h`):**
  - `CreatePresentationFactory` (`dcomp.dll`, verified via `IsPresentationSupported()`) -> `IPresentationManager` + `IPresentationSurface`.
  - **Zero-copy Vulkan -> DWM:** App allocates its own shared D3D textures (`D3D12_HEAP_FLAG_SHARED` / `D3D11_RESOURCE_MISC_SHARED_NTHANDLE`), registers them directly via `IPresentationManager::AddBufferFromResource`, and imports their NT handles into Vulkan via `VK_KHR_external_memory_win32` (closing NT handles after import). No intermediate `CopyResource` blit.
  - **Clean live resize:** `IPresentationSurface::SetSourceRect`, `SetTransform`, `SetAlphaMode(.premultiplied)`, and `SetColorSpace` eliminate `DXGI_SCALING_STRETCH` distortion and allow bucketed/over-allocated textures during border drags without reallocating on every pixel.
  - Buffer reuse & retiring via `IPresentationBuffer::IsAvailable` / `GetAvailableEvent` and `IPresentationManager::GetPresentRetiringFence`.
- **Fallback path (Windows 10 if needed):**
  - `CreateSwapChainForComposition` cannot export swapchain backbuffers directly (`CreateSharedHandle` returns `E_INVALIDARG`), so Vulkan renders to an intermediate shared D3D12 texture followed by an on-GPU `CopyResource` / `CopyTextureRegion` into the DXGI backbuffer.
- **Vulkan <-> D3D semaphore & layout bridge:**
  - Skia Graphite's `BackendSemaphores::MakeVulkan(VkSemaphore)` only accepts **binary** `VkSemaphore`s (`VulkanGraphiteTypes.h`), whereas `ID3D12Fence` / `ID3D11Fence` is a 64-bit timeline (`VK_KHR_external_semaphore_win32` + `VK_SEMAPHORE_TYPE_TIMELINE`).
  - Bridge with two zero-command `vkQueueSubmit`s on the Vulkan queue (timeline wait -> binary signal before Graphite; binary wait -> timeline signal after Graphite). Set Graphite `targetTextureState` to `VK_IMAGE_LAYOUT_GENERAL` (matching `D3D12_RESOURCE_STATE_COMMON`).
- **Live resize & modal loop:**
  - Window created with `WS_EX_NOREDIRECTIONBITMAP` and `WM_ERASEBKGND` returning `1`.
  - `afterPresent()` calls `Present` + `IDCompositionDevice::Commit()` and signals a one-shot resize barrier waited on by `WM_SIZE` **only during live resize** (normal frames stay fully async).
  - Because `EventLoop` is callback-driven (like SDL3 `SDL_MAIN_USE_CALLBACKS`), the Win32 loop hooks the modal move/size loop so timers and animations keep ticking during border drag.
- **No-Vulkan fallback:** Skia CPU raster uploading into the DirectComposition surface when a Windows machine/VM/ARM64 driver lacks a Vulkan ICD.

### Android (`SurfaceView` + Vulkan WSI)
- Use `SurfaceHolder.Callback2.surfaceRedrawNeededAsync(holder, drawingFinished)` (API 26+; legacy `surfaceRedrawNeeded` fallback only if needed).
- Non-blocking: UI lays out and commits carrying `drawingFinished` inside `ResizeSync.afterPresent()`; render thread recreates swapchain, draws, calls `vkQueuePresentKHR`, then runs `drawingFinished.run()` (chained when multiple resizes coalesce).
- Treat swapchain/native surface as ephemeral across background/resume: `detachSurface()` / `attachSurface()` swaps the backing surface while `Scene` and the live `RenderNode` tree stay intact.

### macOS (Later)
- `NSView` + `CAMetalLayer` configured with `contentsGravity = .topLeft` and `contentsScale = backingScaleFactor` (async presentation avoiding `presentsWithTransaction` live-resize stalls unless strict lockstep is required).

---

## 5. Explicitly Deferred

- `AbeliaPlatform` surface API details: `Toplevel` (`ToplevelLayout`, CSD + GNOME `set_window_geometry`), `Popup` (`PopupLayout`: anchor rect + flip/slide/resize + autohide, Android in-surface fallback).
- Input model & opaque activation serials (Wayland `xdg_popup.grab`, interactive move/resize, clipboard/DnD, Windows DirectManipulation for PTP gestures).
- `Environment` publication (global: locale/theme/contrast/reduced motion via XDG Desktop Portal vs. per-surface: fractional DPI, color space/HDR, safe area, animated IME insets).
- `subduction`-style frame pacing (`wp_presentation_time`, `AChoreographer`, DComp/DXGI frame clock) and damage ring-buffer / `VK_KHR_incremental_present`.
- Minor `EventLoop` cleanups on the existing Linux prototype (`attachMainDispatchQueue: Bool` instead of `SYS_gettid`, `signalfd` for `SIGINT`/`SIGTERM`, stripping unnecessary `@MainActor` annotations).
