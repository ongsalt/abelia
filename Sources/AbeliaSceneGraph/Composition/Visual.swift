import AbeliaShared

public class Visual {
    init(in compositor: Compositor, id: VisualID) {

    }

    public var size: SIMD2<Float> = .zero
    public var position: SIMD2<Float> = .zero

    // TODO: implicit animation

    func startAnimation(on key: Any, spec: AnimationSpec) {

    }

    func stopAnimation(on key: Any) {

    }

    func stopAllAnimations() {

    }
}

// compositor have a copy of this
struct VisualData {
    public var size: SIMD2<Float> = .zero
    public var position: SIMD2<Float> = .zero
}

struct VisualID: Sendable, Hashable {
    var index: UInt32
}
