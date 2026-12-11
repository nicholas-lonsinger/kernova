#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

/// How the far side's offer is published on this side's clipboard, decided from its metadata alone — no byte of it has
/// crossed — before the platform's clipboard is called: which representations it publishes, and under which flavor
/// each.
public enum ClipboardPromisePolicy {
    /// The publication of the far side's offer `offer` of `items`, marked `concealed` and pulled through `puller`, as
    /// `vocabulary` names its flavors; nil when it holds nothing this clipboard carries.
    ///
    /// Each item is published as each type of its representations `vocabulary` names, served by the first that has it,
    /// and, where the clipboard carries files, as its first FILE, FOLDER or FILE_OR_FOLDER; an item with none of
    /// either is left out, and on a clipboard of one item every item after the first left in.
    public static func publication(
        of items: [OfferedItem], offer: Data, concealed: Bool, puller: any ClipboardItemPulling,
        vocabulary: any ClipboardTypeVocabulary
    ) -> ClipboardPublication? {
        let carried = items.indices.compactMap { index -> ClipboardPublication.Item? in
            let flavors = flavors(of: items[index], servingFiles: vocabulary.carriesFiles, vocabulary)
            guard !flavors.isEmpty else { return nil }
            return ClipboardPublication.Item(index: index, offered: items[index], flavors: flavors)
        }
        let published = vocabulary.carriesSeveralItems ? carried : Array(carried.prefix(1))
        guard !published.isEmpty else { return nil }
        return ClipboardPublication(offer: offer, concealed: concealed, items: published, puller: puller)
    }

    /// The flavors `item` is published as, in its order: each type `vocabulary` names among its INLINE representations,
    /// served by the first of that type, and — when `servingFiles` — its first FILE, FOLDER or FILE_OR_FOLDER.
    private static func flavors(
        of item: OfferedItem, servingFiles: Bool, _ vocabulary: any ClipboardTypeVocabulary
    ) -> [ClipboardPublication.Flavor] {
        var flavors: [ClipboardPublication.Flavor] = []
        var names: Set<String> = []
        var servesFile = !servingFiles
        for (index, representation) in item.representations.enumerated() {
            switch representation.storage {
            case .inline:
                guard let name = vocabulary.inlineName(for: representation.type), names.insert(name).inserted else {
                    continue
                }
                flavors.append(.inline(name: name, representation: index))
            case .file, .folder, .fileOrFolder:
                guard !servesFile else { continue }
                servesFile = true
                flavors.append(.file(representation: index))
            case .unspecified, .UNRECOGNIZED:
                continue
            }
        }
        return flavors
    }
}

/// What publishing the far side's offer did to this side's clipboard.
public enum ClipboardOfferPublishOutcome: Equatable, Sendable {
    /// The offer holds nothing the clipboard carries: the clipboard is untouched.
    case nothingToWrite
    /// The clipboard holds what of the offer it carries: of every item, or on a clipboard of one item of the first it
    /// carries anything of.
    case written
    /// The clipboard refused the publication: nothing of the offer was placed, and what it held is gone.
    case writeFailed
}
#endif
