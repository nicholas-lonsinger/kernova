#if canImport(Darwin) || os(Linux)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaAgentCore
import KernovaFileTree
import KernovaStaging
import KernovaTreeTransfer
import KernovaWire

/// One clipboard end's hold on its platform's clipboard, in Kernova's terms: what the clipboard holds, read as facts;
/// the far side's offer, published lazily; its retraction; and its changes. Nothing Kernova decides about an offer is
/// decided here: an adapter reports and carries out.
@MainActor
public protocol PlatformClipboard: AnyObject {
    /// How this platform names the wire's types.
    var vocabulary: any ClipboardTypeVocabulary { get }
    /// What the clipboard holds now: it moves at every replacement, this adapter's own included, and whenever the
    /// clipboard comes to declare something it did not.
    var generation: ClipboardGeneration { get }
    /// Whether the clipboard still holds this adapter's latest write, a publication or a retraction, whether the
    /// platform took it or refused it: nothing has replaced it since. False before its first.
    var holdsOwnWrite: Bool { get }
    /// What the clipboard holds now at a glance, from what it names, fetching nothing: a read of it can find it holds
    /// nothing.
    var glance: ClipboardGlance { get }
    /// Hears each consumer's ask of this adapter's publication whose bytes the platform did not take, so the consumer
    /// got nothing.
    var onAskRefused: (@MainActor () -> Void)? { get set }

    /// Calls `changed` for as long as the observation is held: at least once after each move of ``generation``, and
    /// possibly when it did not move, so the observer tells a change by ``generation``. A call after a replacement
    /// comes once whatever the replacement ended — a publication, an offer's source
    /// (``ClipboardHoldingSource/whenMovedOn(_:)``) — has heard its end.
    func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation

    /// What the clipboard holds, as facts, fetching no flavor an offer of it carries as bytes.
    func read() async -> ClipboardReading

    /// Owns the clipboard with `publication`, each flavor pulled through its puller only when a consumer asks for it.
    /// `released` runs once, when the clipboard holds nothing of the publication any more: no flavor a consumer can
    /// still ask for, and nothing a consumer had that the platform kept, a reference to a landed file included. False
    /// when the platform refused it, which never runs `released`.
    func publish(_ publication: ClipboardPublication, released: @escaping @MainActor @Sendable () -> Void) -> Bool

    /// Withdraws `withdrawal`'s part of this adapter's standing publication of the far side's offer `token`; nil, and
    /// nothing changed, when no publication of it stands.
    func retract(servingOffer token: Data, withdrawing withdrawal: ClipboardWithdrawal) -> ClipboardRetraction?
}

/// Names one state of a platform clipboard: two are equal exactly while nothing has replaced what it holds and it
/// declares nothing it did not. The bytes of a type it declares may still be on their way: no platform reports when
/// they arrive.
public struct ClipboardGeneration: Hashable, Sendable {
    private let count: Int
    private let items: Int
    private let declared: [String]

    /// The generation the adapter counts as `count`, where its count alone names what the clipboard holds.
    public init(_ count: Int) {
        self.init(count, items: 0, declaring: [])
    }

    /// The generation of a clipboard whose replacements the platform counts as `count`, holding `items` items, the
    /// first declaring `declared`.
    public init(_ count: Int, items: Int, declaring declared: [String]) {
        self.count = count
        self.items = items
        self.declared = declared
    }
}

/// An observer's hold on a platform clipboard's changes: it observes until it is let go.
public protocol ClipboardObservation: AnyObject {}

/// How a platform names the wire's types, and what its clipboard holds.
public protocol ClipboardTypeVocabulary: Sendable {
    /// Why the far side's FILE and FOLDER representations are not published on this clipboard; nil where they are. A
    /// read reports the files a copy holds whatever this says.
    var filesAbsence: ClipboardFilesAbsence? { get }
    /// Whether a copy of files on this clipboard holds bytes beside them, as a Mac pasteboard item holds a file with
    /// its other flavors; where it holds only the files, an offer published with its files is published with nothing
    /// else.
    var carriesBytesBesideFiles: Bool { get }
    /// Whether the clipboard holds several items at once: where it holds one, an offer is published as its first item
    /// with anything the clipboard carries, and the files of the items after it.
    var carriesSeveralItems: Bool { get }
    /// This platform's name for `type` as a flavor carried as bytes; nil when it has none, or carries none of it as
    /// bytes — a mark, or a reference to a file.
    func inlineName(for type: TypeDescriptor) -> String?
    /// The filename extension this platform gives a file of `type`; nil when it gives none.
    func filenameExtension(for type: TypeDescriptor) -> String?
}

// MARK: - Reading

/// What a read of a platform clipboard found.
public enum ClipboardReading {
    /// This adapter's own publication of the far side's offer: the far side holds it already.
    case ownPublication
    /// What the clipboard holds.
    case holds(ClipboardHolding)
    /// The clipboard holds something whose holder did not give what the read asked it for: the X11 owner of the
    /// selection.
    case unanswered
}

/// What a platform clipboard holds, read as facts.
public struct ClipboardHolding {
    /// What it held at a glance when read.
    let glance: ClipboardGlance
    /// What each of its items holds; none unless its glance may offer something
    /// (``ClipboardGlance/mayOfferSomething``), when nothing more of it is read.
    let items: [ClipboardHeldItem]
    /// Serves what the items hold, while the clipboard holds what was read. It holds what serving them needs for as
    /// long as it lives: on the Mac, the grants of access to files the read took.
    let source: any ClipboardHoldingSource

    /// A holding of `items`, seen as `glance`, served by `source`.
    public init(glance: ClipboardGlance, items: [ClipboardHeldItem], source: any ClipboardHoldingSource) {
        self.glance = glance
        self.items = items
        self.source = source
    }
}

/// What a platform clipboard holds at a glance, told from what it names without fetching anything.
public struct ClipboardGlance: Equatable, Sendable {
    /// It holds nothing.
    public var isEmpty: Bool
    /// Its marks.
    public var marks: ClipboardMarks

    /// A glance as given.
    public init(isEmpty: Bool, marks: ClipboardMarks = ClipboardMarks()) {
        self.isEmpty = isEmpty
        self.marks = marks
    }

    /// Whether a read of what it saw may offer something: it holds something, and its marks don't suppress an offer
    /// (``ClipboardMarks/suppressesOffer``). A read that may offer something can still find nothing it can offer.
    public var mayOfferSomething: Bool { !isEmpty && !marks.suppressesOffer }
}

/// The marks a platform's clipboard convention puts on what it holds.
public struct ClipboardMarks: Equatable, Sendable {
    /// Confidential: a password manager's.
    public var concealed: Bool
    /// Put there to be restored or replaced within seconds.
    public var transient: Bool
    /// Put there with no copy by the user.
    public var autoGenerated: Bool

    /// Marks as given; none by default.
    public init(concealed: Bool = false, transient: Bool = false, autoGenerated: Bool = false) {
        self.concealed = concealed
        self.transient = transient
        self.autoGenerated = autoGenerated
    }

    /// Whether what they mark is offered at all: nothing transient or auto-generated is, since no deliberate copy put
    /// it there.
    var suppressesOffer: Bool { transient || autoGenerated }
}

/// What one item a platform clipboard holds can offer, as facts.
public enum ClipboardHeldItem: Sendable {
    /// What a copy put there: the flavors whose bytes cross as they are, in fidelity order, none of them a mark or a
    /// reference to a file; each file it names that this side can read; and the name of each it names that is gone or
    /// that this side cannot read.
    case copied(flavors: [ClipboardHeldFlavor], files: [ClipboardHeldFile], lost: [String])
    /// Representations another end of this process published there, offered as they are, promised.
    case relayed([ClipboardHeldRepresentation])
}

/// A flavor of a held item, whose bytes cross as they are.
public struct ClipboardHeldFlavor: Sendable {
    /// Its type.
    public let type: TypeDescriptor
    /// Where its bytes are served from.
    let route: ClipboardRoute

    /// A flavor of `type`, served by `route`.
    public init(type: TypeDescriptor, route: ClipboardRoute) {
        self.type = type
        self.route = route
    }
}

/// A file or folder a held item names.
public struct ClipboardHeldFile: Sendable {
    /// What it is, and what is known of it before it is pulled.
    public enum Kind: Sendable, Equatable {
        /// A file on this side's volume, its entry as it stands at the read: its size is the bytes a pull reads.
        case file(EntryFacts)
        /// A folder on this side's volume, its own entry as it stands at the read, and the bytes of the files in it
        /// estimated, every one counted.
        case folder(EntryFacts, estimatedBytes: Int)
        /// A file or folder produced only when pulled, nothing of it known until then.
        case promised(isFolder: Bool)
    }

    /// The name the copy gave it.
    let name: String
    /// Its type.
    let type: TypeDescriptor
    /// What it is, and what is known of it.
    let kind: Kind
    /// Whether its type is an image's.
    let isImage: Bool
    /// Where the file or folder is served from.
    let route: ClipboardRoute
    /// Where its bytes are served from as bytes; nil for a folder, or a file produced only when pulled.
    let contents: ClipboardRoute?

    /// A file or folder named `name`, of `type`, as `kind` says, served by `route`, its bytes by `contents`.
    public init(
        name: String, type: TypeDescriptor, kind: Kind, isImage: Bool, route: ClipboardRoute,
        contents: ClipboardRoute?
    ) {
        self.name = name
        self.type = type
        self.kind = kind
        self.isImage = isImage
        self.route = route
        self.contents = contents
    }
}

extension ClipboardHeldFile.Kind {
    /// What the entry `status` describes is, stated as a pull of it would declare it (``EntryFacts/init(_:)``): a
    /// folder's files' bytes estimated by `estimate`; nil for anything but a regular file or a directory.
    public static func onVolume(_ status: FileStatus, estimatingFolder estimate: () -> Int) -> Self? {
        switch status.kind {
        case .regular: .file(EntryFacts(status))
        case .directory: .folder(EntryFacts(status), estimatedBytes: estimate())
        default: nil
        }
    }
}

/// A representation another end of this process published, served from where that end pulls it.
public struct ClipboardHeldRepresentation: Sendable {
    let representation: Representation
    let route: ClipboardRoute

    /// `representation`, served by `route`.
    public init(_ representation: Representation, route: ClipboardRoute) {
        self.representation = representation
        self.route = route
    }
}

/// Where the bytes of one fact of a holding are served from, as the adapter that read it numbers them: handed back to
/// ``ClipboardHoldingSource/serve(_:byteCeiling:)`` as it came.
public struct ClipboardRoute: Hashable, Sendable {
    /// The number the adapter gave it.
    public let number: Int

    /// The route the adapter numbers `number`.
    public init(_ number: Int) {
        self.number = number
    }
}

/// What serves a holding's facts, and hears the clipboard move on from it.
@MainActor
public protocol ClipboardHoldingSource: AnyObject {
    /// Serves what `route` names, reading its bytes now, for a pull that takes no more than `byteCeiling` bytes: a
    /// source that reads its bytes piece by piece stops once they pass it (``ClipboardServeError/tooLarge(limitBytes:)``).
    func serve(_ route: ClipboardRoute, byteCeiling: UInt64) async throws(ClipboardServeError) -> ClipboardServed
    /// Runs `handler` once the clipboard no longer holds what was read: at the change that replaced it, before any
    /// observer of the clipboard hears that change, or at once when it already does not.
    func whenMovedOn(_ handler: @escaping @MainActor () -> Void)
}

// MARK: - Serving

/// What a pull of one offered representation is served from.
public enum ClipboardServedRepresentation: Equatable, Sendable {
    /// An INLINE representation's bytes.
    case bytes(Data)
    /// A regular file: a FILE representation's, or the one an INLINE representation's bytes are read from as the
    /// pull reads them. Its own name is not the item's: the offer carries that.
    case file(URL)
    /// A FOLDER representation's directory. Its own name is not the item's.
    case folder(URL)

    /// What is at `url` now, served as `storage` names it — a regular file for FILE or INLINE, a directory for
    /// FOLDER: ``ClipboardServeError/unavailable`` when nothing is there, ``ClipboardServeError/readFailed`` when it
    /// is not what `storage` names — a symlink is neither a file nor a folder.
    public static func local(_ url: URL, as storage: Representation.Storage) throws(ClipboardServeError) -> Self {
        guard let status = try? POSIXTreeFileSystem().status(of: Array(url.path.utf8), in: treeRootDirectory) else {
            throw .unavailable
        }
        switch (storage, status.kind) {
        case (.file, .regular), (.inline, .regular): return .file(url)
        case (.folder, .directory): return .folder(url)
        default: throw .readFailed
        }
    }
}

/// A served representation, and the hold on access its file or folder is read under: whatever reads it keeps the hold
/// until it has, which for a pull's FILE or FOLDER is until its serve ends.
public struct ClipboardServed: Sendable {
    /// What is served.
    public let representation: ClipboardServedRepresentation
    /// The hold the file or folder is read under; nil when it needs none.
    public let access: (any ClipboardAccessHold)?

    /// `representation`, read under `access`.
    public init(_ representation: ClipboardServedRepresentation, access: (any ClipboardAccessHold)? = nil) {
        self.representation = representation
        self.access = access
    }
}

/// A hold on access to a served file or folder.
public protocol ClipboardAccessHold: Sendable {
    /// Gives the access back.
    func release()
}

/// Why a representation cannot be served.
public enum ClipboardServeError: Error, Equatable, Sendable {
    /// The clipboard no longer holds what the offer was read from (``ClipboardHoldingSource/whenMovedOn(_:)``): the
    /// offer ends as at that move, whichever saw it first. The wire's `ITEM_OFFER_STALE`.
    case movedOn
    /// What the offer was read from cannot serve the route: the route names nothing, a file it names is gone, the
    /// copy's owner refused the type, what another connection promised did not come, or the clipboard closed or the
    /// serve was cancelled before it ended. The wire's `ITEM_REPRESENTATION_UNAVAILABLE`.
    case unavailable
    /// The source is there and could not be read, or what produces it on a pull failed to. The wire's `READ_FAILED`.
    case readFailed
    /// The source holds more than the pull takes, `limitBytes`. The wire's `TOO_LARGE`.
    case tooLarge(limitBytes: UInt64)
}

// MARK: - Publishing

/// The far side's offer as a platform clipboard publishes it, decided before the adapter is called: the items it
/// holds, and the flavors of each.
public struct ClipboardPublication: Sendable {
    /// One item published.
    public struct Item: Sendable {
        /// Its index in the far side's offer, by which its representations are pulled.
        public let index: Int
        /// The item as the far side offered it.
        public let offered: OfferedItem
        /// Each flavor it is published as, in its order of preference.
        public let flavors: [Flavor]
    }

    /// One flavor of a published item.
    public enum Flavor: Sendable, Equatable {
        /// INLINE representation `representation`, under the platform's name `name` for its type.
        case inline(name: String, representation: Int)
        /// FILE or FOLDER representation `representation`, landed when asked for, and published as a reference to
        /// what landed.
        case file(representation: Int)

        /// The representation that serves it.
        public var representation: Int {
            switch self {
            case .inline(_, let representation), .file(let representation): representation
            }
        }
    }

    /// The token of the far side's offer, whose end retracts the publication.
    public let offer: Data
    /// The far side marked its content concealed.
    public let concealed: Bool
    /// The items published, at least one, each of at least one flavor.
    public let items: [Item]
    /// Pulls each flavor's representation when a consumer asks for it.
    public let puller: any ClipboardItemPulling
}

/// Pulls the far side's offered representations when a consumer asks for them. Each call starts a pull, or joins or
/// is answered from the one of its representation, and returns without waiting for it; its completion runs at most
/// once, on any thread, possibly before the call returns. The puller ends every pull it starts: a pull that stalls
/// still ends with its offer.
public protocol ClipboardItemPulling: Sendable {
    /// The process staging root every file or folder
    /// ``pullFile(item:representation:arrival:ended:)`` lands under.
    var stagingRoot: ProcessStagingRoot { get }

    /// Starts pulling the INLINE representation `representation` of item `item`; `completion` gets its bytes, or nil
    /// when the pull failed.
    func pullBytes(item: Int, representation: Int, completion: @escaping @Sendable (Data?) -> Void)

    /// Holds the pull of the FILE or FOLDER representation `representation` of item `item`, starting one unless it
    /// runs or landed: `ended` gets, once, the URL it landed at, under the name the receiver chose, or nil when it
    /// failed — unless the hold was let go of first. A FILE whose pull this hold starts is handed to `arrival` as it
    /// lands, when one is given (``ItemArrival``); a hold that joins a pull hears only its end. What a pull landed
    /// stays while a hold on it has not been let go of, and no longer than the puller keeps what it landed: a hold
    /// never let go of holds it until then.
    func pullFile(
        item: Int, representation: Int, arrival: ItemArrival?, ended: @escaping @Sendable (URL?) -> Void
    ) -> any ClipboardPullHold
}

/// A hold on a pull of a FILE or FOLDER representation (``ClipboardItemPulling/pullFile(item:representation:arrival:ended:)``),
/// let go of at most once.
public protocol ClipboardPullHold: Sendable {
    /// Lets go of it because what asked for it stopped asking: once no hold waits on a pull still running, it is
    /// cancelled, `CANCELLED`; once none holds what it landed, that goes.
    func cancel()
    /// Lets go of it because what served it ended: once no hold waits on a pull still running, it ends as its offer
    /// does; once none holds what it landed, that goes.
    func release()
}

/// Which part of a standing publication a retraction withdraws.
public enum ClipboardWithdrawal: Equatable, Sendable {
    /// Each flavor no consumer has had, what one had staying where the platform keeps it: the offer's carriage ended —
    /// the link ended, or the clipboard setting changed — and the far side may hold it still.
    case unread
    /// Every flavor, had or not: the far side withdrew its offer, and nothing of what it offered stays.
    case everyPromise
}

/// What withdrawing a publication left on the clipboard.
public enum ClipboardRetraction: Equatable, Sendable {
    /// Nothing.
    case cleared
    /// Part of the publication: the items and flavors the withdrawal left.
    case keptPart
    /// Everything: the withdrawal left every item and flavor.
    case keptEverything
}
#endif
