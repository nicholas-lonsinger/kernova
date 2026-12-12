#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaTransferProgress
import KernovaWire

/// How the far side's offer is published on this side's clipboard, decided from its metadata alone — no byte of it has
/// crossed — before the platform's clipboard is called: which representations it publishes, under which flavor each,
/// and whether its files fit within the bytes its pulls may still land.
public enum ClipboardPromisePolicy {
    /// What publishing an offer comes to.
    public enum Plan {
        /// Its files are over the room, and nothing else is in it: nothing is published.
        case tooLarge
        /// It holds nothing this clipboard carries: nothing is published.
        case nothingToPublish
        /// `publication`, without `filesLeftOut` files that are over the room.
        case publish(ClipboardPublication, filesLeftOut: Int)
        /// `publication`, or nothing where the offer holds nothing else, without the offer's `count` files: this
        /// clipboard publishes none, for `absence`.
        case filesNotPublished(ClipboardPublication?, count: Int, ClipboardFilesAbsence)
    }

    /// How the far side's offer `offer` of `items`, marked `concealed` and pulled through `puller`, is published when
    /// its files may land at most `room` bytes, `vocabulary` naming its flavors.
    ///
    /// Each item is published as each type of its representations `vocabulary` names, served by the first that has it,
    /// and, where the clipboard publishes files, as its first FILE or FOLDER; an item with none of either is left out.
    /// On a clipboard of one item, the first item left in is published so, and each after it only as its file, since
    /// one list names every file of a copy. One paste is one operation against the consumer's deadline, so its files
    /// are measured together, each by its size estimate: a set over the room is left out whole rather than landing 2
    /// of 3 files, the sum saturating so an absurd total fails rather than wraps. Where its files are published on a
    /// clipboard that holds nothing beside files (``ClipboardTypeVocabulary/carriesBytesBesideFiles``), they are all
    /// that is.
    public static func plan(
        _ items: [OfferedItem], offer: Data, concealed: Bool, puller: any ClipboardItemPulling, room: Int,
        vocabulary: any ClipboardTypeVocabulary
    ) -> Plan {
        let carried = items.indices.compactMap { index in
            let flavors = flavors(of: items[index], servingFiles: vocabulary.filesAbsence == nil, vocabulary)
            return flavors.isEmpty ? nil : (index: index, flavors: flavors)
        }
        let whole =
            vocabulary.carriesSeveralItems
            ? carried
            : Array(carried.prefix(1))
                + carried.dropFirst().compactMap { index, flavors in
                    let files = flavors.filter(\.isFile)
                    return files.isEmpty ? nil : (index: index, flavors: files)
                }
        var files = 0
        var total: UInt64 = 0
        for (index, flavors) in whole {
            for case .file(let representation) in flavors {
                files += 1
                total = total.saturatingAdding(items[index].representations[representation].sizeEstimate)
            }
        }
        let fits = files == 0 || total <= UInt64(max(room, 0))
        let published =
            if !fits {
                whole.map { ($0.index, flavors(of: items[$0.index], servingFiles: false, vocabulary)) }
            } else if files > 0, !vocabulary.carriesBytesBesideFiles {
                whole.map { ($0.index, $0.flavors.filter(\.isFile)) }
            } else {
                whole
            }
        let publishedItems = published.compactMap { index, flavors in
            flavors.isEmpty ? nil : ClipboardPublication.Item(index: index, offered: items[index], flavors: flavors)
        }
        let publication = ClipboardPublication(
            offer: offer, concealed: concealed, items: publishedItems, puller: puller)
        if let absence = vocabulary.filesAbsence {
            let unpublished = items.filter { item in
                item.representations.contains { $0.storage == .file || $0.storage == .folder }
            }.count
            if unpublished > 0 {
                return .filesNotPublished(publishedItems.isEmpty ? nil : publication, count: unpublished, absence)
            }
        }
        guard !publishedItems.isEmpty else { return fits ? .nothingToPublish : .tooLarge }
        return .publish(publication, filesLeftOut: fits ? 0 : files)
    }

    /// The flavors `item` is published as, in its order: each type `vocabulary` names among its INLINE representations,
    /// served by the first of that type, and — when `servingFiles` — its first FILE or FOLDER.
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
            case .file, .folder:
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

extension ClipboardPublication.Flavor {
    fileprivate var isFile: Bool {
        if case .file = self { true } else { false }
    }
}

/// What publishing the far side's offer did to this side's clipboard.
public enum ClipboardOfferPublishOutcome: Equatable, Sendable {
    /// The offer holds nothing the clipboard carries: the clipboard is untouched.
    case nothingToWrite
    /// The offer is files alone, over the paste ceiling `limitBytes`: refused whole, the clipboard untouched.
    case tooLarge(limitBytes: Int)
    /// The clipboard holds what of the offer it carries: of every item, or on a clipboard of one item, of the first it
    /// carries anything of and the files of each item after it; on a clipboard that holds nothing beside files, only
    /// the files where the offer has any.
    case written
    /// The clipboard holds the offer without its `count` files: with them, the offer is over the paste ceiling
    /// `limitBytes`.
    case writtenWithoutFiles(count: Int, limitBytes: Int)
    /// The clipboard refused the publication: nothing of the offer was placed, and what it held is gone.
    case writeFailed
    /// The clipboard publishes no files, for `absence`: the offer's `count` files are left out, and what else it holds
    /// is `written`, or there is nothing else and the clipboard is untouched.
    case filesNotPublished(count: Int, ClipboardFilesAbsence, written: Bool)
}
#endif
