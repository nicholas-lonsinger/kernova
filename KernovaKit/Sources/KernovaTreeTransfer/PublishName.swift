/// The name a received item publishes under: the receiver's choice, or the name the container's root entry
/// carries, which only a FILE_OR_FOLDER pull's does.
public enum PublishName: Equatable, Sendable {
    /// Exactly this name; the publish fails `EEXIST` when anything has it.
    case exactly([UInt8])
    /// This name, or when anything has it, the first free one `KeepBothName` counts up to.
    case keepingBoth([UInt8])
    /// Exactly the name the container's root entry carries; the publish fails `EEXIST` when anything has it.
    /// A root with no name fails `.container(.invalidName)`.
    case carriedByRoot

    /// The name asked for; nil for the root's own, which the container carries.
    public var base: [UInt8]? {
        switch self {
        case .exactly(let name), .keepingBoth(let name): name
        case .carriedByRoot: nil
        }
    }

    /// Whether a taken name moves to the next Keep Both name.
    public var keepsBoth: Bool {
        if case .keepingBoth = self { true } else { false }
    }
}
