#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

/// What a clipboard holding offers: the one place each fact a read of a platform clipboard reported becomes a
/// representation on the wire.
public enum ClipboardOfferComposer {
    /// What a holding comes to.
    public enum Outcome {
        /// It holds nothing at all.
        case empty
        /// Its marks suppress an offer (``ClipboardMarks/suppressesOffer``).
        case suppressed
        /// The offer.
        case offer(ClipboardLocalOffer)
        /// It holds items, none of them offerable.
        case nothingOfferable
    }

    /// What a copy offers. Each file or folder a held item names is an item of its own, its FILE, FOLDER or
    /// FILE_OR_FOLDER as its description says; the held item's flavors go INLINE beside its first, or are the item
    /// alone when it names none. A relayed item is offered as it was published.
    @MainActor
    public static func copy(of holding: ClipboardHolding, vocabulary: any ClipboardTypeVocabulary) -> Outcome {
        compose(holding) { held in
            switch held {
            case .relayed(let representations):
                return [Composed(representations.map(\.representation), routes: representations.map(\.route))]
            case .copied(let flavors, let files):
                guard !files.isEmpty else { return [Composed(inline: flavors)] }
                return files.enumerated().map { index, file in
                    var composed = Composed(file, vocabulary: vocabulary)
                    if index == 0 { composed.append(inline: flavors) }
                    return composed
                }
            }
        }
    }

    /// What a drop offers: each file a held item names is an item of its FILE or FOLDER alone.
    @MainActor
    public static func drop(of holding: ClipboardHolding, vocabulary: any ClipboardTypeVocabulary) -> Outcome {
        compose(holding) { held in
            guard case .copied(_, let files) = held else { return [] }
            return files.map { Composed($0, vocabulary: vocabulary) }
        }
    }

    /// The representations of one offered item, and the route serving each.
    private struct Composed {
        var representations: [Representation] = []
        var routes: [ClipboardRoute] = []

        init(_ representations: [Representation], routes: [ClipboardRoute]) {
            self.representations = representations
            self.routes = routes
        }

        init(inline flavors: [ClipboardHeldFlavor]) {
            append(inline: flavors)
        }

        /// `file`: a FILE or FOLDER as its known kind says, named as `vocabulary` names an unnamed one, or a
        /// FILE_OR_FOLDER of a file told only when served.
        init(_ file: ClipboardHeldFile, vocabulary: any ClipboardTypeVocabulary) {
            switch file.description {
            case .known(let name, let type, let kind):
                let storage: Representation.Storage
                switch kind {
                case .file: storage = .file
                case .folder: storage = .folder
                }
                append(
                    .named(type, storage, size: kind.bytes, name: name, promised: file.promised, vocabulary),
                    route: file.route)
            case .toldWhenServed:
                var representation = Representation()
                representation.storage = .fileOrFolder
                representation.promised = file.promised
                append(representation, route: file.route)
            }
        }

        mutating func append(_ representation: Representation, route: ClipboardRoute) {
            representations.append(representation)
            routes.append(route)
        }

        /// `flavors`, INLINE, their sizes unknown.
        mutating func append(inline flavors: [ClipboardHeldFlavor]) {
            for flavor in flavors { append(.inline(flavor.type, size: 0), route: flavor.route) }
        }
    }

    /// `holding`'s offer, each held item composed by `items` into the items it offers, any of no representation left
    /// out.
    @MainActor
    private static func compose(_ holding: ClipboardHolding, _ items: (ClipboardHeldItem) -> [Composed]) -> Outcome {
        guard holding.glance.mayOfferSomething else { return holding.glance.isEmpty ? .empty : .suppressed }
        var offered: [OfferedItem] = []
        var routes: [[ClipboardRoute]] = []
        for held in holding.items {
            for composed in items(held) where !composed.representations.isEmpty {
                var item = OfferedItem()
                item.representations = composed.representations
                offered.append(item)
                routes.append(composed.routes)
            }
        }
        guard !offered.isEmpty else { return .nothingOfferable }
        return .offer(
            ClipboardLocalOffer(
                items: offered, routes: routes, concealed: holding.glance.marks.concealed, source: holding.source))
    }
}

/// One offer of this side's, composed from what its platform clipboard held: the items it sends, metadata only, and
/// where each representation's bytes come from when the far side pulls it.
@MainActor
public final class ClipboardLocalOffer {
    /// The items, in the order they are offered.
    public let items: [OfferedItem]
    /// The content is confidential.
    public let concealed: Bool
    /// What it was composed from, which serves it.
    public let source: any ClipboardHoldingSource
    private let routes: [[ClipboardRoute]]

    init(items: [OfferedItem], routes: [[ClipboardRoute]], concealed: Bool, source: any ClipboardHoldingSource) {
        self.items = items
        self.routes = routes
        self.concealed = concealed
        self.source = source
    }

    /// Serves representation `representation` of item `item` for a pull that takes no more than `byteCeiling` bytes,
    /// reading its bytes now (``ClipboardHoldingSource/serve(_:byteCeiling:)``).
    public func serve(
        item: Int, representation: Int, byteCeiling: UInt64
    ) async throws(ClipboardServeError) -> ClipboardServed {
        guard routes.indices.contains(item), routes[item].indices.contains(representation) else {
            throw .unavailable
        }
        return try await source.serve(routes[item][representation], byteCeiling: byteCeiling)
    }

    /// Runs `handler` once the clipboard the offer was read from moves on from it
    /// (``ClipboardHoldingSource/whenMovedOn(_:)``).
    public func whenMovedOn(_ handler: @escaping @MainActor () -> Void) {
        source.whenMovedOn(handler)
    }
}

extension ClipboardHeldFile.Kind {
    /// The bytes a pull reads, estimated for a folder.
    fileprivate var bytes: Int {
        switch self {
        case .file(let bytes), .folder(let bytes): bytes
        }
    }
}

extension Representation {
    /// An INLINE representation of `type`, of `size` bytes, 0 when unknown.
    fileprivate static func inline(_ type: TypeDescriptor, size: Int) -> Representation {
        var representation = Representation()
        representation.type = type
        representation.storage = .inline
        representation.sizeEstimate = UInt64(max(size, 0))
        return representation
    }

    /// A FILE or FOLDER representation of `type`, of `size` bytes, named `name` when that is one path component
    /// (``PathComponent/isValid(_:)``), and otherwise `Untitled` with the extension `vocabulary` gives `type`.
    fileprivate static func named(
        _ type: TypeDescriptor, _ storage: Storage, size: Int, name: String, promised: Bool,
        _ vocabulary: any ClipboardTypeVocabulary
    ) -> Representation {
        var representation = inline(type, size: size)
        representation.storage = storage
        let named = Data(name.utf8)
        representation.name =
            PathComponent.isValid(named)
            ? named : Data((vocabulary.filenameExtension(for: type).map { "Untitled.\($0)" } ?? "Untitled").utf8)
        representation.promised = promised
        return representation
    }
}
#endif
