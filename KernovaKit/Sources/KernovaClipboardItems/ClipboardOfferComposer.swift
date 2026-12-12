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
        /// The offer, and the name of each file the holding names that the offer leaves out, gone or unreadable.
        case offer(ClipboardLocalOffer, lost: [String])
        /// It holds items, none of them offerable; `lost` names each file they name that is gone or unreadable.
        case nothingOfferable(lost: [String])
    }

    /// What a copy offers. Each file a held item names is an item of its own: its FILE or FOLDER under the name the
    /// copy gave it, and an image file's bytes INLINE beside it when they can be served as bytes
    /// (``ClipboardHeldFile/contents``). The held item's flavors go INLINE beside its first file — but the type that
    /// file's image bytes serve already — or are the item alone when it holds no file; each file it lost is counted
    /// lost either way. A relayed item is offered as it was published.
    @MainActor
    public static func copy(of holding: ClipboardHolding, vocabulary: any ClipboardTypeVocabulary) -> Outcome {
        compose(holding) { held in
            switch held {
            case .relayed(let representations):
                return [Composed(representations.map(\.representation), routes: representations.map(\.route))]
            case .copied(let flavors, let files, _):
                guard !files.isEmpty else { return [Composed(inline: flavors)] }
                return files.enumerated().map { index, file in
                    var composed = Composed(file, vocabulary: vocabulary)
                    let inlinedImage = file.isImage ? file.contents : nil
                    if let inlinedImage {
                        composed.append(.inline(file.type, size: file.kind.fileBytes), route: inlinedImage)
                    }
                    guard index == 0 else { return composed }
                    composed.append(inline: flavors.filter { inlinedImage == nil || $0.type != file.type })
                    return composed
                }
            }
        }
    }

    /// What a drop offers: each file a held item names is an item of its FILE or FOLDER alone.
    @MainActor
    public static func drop(of holding: ClipboardHolding, vocabulary: any ClipboardTypeVocabulary) -> Outcome {
        compose(holding) { held in
            guard case .copied(_, let files, _) = held else { return [] }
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

        /// `file`, FILE or FOLDER as its kind says, named as `vocabulary` names an unnamed one, with its entry's facts
        /// when they are known.
        init(_ file: ClipboardHeldFile, vocabulary: any ClipboardTypeVocabulary) {
            var representation = Representation.named(file.type, name: file.name, vocabulary)
            switch file.kind {
            case .file(let facts):
                representation.storage = .file
                representation.sizeEstimate = facts.size
                representation.facts = facts
            case .folder(let facts, let estimatedBytes):
                representation.storage = .folder
                representation.sizeEstimate = UInt64(max(estimatedBytes, 0))
                representation.facts = facts
            case .promised(let isFolder):
                representation.storage = isFolder ? .folder : .file
                representation.promised = true
            }
            append(representation, route: file.route)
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
        var lost: [String] = []
        for held in holding.items {
            if case .copied(_, _, let itemLost) = held { lost += itemLost }
            for composed in items(held) where !composed.representations.isEmpty {
                var item = OfferedItem()
                item.representations = composed.representations
                offered.append(item)
                routes.append(composed.routes)
            }
        }
        guard !offered.isEmpty else { return .nothingOfferable(lost: lost) }
        let offer = ClipboardLocalOffer(
            items: offered, routes: routes, concealed: holding.glance.marks.concealed, source: holding.source)
        return .offer(offer, lost: lost)
    }
}

/// One offer of this side's, composed from what its platform clipboard held: the items it sends, metadata only, and
/// where each representation's bytes come from when the far side pulls it.
@MainActor
public final class ClipboardLocalOffer {
    /// The items, in the order they are offered.
    public let items: [OfferedItem]
    /// The content is confidential.
    let concealed: Bool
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
    func whenMovedOn(_ handler: @escaping @MainActor () -> Void) {
        source.whenMovedOn(handler)
    }
}

extension ClipboardHeldFile.Kind {
    /// A file's bytes, as its read stated them; 0 for anything else.
    fileprivate var fileBytes: UInt64 {
        if case .file(let facts) = self { facts.size } else { 0 }
    }
}

extension Representation {
    /// An INLINE representation of `type`, of `size` bytes, 0 when unknown.
    fileprivate static func inline(_ type: TypeDescriptor, size: UInt64) -> Representation {
        var representation = Representation()
        representation.type = type
        representation.storage = .inline
        representation.sizeEstimate = size
        return representation
    }

    /// A representation of `type`, named by ``PathComponent/itemName(_:untitledExtension:)`` with the extension
    /// `vocabulary` gives `type`; its storage is its caller's to set.
    fileprivate static func named(_ type: TypeDescriptor, name: String, _ vocabulary: any ClipboardTypeVocabulary)
        -> Representation
    {
        var representation = Representation()
        representation.type = type
        representation.name = Data(
            PathComponent.itemName(name, untitledExtension: vocabulary.filenameExtension(for: type)).utf8)
        return representation
    }
}
#endif
