# Scenegraph Architecture (Settled Core)

This document captures the **settled** high-level architecture of `AbeliaScene` (the public Scenegraph module). Deliberately unfinished areas (`EffectGraph`, `BackdropGroup`, `Color` spaces, `DisplayList` 2D primitives) are listed under [Explicitly Deferred](#explicitly-deferred) rather than prematurely specified.

---

## 1. Design Principles & Layer Contract

- **Public, zero-SPI boundary with the Widget tree:** `AbeliaScene` is a public SwiftPM module with zero Signal/reactivity imports and zero leaked Skia types. The upper Widget tree (`LayoutNode`) drives `AbeliaScene` exclusively through its public API.
- **Swift API conventions:**
  - Follow the [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/): normal `init(...)` for context-free values/descriptors; `make...` only for parent/context-allocated objects; clear call-site labels; no `XXXID` suffixes in public API.
  - **Always use typed throws** (`throws(CompositorError)`, `throws(ImageError)`, etc.).
  - **Almost never `@MainActor`:** rely on Swift 6 non-`Sendable` region-based isolation so Scenes are not locked to the main actor.
- **Ergonomic public API, Rust-style internals:** Public handles optimize for clean usage (`final class SceneNode` instead of forcing `.clone()` everywhere), while internals (`SceneRenderer`, `[SceneOp]`, `AnimValue`, pools) use flat contiguous storage, `~Copyable` ownership, and zero-alloc hot paths.

---

## 2. Top-Level Object Model

```text
  UI thread (per window / popup)                 Render side (inline OR 1 shared render thread)
 ┌──────────────────────────────┐               ┌──────────────────────────────────────────────┐
 │ Scene  (non-Sendable)        │  SceneCommit  │ Compositor  (1 per app)                      │
 │ - Generational ID pools      │ ────────────> │ - Shared GPU context (Vulkan/SKGraphite)     │
 │ - Append-only [SceneOp] log  │ (+ optional   │   OR Skia CPU raster backend                 │
 │ - animationStack             │  ResizeSync)  │ - Shared ImageProvider GPU LRU cache         │
 │ - Per-Scene completion table │               │ - Shared shader/pipeline cache               │
 │                              │ <──────────── │ - Optional single render thread              │
 └──────────────────────────────┘  completed    │ - Internal per-surface RenderTarget +        │
                                   tokens       │   SceneRenderer (sole RenderNode tree)       │
                                                └──────────────────────────────────────────────┘
```

- **`Compositor` (1 per app):** Owns the shared backend (Skia Graphite GPU or Skia CPU raster), optional single render thread, shader/pipeline cache, and GPU `ImageProvider` cache. Creates bound `Scene`s for platform/offscreen surfaces and exposes Tier-2 GPU-bound resource operations (`preupload`, `importTexture`).
- **`Scene` (1 per window/UI tree, non-`Sendable`):** Lightweight imperative op-recorder — **no duplicate staging property tree** and **no lossy mid-frame op coalescing**. Holds only generational ID pools, the current uncommitted frame's flat append-only `[SceneOp]` log, `animationStack: [AnimationSpec?]`, and per-`Scene` completion closures.
  - **Primary bound path:** Created against a surface/offscreen target via `Compositor`; `scene.commit(sync:)` builds an immutable `Sendable` `SceneCommit` and pushes it directly to the target, and completed tokens route back to `scene.drainCompletions()`.
  - **Unbound escape hatch:** `Scene()` + `takeCommit() -> SceneCommit` + `drainCompletions(_:)` uses the exact same internals for custom engine render loops, op-level unit tests, and record/replay debugging.
- **`SceneRenderer` (internal to target):** Owns the **only** `RenderNode` tree, live `AnimValue`s, `disappearingChildren` node exit ghosts, `CompletionToken` refcounts, forward/reverse bounds, and damage rect calculation. Works identically on Skia Graphite (GPU) and Skia CPU raster (headless golden tests & fallback).
- **No public `CompositionTarget`:** Target/swapchain lifecycle (`attachSurface`, `detachSurface`, `hasActiveAnimations`, buffer-age damage) lives at the internal Platform <-> Compositor integration seam, not in the public Scenegraph UI API.

---

## 3. Nodes, Handles, & Lifetime

- **`SceneNode` (`final class`):**
  - Holds strong `let scene: Scene` + 8-byte generational `NodeID` — **no `unowned Scene`** and **no UI-side `children` array** (the Widget tree and `SceneRenderer` already own child lists; `Scene` holds no references back to `SceneNode`, so strong `let scene: Scene` forms no retain cycle, just like Metal's `MTLTexture -> MTLDevice` or WUC's `Visual -> Compositor`).
  - Tree operations: `parent.append(child)`, `parent.insert(child, before: sibling)`, and `child.removeFromParent()` (detaches without destroying, so nodes are reparentable).
  - Destruction: `deinit { scene.releaseNode(id) }` emits `SceneOp.destroyNode(id)` and bumps the slot's generation. If `id` is currently lingering as an exit ghost in `disappearingChildren`, `SceneRenderer` marks it orphaned and auto-frees it once its exit animations settle; bumped generations prevent ID aliasing with newly allocated nodes in the same frame.
- **Intrinsic animatable layout geometry:**
  - Two independent slots: `position: Vec2` and `size: Size` (with `frame: Rect` shorthand).
  - `position` translates **before** modifier index 0 (so `Transform` pivots around the node's own local frame, not the parent's origin).
  - **First-write initialization:** The first `position` / `size` write on a freshly created `SceneNode` initializes `current = target = value` without animating (so newly mounted nodes inside `animate` do not fly in from `(0, 0)` / `0×0`). Every subsequent write respects the active `AnimationSpec`.

---

## 4. Order-Sensitive Modifier Chain & Parametric Box Chrome

- **Right-nested chain around a single `children` boundary:**
  - Split cleanly into two attachment points — **before children** (wrappers + background emitters, e.g. `node.append(...)`) and **after children** (foreground/overlay emitters still inside outer wrappers, e.g. `node.appendOverlay(...)`). No `ModifierPlacement` enum and no `Anchor` type.
  - Execution order is strictly right-nested: emitters draw and invoke the tail; wrappers open scope (`save`/`saveLayer`/`clip`/`concat`), invoke the tail (including `children` and overlays), then restore. This makes forward (`visualBounds`) and reverse (`inputBounds`/ROI) bounds propagation exact.
- **`Modifier<M>` handle:**
  - Copyable 16-byte struct holding strong `let scene: Scene` + generational `ModifierID`.
  - `@discardableResult` on `append(...)` — does **not** auto-detach in `deinit` (so static modifiers like `Clip` don't require callers to hoard handles). Freed automatically when the owning `SceneNode` dies, or explicitly via `detach()`.
- **Chain mutability & `OptionalModifier<M>`:**
  - Supports **both** `OptionalModifier<M>` (a nullable slot directly in the chain skipped in O(1) when `nil`, avoiding structural splices for common conditional toggles) **and** dynamic `insert(..., before:)` / `detach()` on the node's small flat modifier array.
  - Across `nil <-> value` inside `animate(...)`: types with a natural identity (`Opacity` = `1`, `Transform` = `.identity`, `Backdrop` = `blur(0)`, `BoxShadow` = `0`) animate to/from identity and auto-elide when settled; types without one (`Clip`, `Blend`, `DisplayList`) snap.
- **Parametric inline emitters (bound to live animated `node.size`):**
  - `BoxShadow` (fast RRect/geometric shadow drawn inline, **never** a subtree-alpha offscreen wrapper), `Fill` (solid/gradient/image `Brush` + shape), `Stroke` (brush + width + alignment).
  - Animating `node.size` on the render thread reshapes fills, borders, shadows, and clips crisply at 120Hz without re-recording vector draw lists or stretching border widths.
- **Wrappers & content emitters:**
  - Wrappers: `Transform`, `Opacity`, `Clip`, `Blend` (including `plusDarker`/`plusLighter`), `Backdrop`, *(future `EffectGraph`)*.
  - Content emitters: `DisplayList` (with `ContentFit`/gravity when `node.size` differs from recorded bounds), `Image` (also usable as a `Fill` brush), `ExternalTexture`.
- **No modifier exit ghosts:** Modifiers animate back to identity and `SceneRenderer` dynamically elides offscreen layers whenever live presentation values are identity (`opacity == 1`, `blur == 0`, etc.). Only **nodes** use exit ghosts (`disappearingChildren`).

---

## 5. Animations, Flush-on-Entry/Exit, & `CompletionToken`

- **Interactive vs. render-thread invariant:**
  - **Anything interactive MUST run on the UI thread** (gestures, scroll, drag, clickable moving controls, model-space hit-testing on main — writing snapped values to `Scene` each frame).
  - Render-thread animations are strictly non-interactive visual interpolation and exit ghosts. **No presentation readback** (`layer.presentation()` / `GetShowingProperties()`).
- **Explicit commit vs. lexical animation scope:**
  - `scene.commit(...)` is the sole atomic frame boundary.
  - `scene.animate(_ spec: AnimationSpec, onComplete: ((Bool) -> Void)? = nil, _ body: () -> Void)` and `scene.withoutAnimation(_ body: () -> Void)` push/pop `AnimationSpec?` on `Scene`'s stack and **never commit** (intentionally not named `Transaction`).
- **Ordered `[SceneOp]` replay (no mid-frame coalescing in `Scene`):**
  - Preserves same-frame enter animations (`attach(0)` -> `set(1, anim)`) and reset-then-animate patterns (`withoutAnimation { x = 0 }` -> `animate { x = 100 }`) without losing initial values.
- **Widget-layer layout animations — flush-on-entry/exit:**
  - `withAnimation(spec) { ... }` in the Widget layer flushes pending dirty signals/layout **on entry** under the enclosing spec (O(1) no-op when clean), pushes `spec`, runs the closure, flushes dirty signals/layout **on exit** under `spec`, then pops `spec`.
  - Prevents pre-existing dirty state from leaking into an animation and prevents nested `withAnimation` blocks from stealing outer layout shifts.
- **Collision / retargeting policy:**
  - **Springs:** velocity-preserving retargeting (redirect from live `(value, velocity)` to new target).
  - **All other curves:** additive blending (with clamping on bounded quantities like `opacity`, `size`, `cornerRadii`).
  - **Discrete values:** snap.
  - **Color:** simple direct interpolation for now until color-space modeling is settled.
- **Exit ghosts:**
  - `node.removeFromParent()` inside an active `animate` scope moves the node into `parent.disappearingChildren` if its subtree has active animations (auto-dropping when settled). `removeFromParent()` inside `withoutAnimation` drops immediately.
- **Completion callbacks via `CompletionToken` (`UInt64`):**
  - Token IDs are globally unique (`UInt64`); closure tables live **per-`Scene`** (non-`Sendable` closures, zero `@MainActor` requirement, automatically dropped on `Scene` teardown/window close).
  - `SceneCommit` and `SceneRenderer` hold **zero closures** — `SceneRenderer` only refcounts active `AnimValue`s/ghosts per token and returns `[(token, finished: Bool)]` (zero cost when `onComplete == nil`; zero-animation scopes emit immediately on `apply` so callers never hang; cancelled/snapped animations report `finished: false`).

---

## 6. Resources & Skia Graphite Residency

Clear naming split: **`Image`** (raster pixels / encoded bytes) vs **`DisplayList`** (recorded 2D vector/text commands — avoids `Image`/`Picture` synonym confusion).

- **Tier 1 — Context-free immutable values (plain Swift `init`, no `Compositor` factory):**
  - `Image` (encoded PNG/JPEG/WebP or RGBA pixels), `DisplayList`, `AnimationSpec`, `Shape`, `Brush`, *(future `EffectGraph`)*. Usable across windows and on CPU raster tests.
  - **Implicit GPU residency via Graphite `ImageProvider`:** Skia Graphite does **not** automatically upload or cache CPU `SkImage`s (`include/gpu/graphite/ImageProvider.h`). `Compositor` attaches its own budgeted LRU `ImageProvider` to its Graphite `Recorder` (uploading lazily via `TextureFromImage` on first draw — including images inside `DisplayList`s — and evicting LRU textures under VRAM budget).
- **Tier 2 — Explicitly GPU-device-bound operations on `Compositor`:**
  - `preupload(_ image: Image, mipmaps: Bool)` for optional eager upload / GPU-only residency (avoiding scroll-in hitches on large images).
  - `importTexture(...)` (`SkImages::WrapTexture`) for caller-owned external Vulkan / D3D textures.

---

## 7. Explicitly Deferred

- `EffectGraph` standalone DAG API (static vs. animated params, `SkImageFilter`/`SkRuntimeEffect` lowering, precompilation) and separate stateful/temporal effects (ping-pong fluid, particles, motion blur).
- `Backdrop` isolation boundaries & `BackdropGroup` semantics (accounting for blur-once vs. per-rect edge clamping differences).
- `Transform` decomposition (3D `SkM44` perspective vs. 2D) and normalized pivot `origin` against live `node.size`.
- `Color` color-space modeling (runtime tag vs. typed spaces like Linebender `color`).
- `AnimationSpec` extras (`delay`, `repeat`, `keyframes`).
- `DisplayList` (`DrawContext`) 2D vector & glyph-run drawing surface.
- `swift-skia` hook exposing `sk_graphite_image_provider_new` on `SKGraphiteContext.makeRecorder`.
