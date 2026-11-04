public struct Weak<T: AnyObject> {
    public weak var value: T?

    public init(_ value: T? = nil) {
        self.value = value
    }
}
