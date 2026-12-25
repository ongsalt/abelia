# Scenegraph Architecture (Settled Core)

This document captures the **settled** high-level architecture of `AbeliaScene` (the public Scenegraph module). See [display-list.md](display-list.md) for the settled `DisplayList` / `DrawContext` 2D vector and glyph-run API. Deliberately unfinished areas (`EffectGraph`, subtree masking/instancing, `Color` spaces) are listed under [Explicitly Deferred](#explicitly-deferred) rather than prematurely specified.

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
### Fixed Properties on `SceneNode` (The Only Fixed Slots)

Unlike Rosen's fixed-slot modifier table, `SceneNode` keeps almost everything in the order-sensitive modifier chain. Only three intrinsic node-level slots live directly on `SceneNode`:

| Property | Type / API | Semantics |
|---|---|---|
| **`position`** | `Vec2` (animatable; `frame: Rect` shorthand with `size`) | Translates **before** modifier index 0 so transform pivots stay in the node's local frame, layout reflow does not collide with user transform animations, and newly mounted nodes obey first-write snap. |
| **`size`** | `Size` (animatable; `frame: Rect` shorthand with `position`) | Shared local base box `Rect(0, 0, size)` read by `Fill`, `Stroke`, `BoxShadow`, `Clip`, `DisplayList` (`ContentFit`), and normalized transform pivots (`origin`) so resizing animates one slot in lockstep. |
| **`children`** | `append` / `insert(_:before:)` / `removeFromParent()` *(+ internal `disappearingChildren` exit ghosts)* | Single structural boundary dividing the modifier chain into `append(...)` (before children) and `appendOverlay(...)` (after children). |

- **First-write initialization:** The first `position` / `size` write on a freshly created `SceneNode` initializes `current = target = value` without animating (so newly mounted nodes inside `animate` do not fly in from `(0, 0)` / `0×0`). Every subsequent write respects the active `AnimationSpec`.
- *(Note: `zIndex` and `isHidden` are intentionally omitted from the settled core; if added later, they would also be node-level slots since they govern parent child order or pre-modifier subtree skipping rather than canvas chain order.)*

---

## 4. Order-Sensitive Modifier Chain

- **Right-nested chain around the `children` boundary:**
  - Split cleanly into two attachment points — **before children** (`node.append(...)`, wrappers + background/content emitters) and **after children** (`node.appendOverlay(...)`, foreground/overlay emitters still inside outer wrappers). No `ModifierPlacement` enum and no `Anchor` type.
  - Execution order is strictly right-nested under the active `SkCanvas` CTM: emitters draw local `Rect(0, 0, node.size)` in the current transform space and invoke the tail; wrappers open a scope (`save` / isolated compositing group / `clip` / transform), invoke the tail (including `children` and overlays), then restore. For example, `Rotate -> BoxShadow` rotates the shadow while `BoxShadow -> Rotate` keeps the shadow unrotated. This makes forward (`visualBounds`) and reverse (`inputBounds`/ROI) bounds propagation exact.
- **`Modifier<M>` handle:**
  - Copyable 16-byte struct holding strong `let scene: Scene` + generational `ModifierID`.
  - `@discardableResult` on `append(...)` — does **not** auto-detach in `deinit` (so static modifiers like `Clip` don't require callers to hoard handles). Freed automatically when the owning `SceneNode` dies, or explicitly via `detach()`.
- **Chain mutability & `OptionalModifier<M>`:**
  - Supports **both** `OptionalModifier<M>` (a nullable slot directly in the chain skipped in O(1) when `nil`, avoiding structural splices for common conditional toggles) **and** dynamic `insert(..., before:)` / `detach()` on the node's small flat modifier array.
  - Across `nil <-> value` inside `animate(...)`: modifiers with a natural identity animate to/from identity and auto-elide when settled; discrete modifiers snap.
- **Isolated compositing groups (not hardcoded "offscreen textures"):** Wrappers like `Opacity` and `Blend` define an **isolated compositing group** (composite wrapped tail against transparent, then composite the group onto the backdrop). How that group lowers is a backend detail (Skia Graphite may allocate a pooled scratch render target, fold adjacent `Opacity`+`Blend`, or elide single-leaf groups; tile-stack backends like Vello keep them inline without offscreen allocations).
- **No modifier exit ghosts:** Modifiers animate back to identity and `SceneRenderer` dynamically elides compositing groups/passes whenever live presentation values are identity (`opacity == 1`, `blur == 0`, etc.). Only **nodes** use exit ghosts (`disappearingChildren`).

### Modifier Listing

There is no structural distinction between "parametric" and "content" emitters — every modifier is either a **Wrapper** or an **Emitter**.

#### Wrappers *(open scope → invoke tail + `children` + overlays → restore)*

| Modifier | Parameters / Role | `OptionalModifier` `nil` behavior | Notes |
|---|---|---|---|
| **`Offset`** | `Vec2` translation | Animates ↔ `.zero` | 8-byte fast path; preserves axis-aligned bounds (ideal for scroll/slides) |
| **`Scale`** | `Vec2` + normalized `origin` | Animates ↔ `(1, 1)` | Preserves axis-aligned bounds; cleanly supports negative flips |
| **`ScaleAndOffset`** | Combined axis-aligned scale + translation | Animates ↔ `.identity` | Preserves axis-aligned bounds (zoomable canvases, hero transitions) |
| **`Rotate`** | `Angle` + normalized `origin` | Animates ↔ `0` | Interpolates exact angles including multi-turn spins (`0° → 720°`) |
| **`Transform2D`** | General 2D affine (`SkMatrix` / TRS + skew) | Animates ↔ `.identity` | Specialized 2D transforms above avoid matrix-decomposition ambiguity and let concurrent animations (`Offset` + `Scale` + `Rotate`) run without colliding |
| **`Transform3D`** *(deferred details)* | 3D rotation + perspective (`SkM44`) + `origin` + `cullBackface: Bool` | Animates ↔ `.identity` | Paid only by nodes using 3D perspective/flips; `cullBackface` hides the subtree when facing away (e.g. 2-sided card flips) |
| **`Opacity`** | `alpha: Float` (`0...1`) | Animates ↔ `1.0` (auto-elides) | Isolated compositing group (or single-leaf alpha modulation) |
| **`Clip`** | `Shape` fitted to `node.size` | Snaps (shape params like corner radii animate while mounted) | Rect, RRect/squircle, circle, path |
| **`Mask`** | `Brush` + `MaskMode` (`.alpha`, `.invertedAlpha`, `.luminance`, `.invertedLuminance`) | Snaps | Non-subtree mask (gradients, `Image`, future shaders). `.alpha` / `.invertedAlpha` lower to `SkCanvas::clipShader` (zero `saveLayer`, transparent to `Backdrop`); luminance modes lower to isolated `dstIn`/`dstOut` + `SkLumaColorFilter`. *(Subtree masking deferred.)* |
| **`Blend`** | `BlendMode` (incl. `plusDarker` / `plusLighter`) or custom SkSL `Blender` (`SkBlender`) | Snaps (`nil` = non-isolated) | Isolated compositing group wrapping its entire tail (`emitters` + `children` + overlays); custom blend shaders live here as a normal modifier. **`Blend(.srcOver)`** (alias `Blend.isolate`) is the explicit isolation & Backdrop Root boundary — only elided transparently when nothing in its subtree reads the destination (no non-`.srcOver` `Blend` and no `Backdrop`). |
| **`DropShadow`** *(special-case `Effect`)* | Subtree-alpha shadow (color, offset, blur) | Animates ↔ `0` (auto-elides) | Casts shadow from the rendered alpha silhouette of `self + children` (text, icons, irregular cutouts); shorthand for a special-case `Effect` (`SkImageFilters::DropShadow`) |
| **`Effect`** *(deferred)* | Standalone `EffectGraph` DAG | Dynamic params animate; topology snaps | Wraps `self + children`; lowers to `SkImageFilter` / `SkRuntimeEffect` |

#### Emitters *(draw inline in active CTM against `node.size` → invoke tail; valid in `append` or `appendOverlay`)*

| Modifier | Parameters / Role | `OptionalModifier` `nil` behavior | Notes |
|---|---|---|---|
| **`Backdrop`** | Filter/blur over pixels behind node + optional `BackdropGroup` | Animates ↔ `blur(0)` (auto-elides) | Captures `surfaceStack.top()` once (per node or per `BackdropGroup`), filters **per node** with exact unpadded bounds, and draws directly inside the active clip; `Fill(tint)` and `children` paint on top. |
| **`BoxShadow`** | `Shape` + color, offset, blur, spread | Animates ↔ `0` (auto-elides) | Fast geometric RRect/shape shadow drawn inline — **never** a subtree-alpha compositing group |
| **`Fill`** | `Shape` + `Brush` + optional `blendMode` | Animates ↔ transparent for color brushes; snaps otherwise | `Brush` *(type not yet final — strictly source paint, never `blendMode`: solid color, gradients, **`Image`** with `ContentFit`/sampling/UV crop/9-slice, **`ExternalTexture`**, and future `DisplayList` patterns / shaders)*. Handles rounded-corner images in one draw (no `Clip` needed) and single-draw blends (e.g. `Backdrop -> Fill(tint, blendMode: .plusLighter) -> children`) without affecting `children`. |
| **`Stroke`** | `Shape` + `Brush` + stroke style + optional `blendMode` | Animates ↔ `width: 0` | `Stroke` *(type not yet final — should cover `width`, `alignment`, cap/join, path trim `trimStart`/`trimEnd`, and dash pattern/phase)*. Reshapes crisply during render-thread `node.size` animations without stretching border widths. |
| **`DisplayList`** | Immutable recorded 2D vector/glyph-run commands + optional `sourceRect` + `ContentFit` / gravity | Snaps | Multi-primitive vector/text content; `ContentFit` maps `logicalBounds` (or `sourceRect`) into `node.size` while culling/damage uses auto-computed `inkBounds` (see [display-list.md](display-list.md)). |

### Backdrop & Isolation Semantics

- **One unified lowering path (no `SaveLayerRec.fBackdrop`, no `MakeWithFilter` non-budgeted copy):**
  - `SceneRenderer` maintains a `surfaceStack` starting at `[rootSurface]`. Both standalone `Backdrop` (N = 1) and shared `BackdropGroup` (N >= 2) run the exact same pipeline (identically on Skia Graphite GPU and Skia CPU raster):
    1. **Capture once:** `snap = surfaceStack.top()->makeImageSnapshot(exactBounds)` — closes the current `DrawPass` once and records a GPU-only copy of `exactBounds` (zero CPU readback, no early submit).
    2. **Filter per node (never blur once across a group union):** Each card takes a zero-copy sub-rect `SkImageFilters::Image(snap, sub, dst)` and runs its **own** blur/effect (`SkImageFilters::Blur(..., kMirror, src, cropRect: dst)` or custom `EffectGraph`) via `drawPaint` inside its active clip. Because `src` is a leaf image, Skia skips allocating a `newDevice` and keeps all intermediates in Graphite's scratch pool. All group members draw in **one** resumed `DrawPass`, each keeping its own effect and exact edge clamping, and later members never blur earlier members of the same group.
- **Never pad pure blur:** Blur captures strictly `exactBounds` and clamps/mirrors at each node's exact edges (`cropRect = dst`) so surrounding UI chrome never bleeds into the glass. Extra capture margin is requested **only** for refraction/displacement effects.
- **Backdrop Root rules:**
  - **Explicit Backdrop Root:** `Blend(.srcOver)` (`Blend.isolate`).
  - **Implicit Backdrop Root:** Any enclosing isolated group (`Opacity`, `Blend`, `DropShadow`, `Effect`) with content drawn before a descendant `Backdrop` pushes a scratch `SkSurfaces::RenderTarget` onto `surfaceStack` instead of calling `canvas->saveLayer`. *(Isolated groups with no descendant `Backdrop` still use normal `canvas->saveLayer`.)*
  - **Card-level `Opacity` fades (zero pop):** When `Opacity(α)` directly wraps a node's own `Backdrop` (nothing drawn in between), it uses a normal `canvas->saveLayer(alpha)` without replacing `surfaceStack.top()`. `Backdrop` still snapshots `surfaceStack.top()`, draws filtered backdrop + tint + children into the `alpha` layer, and cross-fades cleanly `0 → 1` (including inside a `BackdropGroup`).
  - **Transparent to `Backdrop`:** All transform wrappers, `Clip`, `Mask(Brush, .alpha/.invertedAlpha)` (`clipShader`), and all emitters.
- **Dirty rects & sparse groups:**
  - Disjoint damage skips `Backdrop` / `BackdropGroup` completely (zero pass break, zero copy).
  - Damage intersecting a `Backdrop` expands `damageRect` to that node's full capture rect so preserved swapchain backbuffers never feed last frame's baked glass back into the blur kernel; because blur is unpadded, expansion terminates immediately at the card's edge (only refraction expands by its sample margin).
  - Sparse `BackdropGroup`s auto-cluster spatially distant members so distant pills don't copy a full-screen union rect or trigger full-screen damage.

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
  - `Image` (encoded PNG/JPEG/WebP or RGBA pixels), `DisplayList`, `Path`, `GlyphRun` (see [display-list.md](display-list.md)), `AnimationSpec`, `Shape`, `Brush`, *(future `EffectGraph`)*. Usable across windows and on CPU raster tests.
  - **Implicit GPU residency via Graphite `ImageProvider`:** Skia Graphite does **not** automatically upload or cache CPU `SkImage`s (`include/gpu/graphite/ImageProvider.h`). `Compositor` attaches its own budgeted LRU `ImageProvider` to its Graphite `Recorder` (uploading lazily via `TextureFromImage` on first draw — including images inside `DisplayList`s — and evicting LRU textures under VRAM budget).
- **Tier 2 — Explicitly GPU-device-bound operations on `Compositor`:**
  - `preupload(_ image: Image, mipmaps: Bool)` for optional eager upload / GPU-only residency (avoiding scroll-in hitches on large images).
  - `importTexture(...)` (`SkImages::WrapTexture`) for caller-owned external Vulkan / D3D textures.

---

## 7. Explicitly Deferred

- `EffectGraph` standalone DAG API (static vs. animated params, `SkImageFilter`/`SkRuntimeEffect` lowering, precompilation) and separate stateful/temporal emitters (ping-pong fluid, `Atlas`/`Mesh` particles, motion blur).
- **Subtree masking** (using an arbitrary `SceneNode` subtree as an alpha/luminance mask — non-subtree `Mask(Brush, mode:)` is settled above) and **subtree instancing** (`CAReplicatorLayer`-style repeated draws) — both need dedicated design.
- Final `Brush` and `Stroke` value schemas (image UV crop / 9-slice cap-insets, `DisplayList` vector patterns, gradient stops, stroke trim/dash/cap/join) and `BackdropGroup` public handle ergonomics.
- `Transform3D` representation (`SkM44` perspective / 3D rotation decomposition) and normalized pivot `origin` details against live `node.size`.
- `Color` color-space modeling (runtime tag vs. typed spaces like Linebender `color`).
- `AnimationSpec` extras (`delay`, `repeat`, `keyframes`).
- `swift-skia` hook exposing `sk_graphite_image_provider_new` on `SKGraphiteContext.makeRecorder`.
