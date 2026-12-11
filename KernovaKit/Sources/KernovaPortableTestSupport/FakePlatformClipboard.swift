#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaClipboardItems
import KernovaWire

// periphery:ignore - used by the Linux-only test targets, which the dead-code scan does not build
/// A platform clipboard a test drives through the seam alone: what another program copies there, as facts and the
/// routes serving them; when the platform's change notice comes; and when a consumer asks for a flavor of the
/// publication standing there. Everything Kernova decides about a clipboard runs for real on the other side of it.
///
/// It is a platform that keeps nothing beside its owner: a retraction, of either withdrawal, empties it. A change
/// another program makes moves ``generation`` at once, and is heard — a publication it replaced released, a holding it
/// replaced moved on from, then every observer — only at ``notifyChange()``. Its own publish and retract release the
/// publication they replace at once.
@MainActor
public final class FakePlatformClipboard: PlatformClipboard {
    /// What a fake clipboard holds.
    public enum Contents {
        /// Another program's copy, seen as `glance`; empty before the first.
        case held(glance: ClipboardGlance, items: [ClipboardHeldItem])
        /// This clipboard's publication of the far side's offer.
        case published(ClipboardPublication)
    }

    /// What a consumer's ask got.
    public enum Asked: Equatable, Sendable {
        /// An INLINE flavor's bytes.
        case bytes(Data)
        /// The file or folder a FILE or FOLDER flavor landed.
        case file(URL)
    }

    public let vocabulary: any ClipboardTypeVocabulary
    public var onAskRefused: (@MainActor () -> Void)?
    public private(set) var generation = ClipboardGeneration(0)
    public var holdsOwnWrite: Bool { ownGeneration == generation }
    /// What the clipboard holds now.
    public private(set) var contents = Contents.held(glance: ClipboardGlance(isEmpty: true), items: [])
    /// Every publication the clipboard took, in order.
    public private(set) var publications: [ClipboardPublication] = []

    private var count = 0
    /// The generation this clipboard's latest publish or retract left.
    private var ownGeneration: ClipboardGeneration?
    /// The holding serving what another program copied, while the clipboard holds it.
    private var holding: Holding?
    /// The publication standing, and what hears it stop standing.
    private var standing: (publication: ClipboardPublication, released: @MainActor @Sendable () -> Void)?
    /// What another program's change ended since the last change notice, to hear it at the next.
    private var released: [@MainActor @Sendable () -> Void] = []
    /// Every holding a read served that waits to hear the clipboard move on from it.
    private var waiting: [Holding] = []
    private var observers: [(observation: Weak<Observation>, changed: @MainActor () -> Void)] = []

    /// An empty clipboard naming the wire's types as `vocabulary` does: by MIME type, unless told otherwise.
    public init(vocabulary: any ClipboardTypeVocabulary = MIMEClipboardVocabulary()) {
        self.vocabulary = vocabulary
    }

    public var glance: ClipboardGlance {
        switch contents {
        case .held(let glance, _): glance
        case .published(let publication):
            ClipboardGlance(isEmpty: false, marks: ClipboardMarks(concealed: publication.concealed))
        }
    }

    // MARK: The platform, as the test drives it

    /// Another program copies `items`, seen as `glance`: each route of theirs is served by `serve` for as long as the
    /// clipboard holds them.
    public func hold(
        _ glance: ClipboardGlance, items: [ClipboardHeldItem],
        serve: @escaping @MainActor (ClipboardRoute) async throws(ClipboardServeError) -> ClipboardServed
    ) {
        replace()
        if let standing {
            released.append(standing.released)
            self.standing = nil
        }
        contents = .held(glance: glance, items: items)
        holding = Holding(of: self, at: generation, serve: serve)
    }

    /// The platform's change notice: what the changes since the last one ended hears it — a publication another
    /// program's copy replaced, then each holding the clipboard moved on from — and then every observer.
    public func notifyChange() {
        let ended = released
        released = []
        for release in ended { release() }
        let movedOn = waiting.filter { $0.generation != generation }
        waiting.removeAll { $0.generation != generation }
        for holding in movedOn { holding.movedOn() }
        observers.removeAll { $0.observation.value == nil }
        for observer in observers where observer.observation.value != nil {
            observer.changed()
        }
    }

    /// A consumer asks for flavor `flavor` of item `item` of the publication standing: what its pull through the
    /// publication's puller got, nil when it got nothing or no such flavor is published.
    public func ask(item: Int, flavor: Int, fileID: String = #fileID, line: Int = #line) async throws -> Asked? {
        guard case .published(let publication) = contents, publication.items.indices.contains(item),
            publication.items[item].flavors.indices.contains(flavor)
        else { return nil }
        let index = publication.items[item].index
        let puller = publication.puller
        let backstop = Backstop("a consumer's ask of a fake clipboard", fileID: fileID, line: line)
        switch publication.items[item].flavors[flavor] {
        case .inline(_, let representation):
            let bytes: Data? = try await backstop.park { resume in
                puller.pullBytes(item: index, representation: representation, completion: resume)
            }
            return bytes.map(Asked.bytes)
        case .file(let representation):
            let url: URL? = try await backstop.park { resume in
                puller.pullFile(item: index, representation: representation, completion: resume)
            }
            return url.map(Asked.file)
        }
    }

    // MARK: PlatformClipboard

    public func observe(_ changed: @escaping @MainActor () -> Void) -> any ClipboardObservation {
        let observation = Observation()
        observers.append((Weak(observation), changed))
        return observation
    }

    public func read() async -> ClipboardReading {
        switch contents {
        case .published:
            return .ownPublication
        case .held(let glance, let items):
            let source = holding ?? Holding(of: self, at: generation, serve: Self.servesNothing)
            holding = source
            return .holds(
                ClipboardHolding(glance: glance, items: glance.mayOfferSomething ? items : [], source: source))
        }
    }

    /// What an empty clipboard's holding serves: nothing.
    private static func servesNothing(_ route: ClipboardRoute) throws(ClipboardServeError) -> ClipboardServed {
        throw .unavailable
    }

    public func publish(
        _ publication: ClipboardPublication, released: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        let replaced = standing
        standing = nil
        replace()
        replaced?.released()
        ownGeneration = generation
        standing = (publication, released)
        contents = .published(publication)
        publications.append(publication)
        return true
    }

    public func retract(
        servingOffer token: Data, withdrawing withdrawal: ClipboardWithdrawal
    ) -> ClipboardRetraction? {
        guard let standing, standing.publication.offer == token, case .published = contents else { return nil }
        replace()
        ownGeneration = generation
        self.standing = nil
        contents = .held(glance: ClipboardGlance(isEmpty: true), items: [])
        standing.released()
        return .cleared
    }

    /// Something replaces what the clipboard holds: a new generation, which no holding read before it serves.
    private func replace() {
        count += 1
        generation = ClipboardGeneration(count)
        holding = nil
    }

    /// The holding `holding` waits to hear the clipboard move on from it.
    fileprivate func waitsForMoveOn(_ holding: Holding) {
        guard !waiting.contains(where: { $0 === holding }) else { return }
        waiting.append(holding)
    }

    /// An observer's hold on the clipboard's changes, which it observes until it is let go.
    private final class Observation: ClipboardObservation {}

    /// What another program's copy holds, served while the clipboard holds it.
    @MainActor
    fileprivate final class Holding: ClipboardHoldingSource {
        let generation: ClipboardGeneration
        private weak var clipboard: FakePlatformClipboard?
        private let serving: @MainActor (ClipboardRoute) async throws(ClipboardServeError) -> ClipboardServed
        private var onMovedOn: [@MainActor () -> Void] = []

        init(
            of clipboard: FakePlatformClipboard, at generation: ClipboardGeneration,
            serve: @escaping @MainActor (ClipboardRoute) async throws(ClipboardServeError) -> ClipboardServed
        ) {
            self.clipboard = clipboard
            self.generation = generation
            serving = serve
        }

        private var stands: Bool { clipboard?.generation == generation }

        func serve(_ route: ClipboardRoute, byteCeiling _: UInt64) async throws(ClipboardServeError) -> ClipboardServed
        {
            guard stands else { throw .movedOn }
            return try await serving(route)
        }

        func whenMovedOn(_ handler: @escaping @MainActor () -> Void) {
            guard stands, let clipboard else { return handler() }
            onMovedOn.append(handler)
            clipboard.waitsForMoveOn(self)
        }

        /// The clipboard moved on: every handler waiting hears it, once.
        func movedOn() {
            let handlers = onMovedOn
            onMovedOn = []
            for handler in handlers { handler() }
        }
    }
}

// periphery:ignore - used by the Linux-only test targets, which the dead-code scan does not build
/// Names each wire type's flavor by its MIME type, and gives no type a filename extension, on a clipboard that holds
/// files and several items as the Mac's does.
public struct MIMEClipboardVocabulary: ClipboardTypeVocabulary {
    /// The vocabulary.
    public init() {}

    public var publishesFiles: Bool { true }

    public var carriesSeveralItems: Bool { true }

    public func inlineName(for type: TypeDescriptor) -> String? {
        type.mime.isEmpty ? nil : type.mime
    }

    public func filenameExtension(for type: TypeDescriptor) -> String? {
        nil
    }
}

/// A weak reference.
private struct Weak<Value: AnyObject> {
    weak var value: Value?

    init(_ value: Value) {
        self.value = value
    }
}
#endif
