# Effect / Filter Graph API Survey

Survey of 2D image & shader effect DAG APIs (Direct2D, Win2D/WUC, Core Image, Skia, SwiftUI, GEGL, SVG) to inform Abelia's `EffectGraph` IR and its lowering to **Skia Graphite** (`SkImageFilter` + `SkRuntimeEffect` / SkSL).

---

## 1. Comparison Matrix

| System | Graph Model | Static vs Dynamic Params | Pass Fusion | Bounds / ROI Contract | Custom Shaders |
|---|---|---|---|---|---|
| **Direct2D (`ID2D1Effect` / `ID2D1TransformGraph`)** | Retained mutable COM node graph (`SetInputEffect`) | Mutable property slots (`SetValue`), graph recompiles internally when topology changes | Built-in transform graph merges compatible pixel transforms | Formal 3-way mapping on `ID2D1Transform`: **forward** (`MapInputRectsToOutputRect`), **reverse** (`MapOutputRectToInputRects`), **dirty** (`MapInvalidRect`) | HLSL pixel/compute shaders via `ID2D1DrawTransform` / `ID2D1ComputeTransform` |
| **Win2D + WUC (`IGraphicsEffect` -> `CompositionEffectFactory`)** | Declarative blueprint -> compiled factory -> lightweight `EffectBrush` instances | **Explicit opt-in** (`animatableProperties: [...]` at compile time); everything else is static | D2D/DWM optimizes compiled factory graph | Inherited from Direct2D | Limited (Win2D built-ins + D2D custom effects) |
| **Apple Core Image (`CIImage` / `CIFilter`)** | **Lazy immutable functional DAG** (`CIImage` is a recipe, not pixels) | Immutable values per graph build (cheap recipe rebuild + cached compiled Metal kernels) | **Aggressive automatic fusion**: chains `CIColorKernel` + `CIWarpKernel` + affine transforms into a **single Metal shader** | `extent` (forward DOD, can be infinite) + `ROICallback(index, destRect) -> srcRect` (reverse ROI) | 3-tier Metal kernels: `CIColorKernel`, `CIWarpKernel`, general `CIKernel` |
| **Skia (`SkImageFilter` / `SkShader` / `SkColorFilter`)** | Immutable functional DAG (`nullptr` = implicit dynamic input) | Immutable per-frame wrapper; compiled `SkRuntimeEffect` (SkSL) is cached & reused | **`SkShader` / `SkColorFilter` fuse into 1 fragment pass**; `SkImageFilter` allocates offscreen surfaces per multi-tap stage | `filterBounds(kForward / kReverse)`; custom `SkImageFilters::RuntimeShader` takes explicit `sampleRadius` | SkSL (`SkRuntimeEffect`: shader, color filter, blender) |
| **SwiftUI Shader Effects** | Attached modifier chain on views (`colorEffect` / `distortionEffect` / `layerEffect`) | Explicit uniform values per render | 3-tier separation tells Metal when to fuse vs allocate offscreen layer | `maxSampleOffset: CGSize` on `distortionEffect` & `layerEffect` (0px on `colorEffect`) | Metal Stitchable functions (3 strict signatures) |
| **GEGL (`GeglNode`)** | Retained mutable port graph (`connect(a, "output", b, "input")`) | Mutable node properties with dirty invalidation | Point operations (`GeglOperationPointFilter`) fuse / tile-stream | `get_bounding_box` (forward), `get_required_for_output` (reverse ROI), `get_invalidated_by_change` (dirty) | Custom `GeglOperation` subclasses |
| **SVG / CSS `<filter>`** | Declarative DAG with named intermediate buffers (`in`, `in2`, `result`) | Static attributes / CSS custom properties | Implementation-defined (Chromium/Skia lowers to `SkImageFilter`) | Explicit filter region (`x, y, width, height`) + primitive subregions | None (fixed primitives only) |

---

## 2. System-by-System Examples & Tradeoffs

### 2.1 Direct2D (`ID2D1Effect` / `ID2D1TransformGraph`)

```cpp
// Consumer API: retained mutable COM nodes wired by input slot index
ComPtr<ID2D1Effect> displace, blur, tint;
dc->CreateEffect(CLSID_D2D1DisplacementMap, &displace);
displace->SetInput(0, sourceBitmap);
displace->SetInput(1, noiseBitmap);
displace->SetValue(D2D1_DISPLACEMENTMAP_PROP_SCALE, 8.0f);

dc->CreateEffect(CLSID_D2D1GaussianBlur, &blur);
blur->SetInputEffect(0, displace.Get());
blur->SetValue(D2D1_GAUSSIANBLUR_PROP_STANDARD_DEVIATION, 12.0f);
blur->SetValue(D2D1_GAUSSIANBLUR_PROP_BORDER_MODE, D2D1_BORDER_MODE_HARD);

dc->DrawImage(blur.Get());
```
```cpp
// Custom effect authoring (ID2D1DrawTransform): the gold-standard 3-way bounds contract
HRESULT MapInputRectsToOutputRect(const D2D1_RECT_L* inRects, const D2D1_RECT_L* opaqueSubRects,
                                  UINT32 count, D2D1_RECT_L* outRect, D2D1_RECT_L* outOpaque) override {
    *outRect = InflateRect(inRects[0], pad_); // Forward DOD
    return S_OK;
}
HRESULT MapOutputRectToInputRects(const D2D1_RECT_L* outRect, D2D1_RECT_L* inRects, UINT32 count) const override {
    inRects[0] = InflateRect(*outRect, pad_); // Reverse ROI (pure/const!)
    return S_OK;
}
HRESULT MapInvalidRect(UINT32 inputIndex, D2D1_RECT_L invalidInput, D2D1_RECT_L* invalidOutput) const override {
    *invalidOutput = InflateRect(invalidInput, pad_); // Dirty propagation
    return S_OK;
}
```

- **Good:**
  - **Best formal geometry contract in existence:** Separating forward DOD, reverse ROI (explicitly `const`/pure), and dirty-rect invalidation (`MapInvalidRect`) handles tiling, culling, edge padding, and partial redraws cleanly.
  - **Retained mutable nodes:** Changing `STANDARD_DEVIATION` via `SetValue` doesn't rebuild the graph topology.
  - **Supports compute transforms** (`ID2D1ComputeTransform`) alongside pixel shaders inside `ID2D1TransformGraph`.
- **Bad:**
  - **Heavy COM ceremony:** Writing a custom effect requires XML metadata registration (`ID2D1Factory1::RegisterEffectFromString`), GUIDs, property binding tables, and `ID2D1EffectImpl` + `ID2D1DrawTransform` boilerplate.
  - **Untyped numeric input slots & property enums:** `SetInput(0, ...)`, `SetInput(1, ...)` and `SetValue(propEnum, ...)` are weakly typed and easy to miswire.

---

### 2.2 Win2D + Windows.UI.Composition (`EffectFactory` -> `EffectBrush`)

```csharp
// 1. Declarative blueprint (Win2D IGraphicsEffect DAG)
var blur = new GaussianBlurEffect {
    Name = "Blur",
    BlurAmount = 12f,
    BorderMode = EffectBorderMode.Hard,
    Source = new CompositionEffectSourceParameter("backdrop")
};
var tint = new ColorSourceEffect { Color = Color.FromArgb(40, 255, 255, 255) };
var composite = new BlendEffect {
    Mode = BlendEffectMode.Screen,
    Background = blur,
    Foreground = tint
};

// 2. Compile once — explicitly opt in animatable property paths; all others stay static
var factory = compositor.CreateEffectFactory(composite, new[] { "Blur.BlurAmount" });

// 3. Instantiate cheap brushes bound to real sources + compositor animations
var brush = factory.CreateBrush();
brush.SetSourceParameter("backdrop", compositor.CreateBackdropBrush());
brush.Properties.InsertScalar("Blur.BlurAmount", 24f);
```

- **Good:**
  - **Clean Blueprint -> Compiled Factory -> Instance split:** One compiled `EffectFactory` can stamp out hundreds of lightweight `EffectBrush` instances with independent parameter values.
  - **Explicit static vs dynamic parameters:** Anything not listed in `animatableProperties` is known static at compile time (enables constant folding and pass specialization).
  - **Decoupled sources (`CompositionEffectSourceParameter`):** Same compiled effect graph can bind to a backdrop brush, image surface, or flattened `LayerVisual`.
- **Bad:**
  - **Stringly-typed names everywhere:** `"Blur.BlurAmount"` and `"backdrop"` have zero compile-time checking.
  - **Closed shader ecosystem:** Easy to compose Win2D built-ins, painful to plug in arbitrary custom pixel shaders compared to SkSL/Metal.

---

### 2.3 Apple Core Image (`CIImage` / `CIFilter` / `CIKernel`)

```swift
// CIImage is a lazy immutable DAG node (recipe), NOT rasterized pixels.
// Core Image automatically fuses Color + Warp kernels into a single Metal shader pass.
let source: CIImage = inputImage

// Infinite edge clamping prevents transparent dark fringes during blur/displacement
let blurred = source
    .clampedToExtent()
    .applyingGaussianBlur(sigma: 12.0)
    .cropped(to: source.extent)

// Custom Metal kernels (compiled MSL via functionName:fromMetalLibraryData:; CIKL `init(source:)` is deprecated):
//   1. CIColorKernel  -> pixel -> pixel (0px ROI, always fuses)
//   2. CIWarpKernel   -> destCoord -> srcCoord (bounded ROI, fuses with color & other warps!)
//   3. CIKernel       -> arbitrary multi-tap sampler (forces intermediate pass)
let warpKernel = try CIWarpKernel(functionName: "customWarp", fromMetalLibraryData: metallibData)
let warped = warpKernel.apply(
    extent: blurred.extent,
    roiCallback: { _, destRect in destRect.insetBy(dx: -8, dy: -8) },
    image: blurred,
    arguments: [Float(8.0)]
)!
```

- **Good:**
  - **Automatic kernel concatenation/fusion:** Chaining `CIColorKernel` + `CIWarpKernel` + affine transforms compiles into **one fused Metal shader** with zero intermediate offscreen textures.
  - **Infinite extents (`clampedToExtent()`):** Solid colors, procedural noise, and clamped edges cleanly model infinite domains without awkward manual padding math.
  - **Clean functional composition:** No manual node IDs, mutable wiring, or lifecycle bookkeeping.
- **Bad:**
  - **Rebuilds the graph every animated frame:** Because `CIImage` is immutable, animating a uniform creates new `CIImage` recipes every frame (works because kernels are cached, but has no built-in render-thread animation slots).
  - **Opaque fusion heuristics:** Hard to tell at authoring time when a filter silently breaks fusion and allocates a hidden intermediate render target.

---

### 2.4 Skia (`SkImageFilter` + `SkShader` + `SkColorFilter` + `SkRuntimeEffect`)
*(Verified against local Skia Graphite headers: `SkImageFilters.h` and `SkCanvas.h`.)*

```cpp
// Compiled once & cached (precompile via Graphite PrecompileContext)
const char* kChromaticSksl = R"(
    uniform shader input;
    uniform float offset;
    half4 main(float2 p) {
        half r = input.eval(p + float2(offset, 0)).r;
        half g = input.eval(p).g;
        half b = input.eval(p - float2(offset, 0)).b;
        half a = input.eval(p).a;
        return half4(r, g, b, a);
    }
)";
auto [effect, err] = SkRuntimeEffect::MakeForShader(SkString(kChromaticSksl));

// nullptr input = implicit source (layer content OR SaveLayerRec::fBackdrop!)
sk_sp<SkImageFilter> blur = SkImageFilters::Blur(
    12.0f, 12.0f, SkTileMode::kMirror, /*input=*/nullptr
);

// Custom SkSL node in the ImageFilter DAG:
// - `sampleRadius` declares max |dx|,|dy| for reverse ROI padding
// - `restrictOutputToInputBounds = true` avoids unbounded output so downstream non-decal blurs stay bounded
SkRuntimeShaderBuilder builder(effect);
builder.uniform("offset") = 2.0f;
sk_sp<SkImageFilter> ca = SkImageFilters::RuntimeShader(
    builder, /*sampleRadius=*/2.0f, "input", blur, /*restrictOutputToInputBounds=*/true
);

// Applied either to content (paint.setImageFilter(ca)) or backdrop:
SkCanvas::SaveLayerRec rec(
    /*bounds=*/nullptr, /*paint=*/nullptr, ca.get(),
    SkTileMode::kMirror, /*colorSpace=*/nullptr, /*saveLayerFlags=*/0
);
canvas->saveLayer(rec);
```

- **Good:**
  - **Context-agnostic implicit input (`nullptr`):** The exact same `SkImageFilter` DAG works identically on layer content (`paint.setImageFilter`) and backdrop (`SaveLayerRec::fBackdrop` + `fBackdropTileMode`).
  - **SkSL works on BOTH GPU (Graphite) and CPU (SkRP):** Gives deterministic headless golden-image tests for free.
  - **Clear `SkShader` vs `SkImageFilter` perf boundary:** Chaining `SkShader`/`SkColorFilter` children inside one runtime shader fuses into **1 pass / 0 offscreen textures**, while `SkImageFilter` explicitly marks offscreen multi-tap boundaries.
- **Bad:**
  - **Manual `sampleRadius` & unbounded output traps:** Skia cannot infer UV sample offsets from SkSL; by default `RuntimeShader` output is **unbounded** unless `restrictOutputToInputBounds = true` is passed (and `sampleRadius` is a single symmetric scalar, not an asymmetric rect mapper).
  - **Fragment-only SkSL:** No compute shaders or persistent simulation buffers inside `SkImageFilter` (fluid sims need external ping-pong `SkSurface` snapshots; particles need `drawAtlas`/`SkMesh`).
  - **Immutable per-frame filter objects:** No built-in animated uniform slots — the scenegraph above Skia must cache `SkRuntimeEffect` and re-wrap `SkRuntimeShaderBuilder` on uniform changes.

---

### 2.5 SwiftUI Shader Effects (`colorEffect` / `distortionEffect` / `layerEffect`)

```metal
// 3 strict Metal Stitchable signatures enforce fusion & bounds at compile time:
[[ stitchable ]] half4 tint(float2 pos, half4 color, half amount);                           // Tier 1: Color (0px pad)
[[ stitchable ]] float2 wave(float2 pos, float time, float amp);                             // Tier 2: Warp (maxSampleOffset)
[[ stitchable ]] half4 chromatic(float2 pos, SwiftUI::Layer layer, float offset);            // Tier 3: Multi-tap Layer
```
```swift
card
    .colorEffect(ShaderLibrary.tint(.float(0.2)))                                            // fuses, 0 offscreen pass
    .distortionEffect(ShaderLibrary.wave(.float(t), .float(8)), maxSampleOffset: .init(width: 8, height: 8))
    .layerEffect(ShaderLibrary.chromatic(.float(2)), maxSampleOffset: .init(width: 2, height: 0))
```

- **Good:**
  - **Type-enforced 3-tier classification:** The shader signature itself tells the renderer whether it's pure per-pixel (`colorEffect`), coordinate warp (`distortionEffect`), or multi-tap sampling (`layerEffect`) — impossible to accidentally force an offscreen texture for simple color math.
  - **Minimal, readable bounds API:** `maxSampleOffset` is concise and mandatory whenever sampling can escape the current pixel.
- **Bad:**
  - **Linear chain only (not a DAG):** Can't branch and merge (`A -> B`, `A -> C`, `Blend(B, C)`), pass secondary noise/displacement textures cleanly as graph nodes, or share subgraphs.
  - **No backdrop target:** Only operates on the view's own layer, not backdrop pixels behind it.

---

### 2.6 GEGL (`GeglNode`)

```c
GeglNode *graph = gegl_node_new();
GeglNode *src   = gegl_node_new_child(graph, "operation", "gegl:buffer-source", "buffer", buf, NULL);
GeglNode *noise = gegl_node_new_child(graph, "operation", "gegl:simplex-noise", NULL);
GeglNode *disp  = gegl_node_new_child(graph, "operation", "gegl:displace", "amount-x", 8.0, NULL);
GeglNode *blur  = gegl_node_new_child(graph, "operation", "gegl:gaussian-blur", "std-dev-x", 12.0, NULL);

// Explicit named multi-input ports (`gegl_node_connect` replaced deprecated `gegl_node_connect_to`)
gegl_node_connect(src,   "output", disp, "input");
gegl_node_connect(noise, "output", disp, "aux");
gegl_node_connect(disp,  "output", blur, "input");

// Demand-driven tiled evaluation over only the requested ROI
gegl_node_blit(blur, 1.0, &roi, format, outPixels, GEGL_AUTO_ROWSTRIDE, GEGL_BLIT_DEFAULT);
```

- **Good:**
  - **Explicit named ports (`"input"`, `"aux"`, `"mask"`):** Cleanly expresses arbitrary branching/merging DAGs (much clearer than Direct2D's numbered slots `0`, `1`).
  - **Same formal 3-way bounds model as Direct2D:** `get_bounding_box`, `get_required_for_output`, `get_invalidated_by_change`, plus tile-level demand caching.
- **Bad:**
  - **Stringly-typed GObject varargs:** Operation names, port names, and property names are all unchecked strings.
  - **CPU/tile-centric design:** Geared toward multi-gigapixel photo editing (GIMP), heavy overhead for 120fps animated UI micro-effects.

---

### 2.7 SVG / CSS `<filter>`

```xml
<filter id="broken-glass" x="-10%" y="-10%" width="120%" height="120%">
  <feTurbulence type="fractalNoise" baseFrequency="0.02" numOctaves="3" result="noise"/>
  <feDisplacementMap in="SourceGraphic" in2="noise" scale="8"
                     xChannelSelector="R" yChannelSelector="G" result="warped"/>
  <feGaussianBlur in="warped" stdDeviation="12" result="blurred"/>
  <feComposite in="blurred" in2="SourceAlpha" operator="in"/>
</filter>
```

- **Good:**
  - **Declarative, concise multi-input DAG:** Built-in keywords (`SourceGraphic`, `SourceAlpha`) and named intermediate results (`result="warped"`) make branching/merging easy to read.
  - **Explicit filter region bounds:** Forces authors to think about filter expansion bounds (`x="-10%" width="120%"`).
- **Bad:**
  - **Fixed primitive set (no custom shaders):** Cannot express chromatic aberration, refraction, halftone, or custom SDF/contour shaders cleanly.
  - **String-wired intermediate buffers & brittle percentage regions:** Typos in `in`/`result` silently fail; hardcoded `%` filter regions clip badly on small or large elements.

---

## 3. Concrete Takeaways for Abelia's `EffectGraph`

1. **Frozen SSA closure builder + unified external/typed params (no tuple return, no string wiring):**
   ```swift
   let blurRadius = scene.param(Float(12.0)) // explicit dynamic slot (AnimValue)

   let glass = EffectGraph { e, input in
       let disp = e.warp(input, map: noiseMap, scale: 8)   // static literal -> constant-folded
       let blur = e.blur(disp, radius: blurRadius)         // multi-tap -> SkImageFilter pass
       return e.chromaticAberration(blur, offset: 2)       // static literal -> constant-folded
   }
   ```
   *(Or for reusable multi-instance blueprints: `EffectGraph(GlassParams.self) { e, input, p in ... }` + `tx.set(backdrop, \.radius, 24)` — WUC factory semantics without string paths.)*

2. **3-tier kernel classification (CoreImage / SwiftUI / Skia alignment):**
   - **Color** (0px padding: color matrix, threshold, tint, grain) -> fuses as `SkColorFilter` / child `SkShader`.
   - **Warp** (bounded `maxSampleOffset`: sin-y displacement, parabola warp, refraction UV remap) -> fuses with adjacent Color/Warp nodes when no multi-tap barrier sits between them.
   - **Sample / Multi-tap** (explicit `sampleRadius` or 3-way rect mapper: Gaussian/Kawase blur, motion blur, halftone, chromatic aberration, broken glass) -> emits an `SkImageFilter` offscreen pass with exact forward DOD, reverse ROI, and dirty-rect padding.

3. **Keep stateful/temporal effects outside pure `EffectGraph`:**
   - Pure `EffectGraph` = stateless functional image DAG (like Direct2D / CoreImage / `SkImageFilter`).
   - Stateful effects (Figma fluid sim ping-pong buffers, particle systems) feed into `EffectGraph` as explicit **texture/surface inputs** (`e.texture(simSurfaceId)`), matching Qt's `ShaderEffectSource`.
