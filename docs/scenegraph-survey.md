# Scenegraph API Survey

Survey of production UI framework scenegraph / compositing APIs to inform Abelia's public Scenegraph layer (backed by **Skia Graphite**).

---

## 1. Comparison Matrix

| System | Tree Model | Update / Commit | Node Properties | Effects & Custom Shaders | Backdrop Effects | Animations | Backend |
|---|---|---|---|---|---|---|---|
| **HarmonyOS Rosen** | Retained client `RSNode` -> server `RSRenderNode` (`ACTIVE`/`INACTIVE`/`LAZY_LOAD`) | `RSCommand` delta batches via `RSTransactionHandler` (IPC) + `RSDrawable::OnSync` | **Sparse lazy `ModifierNG::RSModifier` slots** (43 fixed `RSModifierType`s) compiled into **54 fixed `RSDrawableSlot` stages** | 3 filter slots (`BACKGROUND_FILTER`, `COMPOSITING_FILTER`, `FOREGROUND_FILTER`), `ui_effect::Filter` / `VisualEffect`, `RSNGShaderBase` | `BACKGROUND_FILTER` + **`USE_EFFECT`** (shares ancestor `RSEffectRenderNode` backdrop capture) | `RSNode::OpenImplicitAnimation` + `RSAnimatableProperty<T>` evaluated on Render Service | OH Drawing (Skia / DDGR) |
| **Apple Core Animation** | Retained `CALayer` (model / presentation / render trees) | Implicit & explicit `CATransaction` (IPC to WindowServer) | Fixed property bag on `CALayer`, fixed compositing order | `filters` (`CIFilter`, public on macOS; restricted/private `CAFilter` on iOS), `compositingFilter` | `backgroundFilters` (macOS public; unsupported on iOS) + private `CABackdropLayer` (`groupName` sharing) | Additive `CAAnimation` + `CASpringAnimation` (velocity-preserving) | Metal |
| **Windows.UI.Composition** | Retained `Visual` (`ContainerVisual`, `SpriteVisual`, `LayerVisual`) | Auto/scoped `CompositionCommitBatch` to DWM | Fixed visual props + `Brush` + `LayerVisual.Effect` | **Compiled Effect DAG**: `IGraphicsEffect` -> `CompositionEffectFactory` -> `CompositionEffectBrush` | `CompositionBackdropBrush` + `HostBackdropBrush` (explicit input to Effect DAG) | Keyframe, Spring, **`ExpressionAnimation`** (driven by scroll/props), `ImplicitAnimationCollection` | Direct2D / D3D |
| **Flutter Engine** | Per-frame `SceneBuilder` + retained `EngineLayer` subtrees | Immutable `ui.Scene` handed to raster thread | Explicit wrapper layers (`TransformLayer`, `ClipRRectLayer`, `OpacityLayer`, `ImageFilterLayer`) | `ImageFilter` DAG (`blur`, `matrix`, `compose`, `shader` FragmentProgram) | `BackdropFilterLayer` + **`BackdropKey` / `BackdropGroup`** (shared backdrop capture) | Driven on UI thread (no render-thread animation engine) | Impeller / Skia |
| **GTK4 GSK** | Immutable per-frame `GskRenderNode` tree | Pass root `GskRenderNode` to `GskRenderer` | Algebraic wrapper nodes (`Transform`, `Clip`, `Opacity`, `Blur`, `Blend`, `Mask`, `Container`) | Built-in nodes + `GskGLShaderNode` (limited/deprecated) | No general arbitrary backdrop node (focus on static compositing) | UI thread rebuilds tree (reusing unchanged subtrees via refcount) | Vulkan / GL / Cairo |
| **Android `RenderNode` / Compose `GraphicsLayer`** | Retained `RenderNode` (display list + properties) | Synced to `RenderThread` at draw commit | Fixed property bag + `CompositingStrategy` (`Auto`/`Offscreen`/`ModulateAlpha`) | Immutable `RenderEffect` DAG (`blur`, `colorFilter`, `chain`, `runtimeShader` AGSL) | No built-in backdrop read on `RenderNode` (requires canvas `saveLayer` / `Window` blur) | UI thread in public SDK (`RenderNodeAnimator` is `@hide` internal) | Skia (HWUI) |
| **Chromium `cc` / Viz** | Flat `DisplayItemList` + 4 decoupled **`PropertyTrees`** | Main -> Impl commit (`PendingTree` -> `ActiveTree`) | Decoupled `TransformTree`, `ClipTree`, `EffectTree`, `ScrollTree` | `FilterOperations` on `EffectNode` | `backdrop_filters` + `backdrop_filter_bounds` on `EffectNode` (forces `RenderSurface`) | Impl-thread animations on property-tree nodes (scroll, transform, opacity, filter) | Skia (Graphite / Ganesh) |
| **Qt Quick Scene Graph (QSG)** | Retained mutable `QSGNode` tree owned by render thread | Brief stop-the-world **sync phase** (`updatePaintNode` mutates nodes directly) | Explicit structural nodes (`Transform`, `Clip`, `Opacity`, `Geometry`, `RenderNode`) + granular `DirtyState` flags | `QSGMaterial` (QRhi shaders), `ShaderEffect`, **`MultiEffect`** (fused single-pass), `QSGRenderNode` (inline raw QRhi) | Explicit subtree-to-texture capture (`ShaderEffectSource` / `layer.enabled`), no implicit arbitrary backdrop capture | **`QQuickAnimator`** mutates `QSGTransformNode`/`QSGOpacityNode` directly on render thread (GUI-thread `PropertyAnimation` otherwise) | QRhi (Vulkan / Metal / D3D11/12 / GL) |

---

## 2. System-by-System Breakdown

### 2.1 HarmonyOS Rosen (`RSNode` / `ModifierNG::RSModifier` / `RSDrawableSlot`)
*(Verified against OpenHarmony `graphic_graphic_2d`: `rs_node.h`, `modifier_ng/rs_modifier_ng_type.h`, `drawable/rs_drawable.h`, `render/rs_filter.h`, `animation/rs_animation_timing_curve.h`.)*

```cpp
// RSNode setters lazily allocate ModifierNG::RSModifier slots via SetPropertyNG on first use.
auto card = RSCanvasNode::Create();
card->SetBounds(0, 0, 320, 180);
card->SetCornerRadius(16.0f);
card->SetClipToBounds(true);
card->SetBackgroundFilter(RSFilter::CreateBlurFilter(12.0f, 12.0f));

// Implicit animation block batches property deltas into RSTransactionHandler -> IPC RSCommand
// RSAnimationTimingCurve splits CreateSpring (replaces + preserves velocity) vs CreateInterpolatingSpring (additive)
RSNode::OpenImplicitAnimation(uiContext, timingProtocol, RSAnimationTimingCurve::SPRING);
card->SetTranslate({0.0f, 120.0f});
card->SetAlpha(0.85f);
RSNode::CloseImplicitAnimation(uiContext);

// Custom draw/property modifiers can also be attached directly:
card->AddModifier(customContentModifier); // e.g. ModifierNG::RSContentStyleModifier
```

- **Good:**
  - **Sparse lazy modifier allocation:** `ModifierNG::RSModifier` allocates only the property structs actually touched (43 `RSModifierType` enums), keeping empty layout containers cheap.
  - **Clean client->server sync & lazy nodes:** `RSCommand` transaction batches + `RSNodeState::LAZY_LOAD` defer server-side allocation until needed; `RSDrawable` cleanly splits `OnUpdate` / `OnSync` / `OnDraw`.
  - **3 distinct filter slots + shared backdrop:** Separates `BACKGROUND_FILTER` (backdrop), `COMPOSITING_FILTER` (content+children), and `FOREGROUND_FILTER` (outer unclipped), plus `USE_EFFECT` to share an ancestor `RSEffectRenderNode`'s backdrop capture.
  - **Explicit spring collision modes:** `RSAnimationTimingCurve::CreateSpring` preserves velocity on interruption while `CreateInterpolatingSpring` blends additively.
- **Bad:**
  - **Still a hard-coded fixed-stage pipeline under the hood:** Dirty modifiers compile into a fixed 54-slot `RSDrawableSlot` order (`Transition/Bounds -> Background -> Content/Children -> Foreground -> Extra/Overlay`). You cannot freely reorder e.g. `Blur -> Clip -> Rotate` without nesting extra `RSNode`s.
  - **Giant monolithic enum/setter surface:** `rs_node.h` is ~2,650 lines of setters, and `RSFilter::FilterType` hardcodes ~30 ad-hoc UI effects (`WATER_RIPPLE`, `DISPLACEMENT_DISTORT`, `DISPERSION`, `BEZIER_WARP`, `FROSTED_GLASS`, `GASIFY`, `PARTICLE_ABLATION`) directly into core engine enums instead of a composable effect graph.

---

### 2.2 Apple Core Animation (`CALayer` / `CATransaction` / `CABackdropLayer`)

```swift
// Model tree mutation + explicit velocity-preserving spring animation
let card = CALayer()
card.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
card.cornerRadius = 16
card.masksToBounds = true

// Shared backdrop capture across sibling glass cards (private CABackdropLayer)
let backdrop = CABackdropLayer()
backdrop.groupName = "glass-sheet"
backdrop.filters = [blurFilter]
card.addSublayer(backdrop)

// Additive spring animation preserves momentum when interrupted mid-flight
let spring = CASpringAnimation(keyPath: "position.y")
spring.fromValue = card.position.y - 120
spring.toValue = 0
spring.isAdditive = true
spring.damping = 18
spring.stiffness = 220

CATransaction.begin()
CATransaction.setDisableActions(true)
card.position.y += 120 // update model immediately
card.add(spring, forKey: nil) // stack additive offset on render tree
CATransaction.commit()
```

- **Good:**
  - **Gold-standard animation interruption:** Additive animations (`isAdditive = true`) and velocity-preserving `CASpringAnimation` handle mid-flight retargeting seamlessly on the render server.
  - **Three-tree separation:** Clean conceptual split between Model (UI thread), Presentation (interpolated snapshot), and Render (compositor).
  - **Backdrop grouping (`CABackdropLayer.groupName`):** Multiple glass cards share one backdrop capture & blur pass.
- **Bad:**
  - **Fixed compositing stage order + bloated property bag:** Every `CALayer` carries dozens of properties in one fixed evaluation order (`background -> contents -> sublayers -> border -> mask -> filters -> opacity -> shadow -> transform`). Reordering effects forces artificial wrapper layers.
  - **Stringly-typed keyPaths & quirky implicit actions:** `keyPath: "position.y"` is unchecked at compile time; implicit animations firing unexpectedly on standalone `CALayer`s force `CATransaction.setDisableActions(true)` boilerplate everywhere.
  - **Platform/SPI fragmentation:** `CALayer.backgroundFilters` works publicly on macOS but is unsupported on iOS (which requires `UIVisualEffectView`), and `CABackdropLayer` + `CAFilter` remain private SPI across Apple platforms.

---

### 2.3 Windows.UI.Composition (`Visual` / `LayerVisual` / `CompositionEffectFactory`)

```csharp
// 1. Compile Effect DAG blueprint once, explicitly opting in animatable paths
var blur = new GaussianBlurEffect {
    Name = "Blur",
    BlurAmount = 12f,
    BorderMode = EffectBorderMode.Hard,
    Source = new CompositionEffectSourceParameter("backdrop")
};
var factory = compositor.CreateEffectFactory(blur, new[] { "Blur.BlurAmount" });

// 2. Instantiate lightweight brush + wire backdrop source
var brush = factory.CreateBrush();
brush.SetSourceParameter("backdrop", compositor.CreateBackdropBrush());

var card = compositor.CreateSpriteVisual();
card.Size = new Vector2(320, 180);
card.Brush = brush;

// 3. Flattened subtree group for group-level effects
var group = compositor.CreateLayerVisual();
group.Children.InsertAtTop(card);

// 4. Compositor-thread ExpressionAnimation (e.g. parallax linked to scroll offset)
var expr = compositor.CreateExpressionAnimation("-scroller.Translation.Y * 0.5");
expr.SetReferenceParameter("scroller", scrollProps);
card.StartAnimation("Offset.Y", expr);

// 5. Animate effect uniform directly on compositor thread
var anim = compositor.CreateScalarKeyFrameAnimation();
anim.InsertKeyFrame(1f, 24f);
anim.Duration = TimeSpan.FromMilliseconds(250);
brush.StartAnimation("Blur.BlurAmount", anim);
```

- **Good:**
  - **Compile-time static vs dynamic split:** `CreateEffectFactory(graph, animatableProperties)` lets the compositor constant-fold non-animatable parameters and reuse one compiled graph across many brushes.
  - **Explicit subtree flattening (`LayerVisual`):** Offscreen textures are only allocated when a `LayerVisual` needs group opacity/effect isolation.
  - **`ExpressionAnimation` & `ImplicitAnimationCollection`:** Linked motion (parallax, collapsing headers, sticky footers) runs completely off the UI thread at display refresh rate.
- **Bad:**
  - **Stringly-typed everything:** `"Blur.BlurAmount"`, `"Offset.Y"`, `"-scroller.Translation.Y * 0.5"` fail silently or throw at runtime on typos.
  - **Rigid `Visual` subclass hierarchy:** `ContainerVisual` vs `SpriteVisual` vs `LayerVisual` vs `ShapeVisual` forces replacing/reparenting nodes if a container dynamically gains an effect or fill.

---

### 2.4 Flutter Engine (`Layer` / `SceneBuilder` / `EngineLayer` / `BackdropKey`)

```dart
// Framework traverses retained RenderObject/Layer tree and builds an immutable ui.Scene
final builder = ui.SceneBuilder();

// Passing `oldLayer` lets the engine reuse cached GPU/raster subtrees across frames
final transformLayer = builder.pushTransform(
  matrix4Storage,
  oldLayer: _cachedTransformLayer,
);
final clipLayer = builder.pushClipRRect(
  ui.RRect.fromLTRBR(0, 0, 320, 180, const ui.Radius.circular(16)),
  oldLayer: _cachedClipLayer,
);

// Shared backdrop capture via BackdropKey (all layers sharing key capture once)
final backdropLayer = builder.pushBackdropFilter(
  ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12, tileMode: ui.TileMode.mirror),
  backdropId: sharedBackdropKey.id,
  oldLayer: _cachedBackdropLayer,
);

builder.addPicture(ui.Offset.zero, recordedPicture);
builder.pop(); // backdrop
builder.pop(); // clip
builder.pop(); // transform

final ui.Scene scene = builder.build();
flutterView.render(scene);
scene.dispose();
```

- **Good:**
  - **1:1 match with Skia/Impeller:** Push/pop layers lower straight to `saveLayer` / `clipRRect` / `concat` / `drawPicture` with zero impedance mismatch.
  - **Clean public shared backdrop API (`BackdropKey` / `BackdropGroup`):** Multiple frosted-glass widgets share one backdrop readback & blur pass without private APIs.
  - **Retained subtrees via `EngineLayer`:** Reuses unchanged subtrees without maintaining a full two-way mutation protocol.
- **Bad:**
  - **No render-thread animation engine:** Every animated frame wakes the UI/Dart thread to tick animations, dirty layers, and rebuild `SceneBuilder` from the root.
  - **Push/pop stack ergonomics:** Easy to mismatch `push`/`pop` or allocate redundant layers; no built-in exit-ghost retention when a widget unmounts.

---

### 2.5 GTK4 GSK (`GskRenderNode`)

```c
// Pure immutable algebraic tree: every operation is an explicit wrapper node.
// Note: GskRenderNode constructors are `transfer none` on children (caller still unrefs intermediates);
// in widget code `GtkSnapshot` wraps this in a stack API that manages refs automatically.
GdkRGBA bg_color = { 0.12f, 0.14f, 0.22f, 1.0f };
graphene_rect_t bounds = GRAPHENE_RECT_INIT(0, 0, 320, 180);
GskRenderNode *fill = gsk_color_node_new(&bg_color, &bounds);

// Order is 100% explicit in the tree structure: Blur -> RoundedClip -> Transform
GskRenderNode *blurred = gsk_blur_node_new(fill, 12.0f);
gsk_render_node_unref(fill);

GskRoundedRect rrect;
gsk_rounded_rect_init_from_rect(&rrect, &bounds, 16.0f);
GskRenderNode *clipped = gsk_rounded_clip_node_new(blurred, &rrect);
gsk_render_node_unref(blurred);

GskTransform *xf = gsk_transform_translate(NULL, &GRAPHENE_POINT_INIT(0, 120));
GskRenderNode *root = gsk_transform_node_new(clipped, xf);
gsk_render_node_unref(clipped);
gsk_transform_unref(xf);

// Binary nodes compose two explicit subtrees (no implicit destination reads)
// GskRenderNode *blended = gsk_blend_node_new(bottom_node, top_node, GSK_BLEND_MODE_MULTIPLY);

gsk_renderer_render(renderer, root, damage_region);
gsk_render_node_unref(root);
```

- **Good:**
  - **Zero ambiguity in operation order:** `Clip(Blur(x))` vs `Blur(Clip(x))` is structural — no hidden 54-slot stage table to memorize.
  - **Trivial serialization, inspection & golden testing:** Immutable value trees serialize to `.node` files (`gtk4-rendernode-tool`) for deterministic diffing and bug repros.
  - **Clean binary compositing nodes:** `GskBlendNode(bottom, top, mode)` and `GskMaskNode(source, mask, mode)` make data flow explicit.
- **Bad:**
  - **No retained property handles or render-thread animations:** Animating one leaf's transform requires path-copying every ancestor `GskRenderNode` on the UI thread each frame.
  - **Weak arbitrary shader/backdrop story:** No general backdrop-filter node (can't sample arbitrary pixels behind a node in a container) and `GskGLShaderNode` was deprecated in GTK 4.16 (in favor of `GtkGLArea`) as GTK moved to Vulkan/NGL.

---

### 2.6 Android `RenderNode` & Jetpack Compose `GraphicsLayer`

```kotlin
// Android RenderNode (API 29+, RenderEffect API 31+; direct Skia display-list + retained properties)
val outline = Outline().apply { setRoundRect(0, 0, 320, 180, 16f) }
val node = RenderNode("card")
node.setPosition(0, 0, 320, 180)
node.translationY = 120f
node.alpha = 0.85f
node.setOutline(outline)
node.clipToOutline = true
node.setRenderEffect(
    RenderEffect.createBlurEffect(12f, 12f, Shader.TileMode.MIRROR)
)
val canvas = node.beginRecording()
canvas.drawRoundRect(0f, 0f, 320f, 180f, 16f, 16f, paint)
node.endRecording()

// Jetpack Compose GraphicsLayer (adds explicit offscreen buffer control)
val layer = graphicsContext.createGraphicsLayer().apply {
    compositingStrategy = CompositingStrategy.Offscreen // or Auto / ModulateAlpha
    renderEffect = BlurEffect(radiusX = 12f, radiusY = 12f, edgeTreatment = TileMode.Mirror)
    record { drawRoundRect(color = Color.DarkGray, cornerRadius = CornerRadius(16f)) }
}
```

- **Good:**
  - **Separates recording from fast-path transforms/alpha:** Changing `translationY`, `scaleX`, or `alpha` replays the recorded Skia display list without re-running widget draw code.
  - **Explicit `CompositingStrategy`:** Cleanly distinguishes `Auto` vs `Offscreen` (needed for `BlendMode.DstOut`/`Clear` isolation) vs `ModulateAlpha` (avoids offscreen texture when alpha can just modulate draw paint).
  - **Direct Skia lowering:** `RenderEffect` wraps `SkImageFilter` + AGSL (`RuntimeShader`) with minimal glue.
- **Bad:**
  - **Fixed property-bag pipeline:** Same fixed-stage limitations as `CALayer` — can't arbitrarily interleave transforms, clips, and multiple effects on one `RenderNode`.
  - **No public RenderThread animator or backdrop primitive:** `RenderNodeAnimator` is `@hide` (internal framework API only), and backdrop blur isn't a `RenderNode` primitive (requires window-level blur or manual `saveLayer` backdrop plumbing).

---

### 2.7 Chromium `cc` (`DisplayItemList` + `PropertyTrees`)
*(Verified against Chromium `cc/trees/effect_node.h` and `cc/paint/display_item_list.h`.)*

```cpp
// Blink paints flat DisplayItemList chunks tagged with IDs into 4 orthogonal PropertyTrees:
//   TransformTree, ClipTree, EffectTree, ScrollTree
cc::TransformNode& xf = property_trees.transform_tree_mutable().Node(transform_id);
xf.local.MakeIdentity();
xf.local.Translate(0.0f, 120.0f);

cc::EffectNode& effect = property_trees.effect_tree_mutable().Node(effect_id);
effect.opacity = 0.85f;
effect.backdrop_filters.Append(cc::FilterOperation::CreateBlurFilter(12.0f));
effect.backdrop_filter_bounds = SkPath::RRect(SkRRect::MakeRectXY(SkRect::MakeWH(320, 180), 16, 16));
effect.backdrop_filter_quality = 0.5f; // optional downsample scale factor
effect.render_surface_reason = cc::RenderSurfaceReason::kBackdropFilter; // also has kBackdropScope!

// Paint ops recorded into DisplayItemList (unpaired draw op -> EndPaintOfUnpaired(visual_rect)):
display_list->StartPaint();
display_list->push<cc::DrawRRectOp>(rrect, flags);
display_list->EndPaintOfUnpaired(gfx::Rect(0, 0, 320, 180));
// Committed main -> impl (PendingTree -> ActiveTree) for off-thread scroll/animations
```

- **Good:**
  - **Best-in-class bounds & render-surface analysis:** Computes exact `RenderSurface` promotion, `backdrop_filter_bounds`, and forward/reverse rect mapping (`MapRect` / `MapRectReverse`) for culling and dirty-rect damage tracking.
  - **Zero-jank compositor scroll & animations:** Decoupled `ScrollTree`/`TransformTree`/`EffectTree` let the impl thread animate properties independently of main-thread jank.
- **Bad:**
  - **Extreme architectural complexity:** Maintaining 4 synchronized parallel trees + paint-chunk coalescing exists to solve CSS's cross-hierarchy quirks (`position: fixed`, `overflow: clip`, stacking contexts) — massive overkill for a non-CSS UI framework.

---

### 2.8 Qt Quick Scene Graph (`QSGNode` / `QSGBatchRenderer` / `QRhi`)

```cpp
// Runs ON THE RENDER THREAD while GUI thread is briefly blocked in the sync phase
QSGNode *CardItem::updatePaintNode(QSGNode *oldNode, UpdatePaintNodeData *) {
    auto *xfNode = static_cast<QSGTransformNode *>(oldNode);
    if (!xfNode) {
        xfNode = new QSGTransformNode();
        auto *opacityNode = new QSGOpacityNode();
        auto *geomNode = new QSGGeometryNode();
        geomNode->setGeometry(makeRoundedRectGeometry(320, 180, 16));
        geomNode->setMaterial(makeCardMaterial()); // QRhi shader pipeline
        opacityNode->appendChildNode(geomNode);
        xfNode->appendChildNode(opacityNode);
    }
    QMatrix4x4 m;
    m.translate(0, pendingY_); // safe to read GUI-thread member only during sync!
    xfNode->setMatrix(m);      // marks QSGNode::DirtyMatrix for QSGBatchRenderer
    return xfNode;
}
```
```qml
// Qt 6 MultiEffect fuses blur + shadow + colorization into a single shader pass;
// `blurMax` is kept static (animating it regenerates shaders/textures) while `blur` (0..1) animates cheaply.
// `ShaderEffectSource` explicitly captures a subtree into a texture (`hideSource: true` hides visuals while keeping input).
ShaderEffectSource { id: bgCapture; sourceItem: backgroundLayer; hideSource: false }
MultiEffect { source: bgCapture; blurEnabled: true; blurMax: 64; blur: 0.8; shadowEnabled: true }
```

- **Good:**
  - **Zero serialization overhead:** Stop-the-world `sync` phase lets `updatePaintNode` mutate the render-thread tree directly in-place with granular `DirtyState` flags (`DirtyMatrix`, `DirtyGeometry`, `DirtyMaterial`).
  - **Explicit subtree capture (`ShaderEffectSource` / `layer.enabled`):** Clean primitive for both shared backdrop capture and recursive feedback textures (fluid sim, motion trails).
  - **Single-pass shader fusion (`MultiEffect`) & inline raw GPU (`QSGRenderNode`):** Eliminates intermediate texture ping-ponging for common stacked effects, and allows raw `QRhiCommandBuffer` nodes inline in z-order.
- **Bad:**
  - **Hazardous threading boundary:** Blocking the GUI thread during `sync` can stall input/layout on heavy syncs, and touching `QQuickItem` outside `updatePaintNode` (or touching `QSGNode` from the GUI thread) causes subtle races/crashes.
  - **No implicit arbitrary backdrop capture:** You must restructure your QML hierarchy around `ShaderEffectSource` to blur whatever happens to sit behind an overlay/popup.
  - **No built-in exit-ghost retention** when an item is destroyed.

---

## 3. Key Design Axis Takeaways for Abelia

### 1. Order-Sensitive Modifier Chain vs. Children Placement
- **Rosen** looks modifier-based externally but actually evaluates in a fixed 54-slot `RSDrawableSlot` table (`Transition -> Background -> Content/Children -> Foreground -> Extra/Overlay`).
- **GTK4 GSK** is truly order-sensitive because every modifier wraps a child subtree.
- **Recommended for Abelia:** Model each `SceneNode`'s modifier chain as a **collapsed unary wrapper chain** (mathematically equivalent to GSK's nested wrapper nodes, without allocating extra child arrays), with an explicit **`ContentSlot` / `ChildrenSlot`** rule:
  - Modifiers *outer* to `Children` (`Transform`, `Clip`, `Opacity`, `EffectGraph`, `Blend`, `Backdrop`) wrap `self + children` in exact attachment order.
  - Conditional modifiers mount/unmount at **anchor slots** in-place — no modifier diffing.

### 2. Effect DAG: Static-by-Default Topology + Explicit Dynamic Params (WUC Pattern -> Skia Graphite)
*(Full breakdown + code examples in [effect-graph-survey.md](file:///home/ongsalt/Programming/abelia/docs/effect-graph-survey.md).)*
- Keep `EffectGraph` **context-agnostic** with an implicit primary input (`input`, matching Skia's `SkImageFilter`) — the *attachment site* decides whether `input` reads node content (`.effect(g)`) or captured backdrop (`.backdrop(g, ...)`).
- Keep parameters **static by default** (plain literals constant-fold into SkSL and lock down static filter/padding bounds); declare dynamic params explicitly (`scene.param(...)` or typed `Params` struct + `KeyPath`).
- Back all animatable slots with a **closed `AnimValue` enum** (`float`, `vec2`, `vec4`, `color`, `transform`) + phantom-typed handle IDs — zero generics/existentials on the render thread.
- Fuse pure color/warp nodes into single `SkColorFilter`/`SkShader` passes (CoreImage / Qt `MultiEffect` lesson) and reserve `SkImageFilter` offscreen passes for multi-tap/blur barriers.

### 3. Backdrop Effects & Isolation (CoreAnimation + Flutter + Rosen Pattern)
- Combine **Flutter's `BackdropKey`** / **CoreAnimation's `groupName`** / **Rosen's `USE_EFFECT`** (shared capture pass across sibling glass surfaces) with **Compose's `CompositingStrategy`** (`auto` / `offscreen` / `modulateAlpha`) and explicit backdrop isolation boundaries.
- Lowering to Skia Graphite maps directly to `SkCanvas::SaveLayerRec` (`fBackdrop` + `fBackdropTileMode`).

### 4. Transactions, Render Mirror & Animations (Rosen + CoreAnimation Pattern)
- **UI thread:** Owns lightweight proxy handles (`SceneNode`, `ModifierHandle`, `Slot<T>`). Mutations coalesce into the active `Transaction` (no reactivity imports).
- **Commit boundary:** `Transaction.commit()` emits an immutable `Sendable` `Commit` (flat command buffer: create/destroy node, mount/unmount modifier at anchor with optional exit `AnimationSpec`, update property with `AnimationSpec`, update `Picture` content).
- **Render side:** Owns the mirror `RenderNode` tree, evaluates `AnimationSpec`s (decomposed transforms + perceptual color interpolation; spring velocity preservation & additive blending for collisions), manages render-only **ghost/linger** nodes on unmount, computes forward `visualBounds` + reverse `inputBounds`/ROI for damage/culling, and records into `SKGraphiteRecorder`.

---

## 4. Sketch of Abelia's Scenegraph Public API

```swift
// Pure imperative, backend-agnostic (zero Skia or Signal types in public API)
let scene = Scene()
let card = scene.createNode()

// Unified animatable slot (closed AnimValue enum internally; static literals stay folded in SkSL)
let blurRadius = scene.param(Float(12.0))

// Frozen, context-agnostic Effect DAG — closure only returns the output node
let glass = EffectGraph { e, input in
    let disp = e.displace(input, map: noiseMap, scale: 8)   // static literal (folded)
    let blur = e.blur(disp, radius: blurRadius)              // dynamic param
    return e.chromaticAberration(blur, offset: 2)            // static literal (folded)
}

// Order-sensitive retained modifier handles (anchored, no modifier diffing).
// Attachment site decides whether `glass`'s `input` reads content or backdrop.
let transform = card.appendModifier(.transform(.identity))
let clip      = card.appendModifier(.clipRoundedRect(rrect))
let backdrop  = card.appendModifier(.backdrop(glass, group: sharedGroup, edge: .mirror))
let opacity   = card.appendModifier(.opacity(1.0))

// Atomic transaction -> immutable Sendable Commit
let commit: SceneCommit = scene.transaction { tx in
    tx.set(transform, .translate(x: 0, y: 120), animation: .spring(response: 0.35, damping: 0.8))
    tx.set(blurRadius, 24.0, animation: .easeOut(duration: 0.25))
    tx.unmount(oldBadge, exitAnimation: .fadeOut(duration: 0.2)) // render-only ghost
}
```
