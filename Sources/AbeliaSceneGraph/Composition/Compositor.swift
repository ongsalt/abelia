public class Compositor {
    private var currentVisualId = VisualID(index: 0)
    func createVisual() -> Visual {
        let v = Visual(in: self, id: currentVisualId.mint())

        return v
    }

    func commit() {

    }
}

extension VisualID {
    fileprivate mutating func mint() -> Self {
        defer { index += 1 }
        return VisualID(index: index)
    }
}
