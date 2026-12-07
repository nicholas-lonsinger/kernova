#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaClipboardItems
import KernovaStaging
import KernovaWire

/// One side's platform clipboard as ``ClipboardEndPair`` drives it: the adapter the side's end runs over, and what the
/// side's user and its platform do there, each only when the test says.
@MainActor
public protocol PairedClipboard: AnyObject {
    /// A side's clipboard, anything it stages under `staging`, labelled `label`.
    init(label: String, staging: ProcessStagingRoot)

    /// The platform clipboard the side's end runs over.
    var clipboard: any PlatformClipboard { get }

    /// What the clipboard holds now.
    var holding: PairedClipboardHolding { get }

    /// The side's user copies the copy `name` names: one item of one flavor, whose bytes are the name's.
    func copy(_ name: String)

    /// The platform tells the clipboard's observers of what changed since it last did.
    func notifyChange()

    /// A consumer asks for the first flavor the clipboard's publication of the far side's offer carries: the bytes it
    /// got, or nil when nothing is published or the ask got nothing.
    func paste() async throws -> Data?

    /// The name of the copy whose one flavor is of `type`.
    static func copyName(of type: TypeDescriptor) -> String
}

/// What a paired clipboard holds, by the name each copy's one flavor carries.
public enum PairedClipboardHolding: Equatable, Sendable, CustomStringConvertible {
    case nothing
    /// A copy of this side's user's.
    case user(String)
    /// This end's publication of the far side's offer of a copy, promised.
    case write(String)
    /// Data this end left, promising nothing.
    case data

    public var description: String {
        switch self {
        case .nothing: "nothing"
        case .user(let name): "user copy \(name)"
        case .write(let name): "promised write of \(name)"
        case .data: "written data"
        }
    }
}

// periphery:ignore - used by the Linux-only test targets, which the dead-code scan does not build
/// A paired side over ``FakePlatformClipboard``, whose copies carry a MIME type naming them.
@MainActor
public final class FakePairedClipboard: PairedClipboard {
    /// The clipboard the side's end runs over.
    public let fake = FakePlatformClipboard()

    private static let typePrefix = "application/x-kernova-test-copy."

    /// A side's clipboard; it stages nothing.
    public init(label: String, staging: ProcessStagingRoot) {}

    public var clipboard: any PlatformClipboard { fake }

    public var holding: PairedClipboardHolding {
        switch fake.contents {
        case .held(let glance, let items):
            guard !glance.isEmpty else { return .nothing }
            let types = items.flatMap { item -> [TypeDescriptor] in
                guard case .copied(let flavors, _, _) = item else { return [] }
                return flavors.map(\.type)
            }
            return .user(types.map(Self.copyName).joined(separator: "+"))
        case .published(let publication):
            let types = publication.items.flatMap { item in
                item.flavors.map { item.offered.representations[$0.representation].type }
            }
            return .write(types.map(Self.copyName).joined(separator: "+"))
        }
    }

    public func copy(_ name: String) {
        var type = TypeDescriptor()
        type.mime = Self.typePrefix + name
        let bytes = Data(name.utf8)
        fake.hold(
            ClipboardGlance(isEmpty: false),
            items: [.copied(flavors: [ClipboardHeldFlavor(type: type, route: ClipboardRoute(0))], files: [], lost: [])]
        ) { route throws(ClipboardServeError) in
            guard route == ClipboardRoute(0) else { throw .unavailable }
            return ClipboardServed(.bytes(bytes))
        }
    }

    public func notifyChange() {
        fake.notifyChange()
    }

    public func paste() async throws -> Data? {
        guard case .bytes(let bytes)? = try await fake.ask(item: 0, flavor: 0) else { return nil }
        return bytes
    }

    public static func copyName(of type: TypeDescriptor) -> String {
        type.mime.hasPrefix(typePrefix) ? String(type.mime.dropFirst(typePrefix.count)) : type.mime
    }
}
#endif
