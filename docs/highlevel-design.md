# Abelia
ui framework

## What i care about
- animation in transaction, nested transaction (to overwrite animation), finished callback
- animation on user thread (for anything interactive like gesture)
- efficient backdrop sampling and filter effect
- advanced blend: plus-darker, plus-lighter
- shit ton of AE-like effect, mostly displacement, realtime
- dxgi swapchain for it to be usable on windows
- ui: but we can properly design this later for now just know thats there are some kind of dsl and compose like LayoutNode as a backing widget
    - accessibility (accesskit)
    - ime but not now

## What i dont care about
- for now: drm contents, and anything involving embedding another surface into our scenegraph, texture import is fine


## Packaging
- try to make everything consumable as swiftpm package. Expected user to use `swift-bundler` or else we cant deal with android. App packaging is left to the user (realistically its gonna also be `swift-bundler`).
- Skia Graphite is already prebuilt into an `.artifactbundle`; follow the same prebuilt `.artifactbundle` pattern for other heavy C++/Rust deps (e.g. AccessKit, HarfBuzz if needed) so `swift build` stays fast.
- Android Kotlin glue is handled via `swift-bundler` (building for Android requires the Android toolchain anyway).

## Tooling
- headless test harness: fake clock, synthetic pointer/key events, AccessKit semantics assertions, Skia CPU raster golden snapshots.

## Platforms specifics
target: linux/wayland, android (NOT native activity, use normal activity + some kotlin glue), windows (apple later).
ime support later - **keep protocol hooks up front** (`TextInputSession`, caret/selection rect, surrounding text + preedit/batch edits, physical scan code vs logical key vs committed text, UTF-8/UTF-16 & push/pull friendly).
no reactivity/signal imports in this layer.

1. RunLoop / EventLoop: skip `Foundation.RunLoop`; hide native loops behind a small `EventLoop` / `MainExecutor` abstraction (`epoll`/`ALooper`/`MsgWaitForMultipleObjects`) and bridge Swift `@MainActor` via `libdispatch` `4CF` on all platforms (`ExperimentalCustomExecutors` optional later). see [swiftwasm](https://github.com/swiftwasm/JavaScriptKit/blob/main/Sources/JavaScriptEventLoop/JavaScriptEventLoop%2BExecutorFactory.swift)

2. Windowing and input:
   - i dont even know how to abstract this. should survey `winit`, **GDK4** (`GdkSurface`/`GdkToplevel`/`GdkPopup`), **SDL3** popups.
   - distinguish surface roles instead of flat windows:
     - `Toplevel`
     - `Popup` (for menus/popovers: declarative anchor-rect + flip/slide/resize constraints → Wayland `xdg_popup` + `xdg_positioner`; needs in-surface overlay fallback on Android) LATER.
     - `Subsurface` (embedded planes / video / CSD → Wayland `wl_subsurface`) WONT DO. MAYBE LATER.
   - carry opaque input activation tokens/serials on events from day 1 (needed on Wayland for `xdg_popup.grab`, interactive move/resize, clipboard, DnD).
   - i also want this layer to be public.
   - windows: dxgi swapchain is the minimum, prefer DirectComposition + composition swapchain (flicker-free resize, per-pixel alpha). use DirectManipulation like chromium (PTP gestures only; raw input for mouse/touch).
   - wayland: gnome dont do ssd, negotiate `xdg-decoration-unstable-v1`, expose decoration mode + interactive move/resize/menu hooks, let Abelia render its own single-surface CSD chrome/shadows (`set_window_geometry` inset); pair `wp_fractional_scale_v1` with `wp_viewporter`.
   - android: `SurfaceView` + thin kotlin glue to route events/lifecycle/insets/predictive back; treat swapchain as ephemeral across background/resume.

3. TEXT: 💀💀💀
   - split into 3 seams:
     1. platform font discovery/fallback (`fontconfig`, DirectWrite, `ASystemFontIterator`) → shared `FontFaceRef` across shaping & rasterization
     2. cross-platform shaping & layout (HarfBuzz + BiDi + UAX #14 line break + UAX #29 graphemes + baselines/selection rects; survey Parley)
     3. renderer glyph rasterization/atlas (Skia Graphite covers hinting/COLRv1 initially; grayscale AA + subpixel positioning)
   - keep text *display* separate from rich text *editing*.

4. Environment
   - must have a way to publish and notify change for: dpi, locale, language, color theme, ...
   - split **global** (locale, language, color theme, contrast, reduced motion - XDG Desktop Portal on Wayland) vs **per-surface** (fractional DPI via `wp_fractional_scale_v1`, color space/HDR, safe area & animated IME insets).

5. Frame pacing
   - on-demand rendering + damage tracking driven by platform vsync (`wl_surface.frame`, `AChoreographer`, DComp/DXGI clock).
   - see `subduction` by forest-rs/linebender

## Scenegraph
this is also public. no reactivity/signal imports in this layer (pure imperative + `Commit` deltas + `AnimationSpec`).
- look the most like harmonyos rosen than apple Core Animation or windows.ui.composition (retained modifier handles + animatable property slots, NOT fixed-stage pipeline).
- ~1:1 lightweight `SceneNode` per `LayoutNode` so layout & property animations work cleanly inside transactions (offscreen render targets are allocated lazily only when effects, group opacity, or backdrop need them).
- you basically have scenegraph node with almost no public properties. You modify the property via an **order-sensitive** "chain of modifier" (define where children sit in the chain).
- **no modifier diffing**: conditional modifiers mount/unmount at anchor slots (same as `Show` nodes); value updates mutate retained modifier handles in-place.

- forward + reverse bounds propagation through the modifier chain & Effect DAG: `visualBounds` (expanded by effects, clamped by `clip`) and `inputBounds`/ROI (for culling, dirty rects, and refraction/displacement margins — never pad pure blur).

- advanced blend & backdrop effects backed by Skia Graphite (`surfaceStack` + `makeImageSnapshot` + per-node `SkImageFilters::Image` leaf filter, native dst-read fast paths); explicit backdrop root via `Blend(.srcOver)` + optional shared capture-once `BackdropGroup`.
- will have shit ton of shader effect thats kinda like `LayerVisual.Effect` or `CALayer.filters` - modeled as a **standalone Effect DAG** lowering to `SkImageFilter` + `SkRuntimeEffect` (SkSL) (premultiplied linear/HDR space; keep stateless Effect DAG separate from stateful/temporal effects like ping-pong `SkSurface` fluid, `drawAtlas`/`SkMesh` particles, motion blur).
- must have transaction (immutable `Sendable` `Commit`, separate render thread or not).
  - synchronized resize protocol with platform (`ack_configure` / `surfaceRedrawNeeded`) if/when off-thread (one-way barrier, never block back on UI thread).
  - **ghost / linger state** in transactions for unmounting nodes & modifiers with exit animations (render-only, non-interactive).
  - Layout animations in Transactions.
  - `AnimationSpec` handle collision (new animation come in when old one is not finished): spring may merge/preserve velocity, others may do additive blending or spline curve continuity.
- renderer: **Skia Graphite** (keep Skia types out of public Scenegraph API).
  - GPU via Graphite (Vulkan / Dawn-D3D12 / Metal); Skia CPU raster for fallback & headless golden tests.
  - custom shaders via `SkRuntimeEffect` (SkSL) + `SkImageFilter` DAG (use Graphite precompilation for custom shaders).

### Effect list
- blur
- displacement
    - sin-y: https://www.youtube.com/watch?v=gtYydJJtQdg 2.07
    - parabola warp?? https://www.youtube.com/watch?v=n_ecGC1my4I
- refraction
- motion blur
- half tone
    - shit ton of variration
    - layer/screen coordinate texture
- pixelize
- color effect
- noise
- grain
    - monte carlo?
- 80?
- chromatic abbreviation
- endfield-like contour line
    - more like terrain generation problem
    - that figma fluid shader
- https://youtu.be/MgbsMSnMCOg&t=126
    - broken glass with displacement + blur + chromatic abbreviation
    - blur → threshold → fill for path reveal from inside out
    - particle: mostly small, cpu-heavy more than fill-rate heavy

# UNDERCONSTRUCTION - NOT YET FINAL

## Widget tree
currently not necessarily public (though exposing a low-level public API may be needed for custom layouts, gestures, semantics, and future DSLs).
- retained `LayoutNode` with ordered `ModifierNode` chain attached to it (no modifier diffing — `Show`-style anchor mounting).
- `.background { }` / `.overlay { }` use SwiftUI subtree semantics (full interactive child subtree sized to primary content, transparent hit-test passthrough) — modeled as a tiny 2-slot structural `LayoutNode`, not a draw-only `ModifierNode`.
- tree-wide interaction mechanics live here: model-space hit-testing on main (inverse transforms), event handling (pointer vs keyboard/focus — survey Compose 3-pass pointer input), IME rect reporting, and AccessKit semantics with merging (bridged to `AccessibilityNodeProvider` on Android).
- layout: single-pass constraints (+ intrinsics/baselines) + early support for lazy/subcomposed layout.

## Behavior / Foundation (between Widget tree and DSL)
- headless stateful controllers & physics live here, NOT baked into DSL 1 or styled components: `ScrollController`, `TextEditingController`, `MenuController` / `PopupController`, `SelectionController`, `DragDropSession`, `AnimationController`.
- keeps interaction logic reusable across multiple DSLs and cleanly separated from visual styling.

## DSL 1
- signal engine is **already done in another repo** and fast.
- LOOK like swiftui: use `@resultBuilder`, may use signal + `@autoclosure` for prop (api should always be reactive; drop closure if 0 signals tracked), avoid SwiftUI-style giant nested generic diffing.
- `OwnerScope` lifecycle: created by control-flow nodes (`Root`/`Show`/`Switch`/`ForEach`/lazy items), decoupled from signal internals via generic disposal tokens (`Task` cancel, `onCleanup`, post-commit `onMount`); dispose branch scope before detaching nodes; prefer Node modifiers (`.onMount`/`.onCleanup`/`.task`) over global free functions.
- still open: fine-grained mount-once signals vs coarse-grained scoped rebuild, and how `if`/`switch` inside `@resultBuilder` stays reactive (`Show`/`Switch`/`ForEach` vs Swift Macro rewrite vs scoped rebuild).
- need survey: flutter stateless/stateful separation, ElementaryUI dsl, solidjs (preferred), floem.
- `.background` / `.overlay` give you a subtree (SwiftUI semantics).
- render effect api IS NOT in dsl modifier style (standalone `EffectGraph` DAG attached to a node).
- with mount-once components, Compose-style `rememberScrollableState` boilerplate isn't needed — Foundation controllers created in setup persist for the component's scope.

```swift
// @Component
func Counter() -> Node {
    @Signal
    var count = 0

    // we gonna have too many free function + ambient state
    // emit into parent scope, nearest `if`/`for` node or any control flow node
    onMount { ... }

    return Column {
        // autoclosure
        Text("Count = \(count)")
        Button("+") { // no explicit capture
            count += 1
        }
    }
}
```

```swift
class Counter: Component {
    var count = 0
    var body: some Widget {
        Column {
            Text("Count = \(count)")
            Button("+") { [weak self] in // bruh
                count += 1
            }
        }
    }
}
```



### DSL 2
flutter stateless/stateful seperation but more swift-y

```swift
struct Counter: StatefulWidget {
    // associated type
    struct State {
        var count = 0
        mutating func increment() { count += 1 }
    }

    // resultBuilder
    func build(context: Context, state: Handle<State>) -> some Widget {
        Column {
            Text("Count = \(state.value.count)")
            Button("+") {
                state.value.increment()
            }
        }
    }
}
```


or make everything implcitly stateful 

```swift
@View // elementary ui use this macro to do everything swiftui does view reflection
struct Counter {
    // pain to deal with prop + state injection tho
    @State
    var count = 0
    
    var body: some Widget {
        Column {
            Text("Count = \(count)")
            Button("+") {
                count += 1
            }
        }
    }
}
```
