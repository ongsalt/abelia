# Scenegraph
- dedicated render thread
    - 2 mode: vsync, spam
- no transaction, explicit `commit()`
- no global `Transaction`
- implicit animation is api-thing. render thread dont do it. It decay to explicit `startAnimation`


# Timing
- viewport resize event should come at most once per frame
    - so did everything else?
- we have `1000/fps` ms before latch
- so sample input once after every latch: input delay is then `1000ms/fps` 

## Event batching
- for `resize` ui process only first one then mark `didResize` and post a task flipping `didResize`
- thread must have dispatch queue or is `isolated`. 
- this live in the ui side not platform.
- TODO: for each type of continous event keyed by `(type, deviceId)`


# Milestone
- commit
- animation
- headless mode and with renderer: skia/custom
    - need to design intermediate representation
- partial redraw

- ui

- 3d transform

