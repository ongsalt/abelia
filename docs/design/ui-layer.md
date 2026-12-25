# UI Layer Design Notes (Implications from Scenegraph)

*Under construction.* This file records only the constraints and contracts that follow directly from [scenegraph.md](scenegraph.md); Widget tree, Behavior controllers, and DSL syntax are not finalized yet.

---

## Implications from `AbeliaScene`

- **Public-API-only boundary:** The Widget tree (`LayoutNode`) drives `AbeliaScene` strictly through its public API — no private SPI between Widget and Scenegraph.
- **Ownership (`LayoutNode` <-> `SceneNode`):**
  - Roughly 1:1 `LayoutNode` per `SceneNode`. `SceneNode` holds no UI-side child array; `LayoutNode` owns the child tree and calls `append` / `insert(_:before:)` / `removeFromParent()`.
  - Because `Scene` does not mirror property state, Signals and Widgets own model values and equality/no-op filtering.
- **Control-flow unmount & exit ghosts:**
  - When `Show` / `Switch` / `ForEach` unmounts a branch inside an active animation scope, it writes the exit modifier targets (e.g. `Opacity(0)`, `Offset(...)`), calls `removeFromParent()`, and immediately disposes the branch's `OwnerScope`, Signals, and `LayoutNode`s. `SceneRenderer` owns the non-interactive exit ghost until settled — no completion callback is needed for unmount cleanup.
- **Modifier mounting (no modifier diffing):**
  - Static modifiers (`Clip`, `BoxShadow`, `Fill`, `Stroke`, etc.) mount once via `append` / `appendOverlay`; reactive updates mutate retained `Modifier<M>` handles in-place.
  - Conditional modifiers map to `OptionalModifier<M>` slots (or `insert(..., before:)` / `detach()` for dynamic chains) instead of per-frame modifier diffing.
  - Box chrome (`Fill`, `Stroke`, `BoxShadow`) — including `Image` and `ExternalTexture` via `Brush` — should use Scenegraph inline emitters rather than `DisplayList` so render-thread `size` animations don't clip/stretch borders or require UI-thread re-recording.
- **Layout animations (`withAnimation` flush-on-entry/exit):**
  - `withAnimation(spec, onComplete:)` / `withoutAnimation` live in the UI layer and wrap `scene.animate` / `scene.withoutAnimation` with **flush-on-entry/exit**: flush dirty signals + layout on entry under the enclosing spec (O(1) when clean), execute body, flush on exit under the new spec.
  - Newly mounted `SceneNode`s snap on their first `position`/`size` write; enter animations work by attaching initial modifier state and mutating to target under the active animation scope.
- **Interactive motion & hit-testing on UI thread:**
  - Hit-testing is model-space on the UI thread (no presentation readback from `SceneRenderer`).
  - **Anything interactive MUST run on the UI thread** (gestures, scroll, drag, swipe-to-dismiss, draggable sheets whose settle spring can be grabbed mid-flight), ticking on main and writing snapped values to `Scene`.
  - Scroll views must translate content via an `Offset` modifier rather than mutating child `position`s so scrolling never triggers layout animations.
- **Host frame & completion wiring:**
  - The UI/window host calls `scene.commit(sync:)` on frame/resize boundaries and calls `scene.drainCompletions()` when woken by `Compositor`, keeping user `onComplete` closures non-`Sendable` on the UI thread.
