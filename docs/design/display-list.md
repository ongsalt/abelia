# DisplayList & 2D Canvas API Design

This document captures the settled design of `DisplayList`, `DrawContext`, `Path`, and `GlyphRun` inside `AbeliaScene`, complementing [scenegraph.md](scenegraph.md) and informed by [display-list-survey.md](../surveys/display-list-survey.md).

---

## 1. Layer Contract & Boundary with `SceneNode`

- **Tier-1 context-free immutable values:** `DisplayList`, `Path`, and `GlyphRun` are immutable `Sendable` values constructed with plain Swift `init` (no `Compositor` / GPU context required, zero leaked Skia or Signal types, zero `@MainActor`, Swift 6 typed throws `throws(E)`). They work identically across Skia Graphite GPU, Skia CPU raster (headless golden tests), and op-level unit tests.
- **Role split with `SceneNode`:**
  - **`DisplayList` owns:** Multi-primitive static or UI-recorded 2D vector art, charts, icons, pre-shaped glyph runs, nested `DisplayList`s, and high-count geometry escape hatches (`drawAtlas`, `drawVertices`).
  - **Explicitly excluded from `DisplayList`:**
    - **No `Backdrop`:** Backdrop sampling interacts with `SceneRenderer`'s `surfaceStack`, `BackdropGroup`, and damage-rect expansion — it stays exclusively a `SceneNode` emitter.
    - **No animatable property slots:** `DisplayList` is immutable static content. Anything animated on the render thread (`Offset`, `Scale`, `Rotate`, `Opacity`, `Fill`, `Stroke`, `BoxShadow`, `Effect`) lives in `SceneNode`'s modifier chain.
- **No `SkPaint` monolith — no `blendMode` on `Brush`:**
  - `Brush` strictly describes *source pixels* (solid color, gradients, `Image`, `ExternalTexture`, future vector pattern `DisplayList` / custom shaders).
  - `blendMode` lives on individual draw calls (`fill`, `stroke`, `drawGlyphs`, `drawAtlas`, `drawVertices`, `withLayer`) and on `SceneNode` modifiers (`Fill`, `Stroke`, `Blend`) — never on `Brush`.

---

## 2. Recording Model & Bounds Semantics

- **Unbounded recording by default:** `DisplayList { ctx in ... }` does **not** require a canvas size or cull rect. Every draw op's bounds (transformed by active CTM, expanded for strokes, clamped by clips) accumulate automatically into exact **`inkBounds: Rect`**.
- **Optional logical frame (`logicalBounds` / viewBox):**
  - Needed only when the intended coordinate frame differs from tight `inkBounds` (for example, a `24×24` icon with optical padding around a smaller glyph, or whitespace-padded vector assets).
  - `DisplayList(bounds: Rect? = nil, _ record: ...)` (with `DisplayList(size: Size, ...)` shorthand) stores an optional logical frame that defaults to `inkBounds` when omitted.
  - On `SceneNode`, the `DisplayList` emitter fits `logicalBounds` (or an explicit call-site `sourceRect` override) into `node.size` via `ContentFit` / gravity, while culling, dirty-rect damage, and `SceneNode.visualBounds` always use `inkBounds` transformed by the fit matrix so overflowing strokes are never wrongly clipped.

---

## 3. Internal IR & Skia Graphite Lowering

### Flat Owned Op Buffer + Static Metadata (Flutter Pattern)
- Internally, `DisplayList` stores commands in a compact, immutable flat buffer (`[DrawOp]` + contiguous side buffers for points, glyphs, and floats — zero per-op heap tree nodes, matching Abelia's `[SceneOp]` log and Flutter's `DisplayList`).
- Static analysis metadata is computed in **`O(1)` during recording**:
  - `inkBounds: Rect` — tight bounding box of all recorded ink.
  - `opCount: Int` — total recorded drawing operations.
  - `readsDestination: Bool` — `true` if any op uses a non-`.srcOver` `BlendMode` or custom `Blender`. Lets `SceneRenderer` prove when an enclosing `Blend(.srcOver)` isolation wrapper can be safely elided.
  - `canApplyGroupOpacity: Bool` — `true` when ops are single-leaf or mutually disjoint, letting a parent `Opacity` modifier modulate alpha inline without an isolated compositing group (`saveLayer`).

### Dual-Tier Replay & Lazy `SkPicture` + `SkRTree` Cache
- **Small display lists (`opCount <= 64`):** Replay directly from the flat buffer into `SkCanvas` with zero extra allocation (icons, badges, text runs).
- **Large display lists (`opCount > 64`):** Lazily materialize and cache an `SkPicture` recorded with `SkRTreeFactory` on first render (or whenever an `SkPicture` is required for shader/filter lowering below) so viewport and dirty-rect culling skip off-screen ops in `O(log N)`.

### Cross-Pipeline Sampling & Composability
Unlike Direct2D's single runtime-flag-checked `ID2D1Image` umbrella (which blurs readable sources with mutable `SetTarget` render targets), Abelia keeps `Image` (raster pixels/textures), `DisplayList` (immutable vector/glyph commands), and `EffectGraph` (lazy filter DAG) as distinct immutable types while preserving resolution-independent composition over Skia Graphite:

| Composition | Skia Graphite Lowering | Notes |
|---|---|---|
| `DisplayList` drawn in `SceneNode` / `drawDisplayList` | Direct flat-op replay (or cached `SkPicture` + `SkRTree`) | Crisp vectors at target CTM/scale; zero intermediate texture |
| `DisplayList` as repeating vector pattern `Brush` *(future)* | `SkPicture::makeShader(tmx, tmy, filterMode, &lm, &tileRect)` | Graphite (`SkPictureShader`) rasterizes `tileRect` at active `local2Dev` scale; works for `Fill`, `Stroke`, and `Mask(Brush)` |
| `DisplayList` as leaf input to `EffectGraph` *(future)* | `SkImageFilters::Picture(pic, targetRect)` | Lazily rasterizes only the reverse-mapped ROI at active CTM into a pooled scratch target |
| `Image` in `Brush` vs. data maps in `EffectGraph` | `SkImage::makeShader(...)` vs. `SkImage::makeRawShader(...)` | `makeRawShader` skips color-space conversion & premul for displacement/normal/LUT maps |
| Sampling an `EffectGraph` output | Inside DAG: `SkImageFilters::RuntimeShader(...)`; tiled `Brush`: bake via pooled scratch `SkSurface` → `makeImageSnapshot()` | Skia `SkShader` → `SkImageFilter` is direct (`SkImageFilters::Shader`), but `SkImageFilter` has no `makeShader()` |

---

## 4. `DrawContext` Operations & Lexical Scoping

`DrawContext` is **`~Copyable`** and passed **`inout`** to non-escaping closures — making it statically impossible to escape the recorder or unbalance transform/clip/mask/layer stacks across early `return` or typed `throws(E)`.

### Stateless Draw Operations
All draw calls reuse `AbeliaScene`'s existing `Shape`, `Brush`, `Stroke`, `BlendMode` (or custom `Blender`), and `MaskMode` types — zero modal paint state and zero `Paint` allocations:

| Operation | Parameters | Lowering / Notes |
|---|---|---|
| **`fill`** | `Shape` / `Rect` / `RoundedRect` / `Circle` / `Path`, `with: Brush`, `fillRule: FillRule = .nonZero`, `blendMode: BlendMode = .srcOver` | Fast primitive overloads avoid `Path` allocation for simple shapes; images draw via `Brush.image(...)` *(optional `drawImage` convenience sugar deferred)* |
| **`stroke`** | `Shape` / `Path` (plus `strokeLine(from:to:)`), `with: Brush`, `style: Stroke`, `blendMode: BlendMode = .srcOver` | Shares `Stroke` schema with `SceneNode`'s `Stroke` emitter |
| **`drawGlyphs`** | `GlyphRun`, `with: Brush`, `blendMode: BlendMode = .srcOver` | Lowers to `SkCanvas::drawTextBlob` |
| **`drawDisplayList`** | `DisplayList`, `at: Vec2 = .zero` | `O(1)` immutable nested reference (no matrix-rewriting flatten); propagates `readsDestination` and `inkBounds` |
| **`drawAtlas`** | `Image`, `sprites: [AtlasSprite]`, `sampling`, `blendMode` | Lowers to `SkCanvas::drawAtlas` for high-count sprites/particles |
| **`drawVertices`** | `VertexMesh`, `with: Brush`, `blendMode` | Lowers to `SkCanvas::drawVertices` for custom indexed triangle meshes |

### Lexically Scoped State & Isolation (No Manual `save`/`restore`)

| Scope | Parameters | Lowering / Notes |
|---|---|---|
| **`withTransform`** | `Transform2D` | `save` → `concat` → body → `restore` |
| **`withClip`** | `Shape`, `op: ClipOp = .intersect`, `antiAlias: Bool = true` | `save` → `clipRect`/`clipRRect`/`clipPath` → body → `restore` (non-isolating) |
| **`withMask`** | `Brush`, `mode: MaskMode = .alpha` | Mirrors `SceneNode`'s non-subtree `Mask`: `.alpha`/`.invertedAlpha` → `SkCanvas::clipShader` (zero `saveLayer`); `.luminance`/`.invertedLuminance` → isolated `dstIn`/`dstOut` + `SkLumaColorFilter` |
| **`withLayer`** | `bounds: Rect? = nil`, `opacity: Float = 1.0`, `blendMode: BlendMode = .srcOver`, `effect: EffectGraph? = nil` | Isolated compositing group (`saveLayer` with auto-computed child bounds when `bounds == nil`). Calling `withLayer { ... }` with defaults is explicit isolation (matching `SceneNode`'s `Blend(.srcOver)`). |

---

## 5. `Path`, `PathBuilder`, & `GlyphRun`

- **Immutable `Path` via `~Copyable` `PathBuilder`:**
  - `Path` is a Tier-1 immutable `Sendable` value constructed via `Path { p in ... }` (`move`, `line`, `quad`, `cubic`, `conic`, `close`, `addRect`, `addRoundedRect`, `addCircle`, `addPath`).
  - Lowers lazily to an immutable `SkPath` built via `SkPathBuilder` (cached by immutable `Path` identity on the render side).
  - Arc-length, point/tangent sampling, and path-trim extraction live on a separate **`PathMeasure`** type (matching Skia `SkPathMeasure` and GTK4 `GskPathMeasure`).
- **Pre-shaped `GlyphRun` text seam:**
  - Aligned with [highlevel-design.md](../highlevel-design.md) (3-seam text architecture), `AbeliaScene` never imports HarfBuzz, BiDi, or line-breaking.
  - The upper Text layout layer shapes strings into immutable `Sendable` `GlyphRun` values (`FontFaceRef`, `fontSize`, variation axes / synthetic oblique flags, contiguous `[(glyphID: UInt16, position: Vec2)]`, optional shaper ink bounds) which `drawGlyphs` lowers directly to `SkTextBlob`.

---

## 6. Public API Reference Sketch

```swift
public struct Path: Sendable {
    public var bounds: Rect { ... }
    public init<E: Error>(_ build: (inout PathBuilder) throws(E) -> Void) throws(E)
}

public struct PathBuilder: ~Copyable {
    public mutating func move(to point: Vec2)
    public mutating func line(to point: Vec2)
    public mutating func quad(to end: Vec2, control: Vec2)
    public mutating func cubic(to end: Vec2, control1: Vec2, control2: Vec2)
    public mutating func conic(to end: Vec2, control: Vec2, weight: Float)
    public mutating func close()

    public mutating func addRect(_ rect: Rect)
    public mutating func addRoundedRect(_ rrect: RoundedRect)
    public mutating func addCircle(center: Vec2, radius: Float)
    public mutating func addPath(_ path: Path, transform: Transform2D = .identity)
}

public struct PositionedGlyph: Sendable {
    public var id: UInt16
    public var position: Vec2
}

public struct GlyphRun: Sendable {
    public var font: FontFaceRef
    public var fontSize: Float
    public var glyphs: [PositionedGlyph]
    public var bounds: Rect?
}

public struct DisplayList: Sendable {
    /// Tight bounding box of all recorded ink (auto-computed; used for culling & damage).
    public var inkBounds: Rect { ... }
    /// Optional logical frame / viewBox used by `ContentFit` (defaults to `inkBounds`).
    public var logicalBounds: Rect { ... }

    public var opCount: Int { ... }
    public var isEmpty: Bool { ... }
    public var readsDestination: Bool { ... }
    public var canApplyGroupOpacity: Bool { ... }

    /// Unbounded recording by default; pass `bounds` only when optical viewBox != `inkBounds`.
    public init<E: Error>(
        bounds: Rect? = nil,
        _ record: (inout DrawContext) throws(E) -> Void
    ) throws(E)

    public init<E: Error>(
        size: Size,
        _ record: (inout DrawContext) throws(E) -> Void
    ) throws(E)
}

public struct DrawContext: ~Copyable {
    // Stateless primitives (reuses Shape, Brush, Stroke, BlendMode, MaskMode)
    public mutating func fill(
        _ shape: Shape,
        with brush: Brush,
        fillRule: FillRule = .nonZero,
        blendMode: BlendMode = .srcOver
    )
    public mutating func fill(_ rect: Rect, with brush: Brush, blendMode: BlendMode = .srcOver)
    public mutating func fill(_ rrect: RoundedRect, with brush: Brush, blendMode: BlendMode = .srcOver)
    public mutating func fill(
        _ path: Path,
        with brush: Brush,
        fillRule: FillRule = .nonZero,
        blendMode: BlendMode = .srcOver
    )

    public mutating func stroke(
        _ shape: Shape,
        with brush: Brush,
        style: Stroke,
        blendMode: BlendMode = .srcOver
    )
    public mutating func stroke(
        _ path: Path,
        with brush: Brush,
        style: Stroke,
        blendMode: BlendMode = .srcOver
    )
    public mutating func strokeLine(
        from start: Vec2,
        to end: Vec2,
        with brush: Brush,
        style: Stroke,
        blendMode: BlendMode = .srcOver
    )

    public mutating func drawGlyphs(
        _ run: GlyphRun,
        with brush: Brush,
        blendMode: BlendMode = .srcOver
    )
    public mutating func drawDisplayList(_ list: DisplayList, at origin: Vec2 = .zero)

    public mutating func drawAtlas(
        _ atlas: Image,
        sprites: [AtlasSprite],
        sampling: ImageSampling = .linear,
        blendMode: BlendMode = .srcOver
    )
    public mutating func drawVertices(
        _ vertices: VertexMesh,
        with brush: Brush,
        blendMode: BlendMode = .srcOver
    )

    // Lexically scoped transforms, clips, masks, and isolated layers
    public mutating func withTransform<E: Error>(
        _ transform: Transform2D,
        _ body: (inout DrawContext) throws(E) -> Void
    ) throws(E)

    public mutating func withClip<E: Error>(
        _ shape: Shape,
        op: ClipOp = .intersect,
        antiAlias: Bool = true,
        _ body: (inout DrawContext) throws(E) -> Void
    ) throws(E)

    public mutating func withMask<E: Error>(
        _ brush: Brush,
        mode: MaskMode = .alpha,
        _ body: (inout DrawContext) throws(E) -> Void
    ) throws(E)

    public mutating func withLayer<E: Error>(
        bounds: Rect? = nil,
        opacity: Float = 1.0,
        blendMode: BlendMode = .srcOver,
        effect: EffectGraph? = nil,
        _ body: (inout DrawContext) throws(E) -> Void
    ) throws(E)
}
```

---

## 7. Explicitly Deferred

- Final `Brush` and `Stroke` value schemas (including `Brush.displayList` pattern tiling options, `Brush.image` UV crop / 9-slice, and optional `drawImage` sugar) — tracked jointly with [scenegraph.md](scenegraph.md).
- `PathMeasure` API surface (arc-length, tangent, trim extraction) and path boolean operations.
- `GlyphRun` variable-font axis and color-font (`COLRv1`) palette overrides (depends on the Text module).
- Exact `AtlasSprite` (`RSXform` / tint) and `VertexMesh` attribute layouts.
