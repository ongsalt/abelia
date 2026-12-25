# DisplayList & 2D Canvas API Survey

Survey of production 2D drawing / canvas APIs and recorded display-list IRs (Skia, Flutter, Apple `CGContext` vs. SwiftUI `GraphicsContext`, Jetpack Compose `DrawScope`, Linebender Vello, Direct2D, GTK4 `GtkSnapshot` → `GskRenderNode`, HTML5 Canvas 2D) to inform Abelia's `DisplayList` and `DrawContext` public API in `AbeliaScene` (backed by **Skia Graphite** + Skia CPU raster fallback).

---

## 1. Comparison Matrix

| System | State Model (Matrix / Clip / Paint) | Recorded IR & Backend Coupling | Bounds & Spatial Index (BBH) | Path & Geometry Model | Text / Glyphs Seam | Layer / Isolation Semantics |
|---|---|---|---|---|---|---|
| **Skia (`SkCanvas` / `SkPictureRecorder`)** | Mutable matrix/clip stack (`save`/`restore`) + mutable `SkPaint` bag passed per draw | `SkPicture` (flat `SkRecord` command buffer); Skia-coupled | Manual `cullRect` **or** auto-computed via `SkBBHFactory` (`SkRTreeFactory`) | `SkPathBuilder` → immutable `SkPath` (m143+); fast primitives (`SkRect`, `SkRRect`) | Shaped `SkTextBlob` / `SkGlyphID` arrays (no layout in `SkCanvas`) | Manual `saveLayer(SaveLayerRec)` / `restore` |
| **Flutter (`DisplayListBuilder` → `DisplayList`)** | Mutable matrix/clip stack (`Save`/`Restore`) + mutable `DlPaint` passed per draw | Flat packed byte buffer of POD ops; **backend-agnostic** (`Dispatch(DlOpReceiver&)` → Skia or Impeller) | Tight ink `GetBounds()` + optional `DlRTree` (`rtree()`) + static flags (`can_apply_group_opacity`, `modifies_transparent_black`) | `DlPath` + fast primitives (`DlRect`, `DlRoundRect`) | Pre-shaped `DlText` (`SkTextBlob` / Impeller `TextFrame`) | `SaveLayer` with auto-computed bounds (`SaveLayerOptions::bounds_were_calculated`) |
| **Apple `CGContext` vs. SwiftUI `GraphicsContext`** | `CGContext`: C modal stack (`saveGState`) + global current path. `GraphicsContext`: **copyable value-type** context + explicit `Shading`/`Style` per call | `CGContext`: immediate (PDF/CGLayer separate). `GraphicsContext`: immediate closure inside `Canvas` (no standalone `DisplayList` value) | View/Canvas bounds (no standalone BBH API) | `CGContext`: mutable global path. SwiftUI: immutable `Path` value (`Path { p in ... }`) | `GraphicsContext.resolve(_ text:)` → `ResolvedText` (high-level `Text` view, not raw glyphs) | `CGContext`: `beginTransparencyLayer`. SwiftUI: scoped `drawLayer { (inout GraphicsContext) in ... }` |
| **Jetpack Compose (`DrawScope` over `Canvas`)** | **Stateless per-call args** (`brush`, `style`, `blendMode`) + **scoped closures** (`withTransform`, `clipPath`) | Immediate inside `DrawScope`; recording lives one layer up in `GraphicsLayer` / `RenderNode` | Implicit `size` / `center` from layout node | Mutable `Path` (wrappers over Android/Skia `Path`) + rect/rrect/arc/line helpers | `TextMeasurer` → `TextLayoutResult` → `drawText(...)` | Escape hatch `drawIntoCanvas { it.saveLayer(...) }` (manual `Paint` + `restore`) |
| **Linebender Vello (`Scene` → 2026 `RenderContext`)** | **Stateless per-call** `Affine` + `PaintRef`; 2026 sparse-strips uses `FillDraw` / `StrokeDraw` structs with defaults | Classic `Scene`: `Send + Sync` flat encoding (`append` is `O(N)`). 2026 `vello_cpu`/`vello_gpu`: `Recording` caches flattened strips | No built-in BBH inside `Scene` (delegated to UI tree above) | `kurbo::BezPath` + `Rect` (`DrawShape`) | Shaped glyph runs (`glyph_run` / `draw_glyphs` with `FontData` + `Glyph { id, x, y }`; shaping via `parley`) | Separate non-isolating `push_clip`/`pop_clip` vs. isolating `push_layer`/`pop_layer` (blend, opacity, mask, filter) |
| **Direct2D (`ID2D1DeviceContext` → `ID2D1CommandList`)** | Mutable `SetTransform`, `PushAxisAlignedClip`, `PushLayer`; explicit `ID2D1Brush` per draw | `ID2D1CommandList` (**inherits from `ID2D1Image`**); **device-bound** (`SetTarget` on live `ID2D1DeviceContext`), replay via `DrawImage` or `Stream(ID2D1CommandSink*)` | `GetImageLocalBounds` / `GetImageWorldBounds` (no public BBH) | Immutable `ID2D1PathGeometry` via `ID2D1GeometrySink` + rect/rrect/ellipse | `DrawGlyphRun` (DirectWrite shaped run) + `DrawTextLayout` | `PushLayer` / `PopLayer` with explicit mask, opacity, and bounds |
| **GTK4 (`GtkSnapshot` → `GskRenderNode`)** | Scoped stack recorder (`save`/`restore`, `push_*`/`pop`) | **Immutable, inspectable, serializable render-node tree** (`GskRenderNode`) | Every `GskRenderNode` carries exact `bounds` (tree-level culling, no flat BBH) | `GskPathBuilder` → immutable `GskPath` + separate `GskPathMeasure` | `append_layout(PangoLayout)` / `GskTextNode` (shaped glyph string + `PangoFont`) | `push_opacity`, `push_blend`, `push_isolation`, `push_mask`, `push_fill`/`push_stroke` (generalized child fill!) |
| **HTML5 Canvas 2D (`CanvasRenderingContext2D`)** | Full modal state machine (`fillStyle`, `strokeStyle`, `globalAlpha`, `globalCompositeOperation`, global current path) | Immediate pixel rasterization only (no recorded display list) | None (fixed bitmap backing store) | Global implicit path (`beginPath`) + reusable `Path2D` | High-level `fillText(string, x, y)` (no glyph-run API) | No `saveLayer` in standard 2D API (layers proposal only); `save`/`restore` copies all modal state |

---

## 2. System-by-System Examples & Tradeoffs

### 2.1 Skia (`SkCanvas` / `SkPictureRecorder` / `SkPicture`)
*(Verified against `google/skia` `include/core/SkPictureRecorder.h` and `include/core/SkPathBuilder.h`.)*

```cpp
// Immutable SkPath constructed via SkPathBuilder (modern Skia m143+)
SkPathBuilder pb;
pb.moveTo(4, 12).lineTo(10, 18).lineTo(20, 6);
SkPath check = pb.detach();

// Record into an SkPicture; passing SkRTreeFactory auto-computes cullRect & builds a BBH
SkRTreeFactory rtree;
SkPictureRecorder recorder;
SkCanvas* canvas = recorder.beginRecording(&rtree);

SkPaint bg;
bg.setAntiAlias(true);
bg.setColor4f({0.15f, 0.45f, 1.0f, 1.0f});
canvas->drawRRect(SkRRect::MakeRectXY(SkRect::MakeWH(24, 24), 6, 6), bg);

canvas->saveLayerAlphaf(nullptr, 0.9f);
SkPaint stroke;
stroke.setAntiAlias(true);
stroke.setStyle(SkPaint::kStroke_Style);
stroke.setStrokeWidth(2.5f);
stroke.setStrokeCap(SkPaint::kRound_Cap);
stroke.setColor4f({1, 1, 1, 1});
canvas->drawPath(check, stroke);
canvas->restore();

sk_sp<SkPicture> pic = recorder.finishRecordingAsPicture();
```

- **Good:**
  - **Flat, cache-friendly `SkRecord` storage + built-in `SkRTree` culling:** Replaying a large vector picture clipped to a small dirty rect skips off-screen ops in `O(log N)`.
  - **Zero translation overhead on Skia Graphite / CPU:** `canvas->drawPicture(pic)` feeds straight into Graphite's recorder without re-marshalling ops.
  - **Clean geometry & batching primitives:** Modern `SkPathBuilder` → immutable `SkPath`, shaped `SkTextBlob`, plus `drawAtlas` and `drawVertices` for high-count sprites/meshes.
- **Bad:**
  - **Manual `save`/`restore` and `saveLayer`/`restore` pairs:** Easy to mismatch on early returns or errors; `SkAutoCanvasRestore` only patches C++ lexical scopes.
  - **Monolithic mutable `SkPaint` bag:** Packs fill vs. stroke, color, shader, blender, color filter, image filter, path effect, mask filter, and AA into one mutable struct — callers constantly forget to reset fields or re-allocate `SkPaint`s.
  - **Opaque & backend-coupled:** Exposing `SkPicture` leaks Skia into the public API, prevents unit-test op inspection without rasterizing, and hides static properties needed by a scenegraph (e.g. whether any op reads destination pixels or can elide group opacity).
  - **Manual `cullRect` footgun:** Using `beginRecording(cullRect)` without a BBH silently drops draws outside `cullRect` if the caller underestimates stroke expansion or curve bounds.

---

### 2.2 Flutter (`DisplayListBuilder` → `DisplayList`)
*(Verified against `flutter/flutter` `engine/src/flutter/display_list/display_list.h` and `dl_builder.h` — architectural sibling of Chromium's `cc::PaintOpBuffer`.)*

```cpp
// Backend-agnostic flat packed byte-buffer IR (replaced SkPicture across Flutter)
DisplayListBuilder builder(/*prepare_rtree=*/true);

DlPaint bg(DlColor::kBlue());
bg.setAntiAlias(true);
builder.DrawRoundRect(DlRoundRect::MakeRectXY(DlRect::MakeWH(24, 24), 6, 6), bg);

DlPaint layerPaint;
layerPaint.setOpacity(0.9f);
builder.SaveLayer(/*bounds=*/std::nullopt, &layerPaint);
DlPaint stroke(DlColor::kWhite());
stroke.setDrawStyle(DlDrawStyle::kStroke);
stroke.setStrokeWidth(2.5f);
stroke.setStrokeCap(DlStrokeCap::kRound);
builder.DrawPath(checkPath, stroke);
builder.Restore();

sk_sp<DisplayList> dl = builder.Build();

// Rich static metadata computed in O(1) during recording:
DlRect tightBounds   = dl->GetBounds();
bool   elideLayer    = dl->can_apply_group_opacity();
bool   touchesTransp = dl->modifies_transparent_black();

// Backend-neutral replay (Skia DlSkCanvasDispatcher, Impeller, or test mock):
dl->Dispatch(opReceiver, cullRect);
```

- **Good:**
  - **Gold-standard backend-agnostic flat IR:** Stores POD op records contiguously in a single malloc'd byte buffer (no per-op heap nodes), and replays through `DlOpReceiver` to Skia, Impeller, or unit-test inspectors.
  - **Static analysis for free during recording:** Automatically computes tight ink `GetBounds()`, optional `DlRTree`, `can_apply_group_opacity()` (so a parent opacity layer can skip an offscreen pass when children don't overlap!), `modifies_transparent_black()`, and `SaveLayer` auto-bounds (`bounds_were_calculated`).
  - **Nested display-list reuse without flattening:** `DrawDisplayList(child)` references immutable child `DisplayList`s in `O(1)`.
- **Bad:**
  - **Still inherits Skia's imperative `Save`/`Restore` + mutable `DlPaint` ergonomics:** `DisplayListBuilder` mirrors `SkCanvas` / Dart `ui.Canvas` rather than using scoped closures or separate stateless `fill`/`stroke` calls.
  - **Two-step translation cost on Skia:** Every op dispatches through `DlSkCanvasDispatcher` into `SkCanvas` (tiny for small lists, though complex static drawings benefit from caching or R-tree culling).

---

### 2.3 Apple `CGContext` vs. SwiftUI `GraphicsContext`

```swift
// Legacy CGContext (Core Graphics): modal C state machine + global current path
ctx.saveGState()
ctx.setFillColor(CGColor(red: 0.15, green: 0.45, blue: 1, alpha: 1))
ctx.addPath(roundedRectPath)
ctx.fillPath() // NOTE: implicitly clears ctx's current path!
ctx.beginTransparencyLayer(auxiliaryInfo: nil)
ctx.setAlpha(0.9)
ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
ctx.setLineWidth(2.5)
ctx.setLineCap(.round)
ctx.addPath(checkPath)
ctx.strokePath()
ctx.endTransparencyLayer()
ctx.restoreGState()
```
```swift
// Modern SwiftUI GraphicsContext: value-type copyable context + explicit Shading/Path
Canvas { context, size in
    let bg = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6)
    context.fill(bg, with: .color(.blue))

    // Isolated compositing group via scoped closure; copyable struct avoids save/restore
    context.drawLayer { layer in
        layer.opacity = 0.9
        layer.stroke(
            checkPath,
            with: .color(.white),
            style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
        )
    }

    // Local transform without saveGState/restoreGState: just mutate a value copy
    var rotated = context
    rotated.rotate(by: .degrees(15))
    let label = rotated.resolve(Text("OK"))
    rotated.draw(label, at: CGPoint(x: 12, y: 12))
}
```

- **Good:**
  - **Value-type context (`GraphicsContext`) eliminates mismatched `save`/`restore`:** Copying `var local = context` scopes transforms/clips cleanly, and `drawLayer { layer in ... }` scopes isolated layers with Swift `rethrows` safety.
  - **Clean `fill`/`stroke` split with immutable `Path` + `Shading`:** No mutable `Paint` object and no global implicit current path.
  - **`resolve(_:)` separates lookup/measurement from hot draw loops:** Resolve an image or text once, then stamp it at many positions.
- **Bad:**
  - **No standalone recordable `DisplayList` value:** `GraphicsContext` only exists inside `Canvas`'s immediate render closure — you cannot record once, inspect bounds, store in a cache, or attach to a retained scene node.
  - **Lingering modal context properties:** `context.opacity`, `context.blendMode`, and `context.addFilter(...)` live on `GraphicsContext` rather than on the draw call or `drawLayer` arguments, making it non-obvious whether changing `opacity` modulates individual draws or implies a compositing group.
  - **`CGContext` pitfalls to avoid:** Global current path cleared on `fillPath()`, fragile `saveGState`/`restoreGState` pairs, and `beginTransparencyLayer` unbounded unless `beginTransparencyLayer(in:)` is specified.

---

### 2.4 Jetpack Compose (`DrawScope` over `Canvas`)

```kotlin
// Compose DrawScope: stateless per-call args + scoped transform/clip closures
Canvas(modifier = Modifier.size(24.dp)) {
    drawRoundRect(
        color = Color(0xFF2673FF),
        cornerRadius = CornerRadius(6f, 6f),
    )

    // Scoped transform/clip — impossible to leak matrix/clip on early return or throw
    withTransform({
        translate(left = 2f, top = 2f)
        rotate(degrees = 15f)
    }) {
        drawPath(
            path = checkPath,
            brush = SolidColor(Color.White),
            alpha = 0.9f,
            style = Stroke(width = 2.5f, cap = StrokeCap.Round),
            blendMode = BlendMode.SrcOver,
        )
    }

    // Isolated compositing group drops down to raw Canvas + Paint + manual restore:
    drawIntoCanvas { canvas ->
        canvas.saveLayer(size.toRect(), Paint().apply { alpha = 0.9f })
        // ...
        canvas.restore()
    }
}
```

- **Good:**
  - **Top-tier call-site ergonomics:** Every draw call takes its `brush`/`color`, `style` (`Fill` vs. `Stroke`), `alpha`, and `blendMode` directly with sensible defaults — zero `Paint` object boilerplate and zero leaked paint state across calls.
  - **Lexically scoped `withTransform` / `clipRect` / `clipPath`:** Compiler-enforced stack balance even across `return` or thrown exceptions.
  - **Fast primitive overloads:** `drawRect`, `drawRoundRect`, `drawCircle`, `drawLine`, `drawArc`, `drawPath` avoid forcing every rectangle through a `Path` allocation.
- **Bad:**
  - **Tied to an immediate draw callback (not a standalone immutable IR):** Caching requires wrapping a composable in `graphicsLayer` / `CacheDrawScope`, not constructing a pure value `DisplayList`.
  - **Split-brain isolation API:** Clean `DrawScope` abruptly drops to Skia-style `drawIntoCanvas { canvas.saveLayer(..., Paint()) ... canvas.restore() }` the moment you need an isolated compositing group.

---

### 2.5 Linebender Vello (`Scene` → 2026 `RenderContext` / `FillDraw`)
*(Verified against `linebender/vello` `vello_common/src/draw.rs` and `vello_cpu/src/render.rs`, plus the 2025 Vello ergonomics study.)*

```rust
// Classic vello::Scene (stateless 5-arg positional calls — verbose in practice):
// scene.fill(Fill::NonZero, Affine::IDENTITY, &brush, None, &check_path);

// 2026 Vello sparse-strips (vello_cpu / vello_gpu): parameter structs with defaults
ctx.fill(FillDraw::new(Rect::new(0.0, 0.0, 24.0, 24.0), Color::from_rgb8(38, 115, 255)));

// Non-isolating clip is separate from isolating layer (blend / opacity / mask / filter)
ctx.push_clip(&clip_path, Affine::IDENTITY);
ctx.push_layer(Layer::new().with_opacity(0.9), Affine::IDENTITY);

let stroke = Stroke::new(2.5).with_caps(Cap::Round);
ctx.stroke(StrokeDraw::new(&check_path, &stroke, Color::WHITE));

// Text seam: strictly pre-shaped glyph IDs + positions (shaping lives outside in `parley`)
ctx.glyph_run(&mut resources, &font_data, Color::WHITE)
    .font_size(14.0)
    .fill_glyphs(shaped_glyphs.iter().copied());

ctx.pop_layer();
ctx.pop_clip();
```

- **Good:**
  - **Exemplary separation of concerns (`kurbo` geometry / `peniko` brushes / `parley` shaping):** The 2D canvas strictly draws pre-shaped glyph runs (`FontData` + `(glyph_id, x, y)`), keeping HarfBuzz/BiDi/line-breaking completely out of the renderer.
  - **Empirical ergonomics lesson (2025 → 2026):** Auditing real Vello callers showed ~90%+ passed `Fill::NonZero`, `Affine::IDENTITY`, and `brush_transform = None` — prompting the 2026 switch to defaulted parameter structs (`FillDraw::new(shape, paint)`), which Swift gets natively via default parameter values.
  - **Explicit `push_clip` vs. `push_layer` split:** Keeps cheap geometric clips distinct from isolated compositing groups (which Vello executes inline on its tile blend stack without offscreen textures when possible).
- **Bad:**
  - **No matrix stack:** Deeply nested local coordinate spaces require manually multiplying and threading `Affine` values at every call.
  - **Manual `push_*`/`pop_*` pairs** can still be unbalanced on early return.
  - **No spatial index / BBH inside `Scene`:** And classic `Scene::append(&child, Some(affine))` rewrites every child transform in `O(N)`.

---

### 2.6 Direct2D (`ID2D1DeviceContext` → `ID2D1CommandList`)

```cpp
// Recording hijacks a live device context via SetTarget(cmdList)
ComPtr<ID2D1CommandList> cmdList;
dc->CreateCommandList(&cmdList);

dc->SetTarget(cmdList.Get());
dc->BeginDraw();
dc->FillRoundedRectangle(D2D1::RoundedRect(D2D1::RectF(0, 0, 24, 24), 6, 6), blueBrush.Get());
dc->PushLayer(D2D1::LayerParameters1(D2D1::InfiniteRect(), nullptr,
              D2D1_ANTIALIAS_MODE_PER_PRIMITIVE, D2D1::IdentityMatrix(), 0.9f), nullptr);
dc->DrawGeometry(checkGeom.Get(), whiteBrush.Get(), 2.5f, roundStrokeStyle.Get());
dc->PopLayer();
dc->EndDraw();
cmdList->Close(); // seals the command list for playback

// ID2D1CommandList inherits from ID2D1Image -> plugs directly into DrawImage, Effects, or ImageBrush!
dc->SetTarget(swapchainBitmap.Get());
dc->BeginDraw();
dc->DrawImage(cmdList.Get());            // replay crisp vectors at target DPI
blurEffect->SetInput(0, cmdList.Get());  // or feed directly into an ID2D1Effect DAG
dc->EndDraw();
```

- **Good:**
  - **`ID2D1CommandList : ID2D1Image` unification:** A recorded vector display list can be drawn directly, tiled as an `ID2D1ImageBrush` pattern, or plugged straight into an effect graph without premature rasterization.
  - **Explicit value-vs-reference capture rules:** Brushes and transforms are snapshotted by value into the command list; heavy bitmaps and immutable `ID2D1PathGeometry` objects are retained by reference.
  - **`Stream(ID2D1CommandSink*)` visitor:** Lets backends, printers, or inspectors replay the recorded command stream generically.
- **Bad:**
  - **Device-context-bound recording:** You cannot build a command list without a live GPU `ID2D1DeviceContext` (breaks context-free Tier-1 values and cross-device/background creation).
  - **COM verbosity & modal target switching:** `SetTarget` / `BeginDraw` / `EndDraw` / `Close` plus manual `PushLayer` / `PopLayer` and `SetTransform` bookkeeping.

---

### 2.7 GTK4 (`GtkSnapshot` → `GskRenderNode`)

```c
// Immutable GskPath built via GskPathBuilder
GskPathBuilder *pb = gsk_path_builder_new();
gsk_path_builder_move_to(pb, 4, 12);
gsk_path_builder_line_to(pb, 10, 18);
gsk_path_builder_line_to(pb, 20, 6);
GskPath *check = gsk_path_builder_free_to_path(pb);

// Record via GtkSnapshot -> produces immutable, inspectable GskRenderNode tree
GtkSnapshot *snap = gtk_snapshot_new();
GskRoundedRect rrect = GSK_ROUNDED_RECT_INIT(0, 0, 24, 24);
gtk_snapshot_push_rounded_clip(snap, &rrect);
gtk_snapshot_append_color(snap, &blue, &GRAPHENE_RECT_INIT(0, 0, 24, 24));
gtk_snapshot_pop(snap);

gtk_snapshot_push_opacity(snap, 0.9);
GskStroke *stroke = gsk_stroke_new(2.5f);
gsk_stroke_set_line_cap(stroke, GSK_LINE_CAP_ROUND);
gtk_snapshot_append_stroke(snap, check, stroke, &white);
gsk_snapshot_pop(snap);

GskRenderNode *node = gtk_snapshot_free_to_node(snap);
```

- **Good:**
  - **Inspectable, serializable, immutable render tree:** `GskRenderNode` carries exact bounds on every node and serializes to a human-readable `.node` file for trivial golden/regression tests.
  - **Clean `GskPathBuilder` → immutable `GskPath` + `GskPathMeasure`:** Path construction, immutable rendering, and arc-length/tangent queries are cleanly factored.
  - **Generalized `push_fill` / `push_stroke`:** In addition to solid-color `append_fill`, `push_fill` lets any arbitrary child rendering fill a path mask (gradients, textures, shaders).
- **Bad:**
  - **Heap-allocated node tree overhead:** Every op allocates a refcounted GObject node — great for coarse widget trees, poor cache locality and high allocation churn for 10,000-primitive charts or vector illustrations compared to a flat byte buffer.
  - **Manual C `push_*` / `pop` pairs:** Unbalanced pops silently corrupt the tree or assert at runtime.

---

### 2.8 HTML5 Canvas 2D (`CanvasRenderingContext2D`)

```js
// Full modal state machine + immediate rasterization
ctx.save();
ctx.fillStyle = "#2673ff";
ctx.beginPath();
ctx.roundRect(0, 0, 24, 24, 6);
ctx.fill();

ctx.globalAlpha = 0.9; // affects each draw individually — NOT an isolated group!
ctx.strokeStyle = "#ffffff";
ctx.lineWidth = 2.5;
ctx.lineCap = "round";
ctx.beginPath();       // forgetting beginPath() silently re-strokes the roundRect above!
ctx.moveTo(4, 12);
ctx.lineTo(10, 18);
ctx.lineTo(20, 6);
ctx.stroke();
ctx.restore();
```

- **Good:**
  - **Lowest barrier to entry:** Ubiquitous mental model; `Path2D` eventually added reusable path geometry.
- **Bad:**
  - **Modal state leaks everywhere:** `fillStyle`, `strokeStyle`, `globalAlpha`, `globalCompositeOperation`, shadows, line dashes, and the single global current path all persist across calls until manually reset or popped.
  - **`save()`/`restore()` is coarse and error-prone:** Snapshots the entire style+transform+clip dictionary on every save and leaks silently on exceptions.
  - **No recorded IR, no bounds, and no isolated layer primitive:** `globalAlpha` modulates each draw independently (overlapping strokes double-blend), and there is no display-list representation for culling or replay.

---

## 3. Key Design Axis Takeaways for Abelia

### 1. Internal IR: Abelia-Owned Flat `[DrawOp]` Buffer + Lazy `SkPicture` Cache (Flutter Pattern)
We have two ways to back `DisplayList` internally:

| Approach | Pros | Cons |
|---|---|---|
| **A. Thin wrapper around `SkPicture`** | Zero replay translation; built-in `SkRTreeFactory` culling; minimal code | Couples Tier-1 values to Skia C++ types; cannot inspect ops in unit tests without rasterizing; loses upfront metadata unless tracked manually; locks out future non-Skia backends |
| **B. Abelia-owned flat op buffer + lazy `SkPicture` cache (Recommended)** | Pure Swift Tier-1 `Sendable` value (zero `Compositor` or Skia factory); automatic `inkBounds` + static analysis flags in `O(1)`; trivial op-level unit tests; backend-portable | Small dispatch loop into `SkCanvas` on replay (amortized away for large lists via lazy `SkPicture` + `SkRTree` cache) |

- **Recommended strategy (Option B):**
  - Store recorded commands in an immutable, compact flat storage (`[DrawOp]` + contiguous side buffers for points/glyphs/floats — same philosophy as Flutter's `DisplayList` and Abelia's own `[SceneOp]`).
  - Compute rich metadata **in `O(1)` during recording**:
    - `inkBounds: Rect` — exact bounding box of all recorded ops transformed by the active CTM (including stroke expansion and layer clips).
    - `opCount: Int` — total recorded primitives.
    - `readsDestination: Bool` — `true` if any op uses a non-`.srcOver` blend mode or custom `Blender`. Lets `SceneRenderer` prove when an enclosing `Blend(.srcOver)` isolation wrapper can be safely elided.
    - `canApplyGroupOpacity: Bool` — `true` when primitives are disjoint (or single-leaf), letting a parent `Opacity` modifier modulate alpha inline without a `saveLayer` (Flutter's `can_apply_group_opacity()` optimization).
  - **Lazy `SkPicture` + `SkRTree` lowering threshold:** Small display lists (`opCount <= 64`: icons, text runs, badges) replay directly from the flat buffer into `SkCanvas` with zero extra allocation; large display lists (`opCount > 64`: complex SVGs, charts, maps) lazily materialize and cache a culled `SkPicture` (built with `SkRTreeFactory`) on first render so dirty-rect/viewport culling skips off-screen ops in `O(log N)`.
  - *(Because the public API hides the storage completely, Option A could even be used as a temporary bootstrap and swapped to Option B with zero public API churn.)*

### 2. Separate Logical `bounds` from Auto-Computed `inkBounds`
In `AbeliaScene` ([scenegraph.md](../design/scenegraph.md)), the `DisplayList` emitter fits a recorded `DisplayList` into `node.size` via `ContentFit` / gravity. That exposes a subtle trap if a `DisplayList` only has a single `bounds` rect:
- A `24×24` icon whose strokes only occupy `(3, 3, 18, 18)` **must** fit and align by its **logical `24×24` viewport** — otherwise fitting by tight ink bounds stretches icons unevenly and destroys optical padding.
- Conversely, a chart or thick stroke that overflows `(0, 0, 24, 24)` **must** report its **tight `inkBounds`** so culling, damage rects, and `SceneNode.visualBounds` never clip valid ink.
- **Takeaway:** Store both:
  - `logicalBounds: Rect` — optional explicit viewport passed to `DisplayList(bounds:)` / `DisplayList(size:)`, defaulting to `inkBounds` when omitted. Used by `ContentFit` / gravity.
  - `inkBounds: Rect` — always computed automatically from recorded ops under active transforms/clips. Used by culling, damage rects, and `visualBounds`.

### 3. Stateless `fill`/`stroke` + Scoped Closures on `~Copyable` `inout DrawContext`
Combine **Jetpack Compose `DrawScope`** (stateless per-call styling + scoped closures), **SwiftUI `GraphicsContext`** (`drawLayer` + Swift ergonomics), and **Vello 2026** (defaulted fill/stroke parameters + separate clip vs. layer):
- **Reuse `AbeliaScene`'s existing value types — zero duplicate `Paint` class:**
  - `Shape`, `Brush` (solid, gradients, `Image` with UV/crop/9-slice, `ExternalTexture`, future shaders), `Stroke` (width, alignment, cap/join, trim, dash), `BlendMode` / custom `Blender`, `MaskMode`.
- **Stateless per-call draws with Swift defaults:**
  - `ctx.fill(shape, with: brush, fillRule: .nonZero, blendMode: .srcOver)`
  - `ctx.stroke(shape, with: brush, style: stroke, blendMode: .srcOver)`
  - Zero modal color/stroke/blend state to leak across calls, zero per-call `Paint` object allocations, and fast overloads for `Rect`, `RoundedRect`, `Circle`, `Line`, `Shape`, and `Path`.
- **Lexically scoped closures on `~Copyable` `DrawContext`:**
  - `withTransform`, `withClip`, `withMask`, `withLayer` replace manual `save()`/`restore()` and `saveLayer()`/`restore()`.
  - Making `DrawContext: ~Copyable` and passing it `inout` to non-escaping closures makes it **statically impossible** to escape the recorder, leak a matrix/clip/layer on early `return` or typed `throws(E)`, or confuse value-copied contexts (avoiding SwiftUI `GraphicsContext`'s modal `opacity`/`blendMode` ambiguity).

### 4. Immutable `Path` via `PathBuilder` + Separate `PathMeasure`
Every modern 2D API converged here (Skia m143+ `SkPathBuilder` → `SkPath`, GTK4 `GskPathBuilder` → `GskPath` + `GskPathMeasure`, Direct2D `ID2D1GeometrySink` → `ID2D1PathGeometry`, SwiftUI `Path`, `kurbo::BezPath`):
- `Path` is a Tier-1 immutable `Sendable` value constructed via `Path { p in ... }` (where `p` is an `inout PathBuilder` (`~Copyable`)).
- Immutable `Path` can be freely shared across threads, cached across frames, hashed/keyed for render-side `SkPath` caching, and queried via a separate `PathMeasure` type (arc length, point/tangent at distance, trim sub-path extraction).

### 5. Shaped `GlyphRun` Text Seam (No String Shaping in `AbeliaScene`)
Aligned with [highlevel-design.md](../highlevel-design.md#L46-L51) (3-seam text architecture) and Vello/Parley + Skia `SkTextBlob`:
- `DisplayList` never accepts raw unshaped `String`s or pulls in HarfBuzz/BiDi/line-breaking.
- Instead, the Text shaping/layout layer produces immutable `Sendable` `GlyphRun` values (`FontFaceRef`, `fontSize`, variation axes / synthetic oblique flags, contiguous `(glyphID, position)` arrays) that `DrawContext.drawGlyphs(_:with:blendMode:)` records — lowering directly to `SkTextBlob` on Skia Graphite/CPU.

### 6. Strict Boundary with `SceneNode` (+ High-Count Escape Hatches & Future Synergy)
- **Explicitly excluded from `DisplayList`:**
  - **No `Backdrop`:** Backdrop capture interacts with `SceneRenderer`'s `surfaceStack`, `BackdropGroup`, and damage-rect expansion — it belongs exclusively on `SceneNode` as a `Backdrop` emitter.
  - **No animatable property slots:** `DisplayList` is immutable static content. Anything animated on the render thread lives in `SceneNode`'s modifier chain.
- **Included in `DisplayList`:**
  - Primitives (`fill`, `stroke`, `drawImage` convenience over `Brush.image`, `drawGlyphs`, nested `drawDisplayList` in `O(1)`).
  - Scopes (`withTransform`, `withClip`, `withMask`, `withLayer`).
  - High-count geometry escape hatches matching [highlevel-design.md](../highlevel-design.md#L71): `drawAtlas` (batched sprite transforms + UVs + optional tints → `SkCanvas::drawAtlas`) and `drawVertices` (indexed triangle mesh + UVs/colors → `SkCanvas::drawVertices`).
- **Future Direct2D-style synergy:** Because `DisplayList` is a Tier-1 immutable value, `Brush` and `EffectGraph` can later accept a `DisplayList` directly (`Brush.displayList(...)` → `SkPicture::makeShader`, or vector input to an effect DAG) without premature rasterization.

---

## 4. Sketch of Abelia's `DisplayList` & `DrawContext` Public API

*(Zero Skia types, zero Signal types, zero `@MainActor`; Swift 6 `~Copyable` builders & typed throws.)*

```swift
// MARK: - Immutable Path via ~Copyable PathBuilder

public struct Path: Sendable {
    public var bounds: Rect { ... }

    public init<E: Error>(_ build: (inout PathBuilder) throws(E) -> Void) throws(E)
    // Convenience non-throwing overload / primitives (rect, roundedRect, circle, ...)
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

// MARK: - Shaped Glyph Run (Text Shaping -> AbeliaScene Seam)

public struct PositionedGlyph: Sendable {
    public var id: UInt16
    public var position: Vec2
}

public struct GlyphRun: Sendable {
    public var font: FontFaceRef
    public var fontSize: Float
    public var glyphs: [PositionedGlyph] // contiguous storage; lowers to SkTextBlob
    public var bounds: Rect              // optional shaper-provided ink bounds
}

// MARK: - Tier-1 Immutable DisplayList

public struct DisplayList: Sendable {
    /// Explicit logical viewport used by `ContentFit` / gravity (defaults to `inkBounds`).
    public var logicalBounds: Rect { ... }

    /// Tight bounding box of all recorded ink (used for culling, damage, and `visualBounds`).
    public var inkBounds: Rect { ... }

    public var opCount: Int { ... }
    public var isEmpty: Bool { ... }

    /// Static analysis flags computed in O(1) during recording for SceneRenderer optimizations.
    public var readsDestination: Bool { ... }
    public var canApplyGroupOpacity: Bool { ... }

    public init<E: Error>(
        bounds: Rect? = nil,
        _ record: (inout DrawContext) throws(E) -> Void
    ) throws(E)

    public init<E: Error>(
        size: Size,
        _ record: (inout DrawContext) throws(E) -> Void
    ) throws(E)
}

// MARK: - Scoped, Stateless DrawContext (~Copyable)

public struct DrawContext: ~Copyable {
    // 1. Stateless primitive fills & strokes (reuses AbeliaScene's Shape, Brush, Stroke, BlendMode)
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

    // 2. Images, shaped glyph runs, and nested DisplayLists
    public mutating func drawImage(
        _ image: Image,
        in dst: Rect,
        src: Rect? = nil,
        sampling: ImageSampling = .linear,
        opacity: Float = 1.0,
        blendMode: BlendMode = .srcOver
    )
    public mutating func drawGlyphs(
        _ run: GlyphRun,
        with brush: Brush,
        blendMode: BlendMode = .srcOver
    )
    public mutating func drawDisplayList(_ list: DisplayList, at origin: Vec2 = .zero)

    // 3. High-count geometry escape hatches (particles, sprites, custom meshes)
    public mutating func drawAtlas(
        _ atlas: Image,
        sprites: [AtlasSprite], // RSXform + srcRect + optional tint
        sampling: ImageSampling = .linear,
        blendMode: BlendMode = .srcOver
    )
    public mutating func drawVertices(
        _ vertices: VertexMesh, // positions, optional UVs/colors, indices
        with brush: Brush,
        blendMode: BlendMode = .srcOver
    )

    // 4. Lexically scoped state & isolation (impossible to mismatch save/restore)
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

    /// Isolated compositing group (explicit isolation when called with default args).
    public mutating func withLayer<E: Error>(
        bounds: Rect? = nil,
        opacity: Float = 1.0,
        blendMode: BlendMode = .srcOver,
        effect: EffectGraph? = nil,
        _ body: (inout DrawContext) throws(E) -> Void
    ) throws(E)
}
```

### Example Usage & `SceneNode` Integration

```swift
// Build an immutable Path + DisplayList on any thread (zero Compositor / Skia context needed)
let check = Path { p in
    p.move(to: Vec2(4, 12))
    p.line(to: Vec2(10, 18))
    p.line(to: Vec2(20, 6))
}

let badge = DisplayList(size: Size(24, 24)) { ctx in
    ctx.fill(RoundedRect(Rect(x: 0, y: 0, width: 24, height: 24), radius: 6), with: .color(.accent))

    ctx.withLayer(opacity: 0.9) { layer in
        layer.stroke(
            check,
            with: .color(.white),
            style: Stroke(width: 2.5, cap: .round, join: .round)
        )
    }
}

// Attach to a SceneNode — `ContentFit.contain` maps `badge.logicalBounds` (24x24) into `node.size`
let iconNode = scene.makeNode()
iconNode.frame = Rect(x: 16, y: 16, width: 48, height: 48)
iconNode.append(.displayList(badge, fit: .contain))
```
