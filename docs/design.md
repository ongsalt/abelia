# What i want
## Rendering capabilities
- shadow: sdf approximation, exact(wont do for now) 
- sdf with merging (like previous one)
- text -> harfbuzz gpu with atlas as fast path
- other path -> our custom renderer
- backdrop blur/glass -> shit ton of downscaling
- advanced blend mode -> probably rasterization_order_attachment_access/fragment_shader_interlock

### Renderer
handle backdrop effect, blend across layer, may be with main thread animation
- or just dont care about this at all

### Transition and animation
- Drawlist Interpolation
- custom drawlist item transition: interpolate position + cross fade + maybe interpolate clip (scaleToBounds, stretch, ...)
- spring
- main side transaction to read-modify-write certain transition
- main side value Animatable

### Implementation
- cram animation into `draw` + flag `isAnimatingDraw`, main only
    - but then its per node
- calayer style, renderthread maybe
- renderbox style, renderthread maybe

### Timing
- 2 mode: vsync, spam
- viewport resize event should come at most once per frame
    - so did everything else?
- we have `1000/fps` ms before latch
- so sample input once after every latch: input delay is then `1000ms/fps` 

### Event batching
- for `resize` ui process only first one then mark `didResize` and post a task flipping `didResize`
- thread must have dispatch queue or is `isolated`. 
- this live in the ui side not platform.
- TODO: for each type of continous event keyed by `(type, deviceId)`

## DSL
- signal
- if layouting is in signal graph then `SubcomposeLayout` and friends are trivial
- accesskit still work best with retained tree

# Milestone
- commit
- animation
- headless mode and with renderer: skia/custom
    - need to design intermediate representation
- partial redraw

- ui

- 3d transform

