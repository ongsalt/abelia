// a tagged ObjectIdentifier
public struct ObjectID<T: AnyObject>: Hashable, Sendable {
    public let raw: ObjectIdentifier

    public init(_ object: T) {
        raw = ObjectIdentifier(object)
    }

    package init(raw: ObjectIdentifier) {
        self.raw = raw
    }
}
