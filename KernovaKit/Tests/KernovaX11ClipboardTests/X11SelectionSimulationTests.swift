#if canImport(Darwin) || os(Linux)
import Foundation
import KernovaX11Clipboard
import Testing

/// ``X11SelectionEngine`` against a model X server and a model of GNOME's Mutter — fakes of what Kernova does not own —
/// through every interleaving, up to each scenario's bound, of another client's owner change, this client's publish
/// and retract, a consumer's request, and a read and serve of another client's holding, with every packet and every
/// request crossing in its own step. At every step:
/// - (a) bytes served are the bytes of the holding the read found, or the serve fails; bytes answering a consumer are
///   the bytes of the publication it asked;
/// - (c) no read reports this client's own publication, or GNOME's copy of it, as another client's holding;
/// - (d) an own write moves the generation by one and is what the own generation names; nothing else moves the own
///   generation, and the generation moves only at a replacement another client made after this client's start, read
///   since the last move;
/// - (e) no owner finds the window it answers into gone: none this client asked from is destroyed before its owner
///   answered, and none answered with `INCR`, whose owner writes into it once its property is deleted;
/// and wherever nothing is in flight:
/// - (b) a read reports what the server's owner holds, and no read or serve is left waiting; and when another
///   client's change is the server's latest, the generation moved after this client read it.
@Suite("X11 selection simulation")
struct X11SelectionSimulationTests {
    @Test(
        "A serve racing another client's copies serves the holding it was read from, or fails",
        arguments: [
            Budget(copies: [.text, .text], reads: 1, serves: 1),
            Budget(copies: [.text, .image], reads: 1, serves: 1),
            Budget(copies: [.reassert], reads: 1, serves: 1),
            Budget(copies: [.largeImage, .text], reads: 1, serves: 1),
        ])
    func servesRaceCopies(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "Publishing and retracting racing another client's copy and a consumer keep the model the server's",
        arguments: [
            Budget(copies: [.text], publishes: 2, retracts: 1, asks: 1),
            Budget(copies: [.text], publishes: 1, retracts: 1, asks: 1, reads: 1),
            Budget(copies: [.text, .text], publishes: 1, reads: 1),
        ])
    func ownWritesRaceCopies(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "Copies, writes and reads racing this client's start find the holder the server has",
        arguments: [
            Budget(copies: [.text], publishes: 1, reads: 1, fromStart: true),
            Budget(copies: [.text], publishes: 1, retracts: 1, fromStart: true),
        ])
    func startRaces(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }

    @Test(
        "A lock's empty text and an image copy are read as the server holds them",
        arguments: [
            Budget(copies: [.emptyText, .image], reads: 2, serves: 1),
            Budget(copies: [.emptyText], publishes: 1, reads: 1),
        ])
    func emptyTextAndImages(_ budget: Budget) throws {
        var simulation = Simulation(budget: budget)
        try simulation.run()
    }
}

// MARK: - The bound

/// What a scenario may do, each at most this often, in any order with everything else.
struct Budget: Hashable, Sendable, CustomTestStringConvertible {
    /// Mutter's owner changes, in order.
    var copies: [Copy] = []
    var publishes = 0
    var retracts = 0
    /// Consumers' requests of this client's publication.
    var asks = 0
    var reads = 0
    /// Serves of the latest holding a read found.
    var serves = 0
    /// Whether the steps interleave with this client's start; otherwise they begin once it has resolved who holds
    /// the selection.
    var fromStart = false

    var testDescription: String {
        "\(fromStart ? "from the start, " : "")copies \(copies.map(\.rawValue)), \(publishes) publish, \(retracts) retract, "
            + "\(asks) ask, \(reads) read, \(serves) serve"
    }
}

/// An owner change of Mutter's.
enum Copy: String, Hashable, Sendable {
    /// A Wayland application's text.
    case text
    /// A Wayland application's image.
    case image
    /// The screen lock's empty text.
    case emptyText
    /// Mutter owning the selection again for what it holds: a second notify of one copy.
    case reassert
    /// A Wayland application's image, more than one request carries: Mutter answers for it with `INCR`.
    case largeImage
}

/// Something that ever held the selection.
enum Content: Hashable {
    case nothing
    case mutter(serial: Int, Copy)
    case publication(Int)
    /// What Mutter's clipboard manager read of publication `id` and owns once its window is gone.
    case copyOfPublication(Int)

    func bytes(_ target: X11Atom) -> Data? {
        guard targets.contains(target) else { return nil }
        switch self {
        case .nothing: return nil
        case .mutter(let serial, .text), .mutter(let serial, .reassert): return Data("text \(serial)".utf8)
        case .mutter(_, .emptyText): return Data()
        case .mutter(let serial, .image), .mutter(let serial, .largeImage): return Data("png \(serial)".utf8)
        case .publication(let id), .copyOfPublication(let id): return Simulation.pulledBytes(id)
        }
    }

    var targets: [X11Atom] {
        switch self {
        case .nothing: []
        case .mutter(_, .image), .mutter(_, .largeImage): [Atoms.png]
        case .mutter, .publication, .copyOfPublication: [Atoms.utf8, Atoms.plainUTF8]
        }
    }
}

enum Atoms {
    static func named(_ name: String) -> X11Atom {
        guard let index = X11Atoms.names.firstIndex(of: name) else { preconditionFailure("no atom \(name)") }
        return X11Atom(UInt32(300 + index))
    }

    static let clipboard = named("CLIPBOARD")
    static let targets = named("TARGETS")
    static let timestamp = named("TIMESTAMP")
    static let utf8 = named("UTF8_STRING")
    static let plainUTF8 = named("text/plain;charset=utf-8")
    static let png = named("image/png")
    static let incr = named("INCR")
    /// Mutter's conversion property, which this client never interns.
    static let metaSelection = X11Atom(900)
}

/// A step's violation, with the steps that led to it.
struct Violation: Error, CustomStringConvertible {
    let description: String
}

// MARK: - The search

struct Simulation {
    static let mutterWindow = X11Window(0x0040_0004)
    private static let atoms: X11Atoms = {
        guard let atoms = X11Atoms(interned: X11Atoms.names.map(Atoms.named)) else { preconditionFailure("atoms") }
        return atoms
    }()
    static let setup = X11Setup(
        root: X11Window(0x0000_03C5), resourceBase: 0x00E0_0000, resourceMask: 0x001F_FFFF,
        maximumRequestBytes: 16_777_212, xfixes: 138,
        atoms: atoms,
        // Its sequence numbers wrap past 65,535 within a scenario.
        requestsSent: 65_520)

    /// What a pull of publication `id`'s text answers.
    static func pulledBytes(_ id: Int) -> Data { Data("publication \(id)".utf8) }

    let budget: Budget
    private var visited: Set<World> = []
    private var trail: [Step] = []

    init(budget: Budget) {
        self.budget = budget
    }

    mutating func run() throws {
        var world = World(budget: budget)
        do {
            try world.drive(.start)
            if !budget.fromStart { try world.settle() }
            try explore(world)
        } catch let violation as Violation {
            throw Violation(
                description: "\(violation.description)\nafter: \(trail.map(\.description).joined(separator: ", "))")
        }
    }

    /// Takes every step `world` can take, depth first, each state once; a violation leaves its steps in `trail`.
    private mutating func explore(_ world: World) throws {
        guard visited.insert(world).inserted else { return }
        let steps = world.steps
        if !steps.contains(where: \.isInternal) { try world.checkQuiescent() }
        for step in steps {
            var next = world
            trail.append(step)
            try next.take(step)
            try explore(next)
            trail.removeLast()
        }
    }
}

enum Step: Hashable, CustomStringConvertible {
    /// The server takes this client's next request.
    case serverTakes
    /// This client reads the next packet.
    case clientReads
    /// Mutter answers the oldest request routed to it, from what its session holds now.
    case mutterAnswers
    case pullCompletes(Int)
    case copy(Copy)
    case publish
    case retract
    case ask
    case read
    case serve

    var isInternal: Bool {
        switch self {
        case .serverTakes, .clientReads, .mutterAnswers, .pullCompletes: true
        case .copy, .publish, .retract, .ask, .read, .serve: false
        }
    }

    var description: String {
        switch self {
        case .serverTakes: "server"
        case .clientReads: "client"
        case .mutterAnswers: "mutter"
        case .pullCompletes(let index): "pull\(index)"
        case .copy(let copy): "copy(\(copy.rawValue))"
        case .publish: "publish"
        case .retract: "retract"
        case .ask: "ask"
        case .read: "read"
        case .serve: "serve"
        }
    }
}

// MARK: - The world

/// The server, Mutter, the consumers, and this client's engine with everything between them.
struct World: Hashable {
    private struct Window: Hashable {
        let ours: Bool
        let propertyChanges: Bool
        var properties: [X11Atom: Property] = [:]
    }

    private struct Property: Hashable {
        let type: X11Atom
        let format: UInt8
        var value: Data
    }

    private struct Change: Hashable {
        let owner: X11Window
        let time: UInt32
    }

    private struct Ask: Hashable {
        let publication: Int
        let target: X11Atom
    }

    private struct Pull: Hashable {
        let id: Int
        let publication: Int
    }

    var engine = X11SelectionEngine(setup: Simulation.setup)
    private var budget: Budget

    // The server.
    private var time: UInt32 = 1_000
    private var owner = Simulation.mutterWindow
    private var lastChange: UInt32 = 500
    private var windows: [X11Window: Window] = [:]
    private var selecting = false
    private var processed = Simulation.setup.requestsSent
    /// What each owner change made the owner hold.
    private var history: [Change: Content] = [:]
    /// What the owner held when the server took this client's first `GetSelectionOwner`.
    private var atStart: Content?
    private var mutterContent = Content.mutter(serial: 0, .text)
    private var mutterSerial = 0
    /// The times of the owner changes another client made after this client's first `GetSelectionOwner` was taken.
    private var othersChanges: Set<UInt32> = []
    /// The server's latest owner change is one of those, not one of this client's.
    private var othersChangedLast = false
    /// This client's windows Mutter answered into with `INCR`, which it writes into once their property is deleted.
    private var incrWindows: Set<X11Window> = []

    // What the engine reported.
    /// It read a notify of one of ``othersChanges`` and has not moved the generation since.
    private var unmovedChange = false

    // Between them.
    private var outbound: [X11Request] = []
    private var inbound: [X11Packet] = []
    private var mutterRequests: [X11SelectionRequest] = []
    private var asks: [X11Window: Ask] = [:]
    private var pulls: [Pull] = []
    private var publicationOf: [X11Window: Int] = [:]
    private var nextWindow: UInt32 = 0x0040_0100

    // The end.
    private var nextCall = 0
    private var reads: Set<Int> = []
    private var serves: [Int: (X11SelectionEngine.Holder, X11Atom)] = [:]
    private var holding: X11SelectionEngine.Holder?
    private var holdingTarget: X11Atom?

    init(budget: Budget) {
        self.budget = budget
        history[Change(owner: owner, time: lastChange)] = mutterContent
    }

    static func == (lhs: World, rhs: World) -> Bool {
        lhs.key == rhs.key
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(key)
    }

    /// Everything that decides what can happen next.
    private var key: Key {
        Key(
            engine: engine, budget: budget, time: time, owner: owner, lastChange: lastChange, windows: windows,
            selecting: selecting, processed: processed, history: history, atStart: atStart,
            mutterContent: mutterContent, outbound: outbound, inbound: inbound, mutterRequests: mutterRequests,
            asks: asks, pulls: pulls, publicationOf: publicationOf, reads: reads,
            serves: serves.mapValues { Served(holder: $0.0, target: $0.1) }, holding: holding,
            holdingTarget: holdingTarget, othersChanges: othersChanges, othersChangedLast: othersChangedLast,
            unmovedChange: unmovedChange, incrWindows: incrWindows)
    }

    private struct Served: Hashable {
        let holder: X11SelectionEngine.Holder
        let target: X11Atom
    }

    private struct Key: Hashable {
        let engine: X11SelectionEngine
        let budget: Budget
        let time: UInt32
        let owner: X11Window
        let lastChange: UInt32
        let windows: [X11Window: Window]
        let selecting: Bool
        let processed: UInt64
        let history: [Change: Content]
        let atStart: Content?
        let mutterContent: Content
        let outbound: [X11Request]
        let inbound: [X11Packet]
        let mutterRequests: [X11SelectionRequest]
        let asks: [X11Window: Ask]
        let pulls: [Pull]
        let publicationOf: [X11Window: Int]
        let reads: Set<Int>
        let serves: [Int: Served]
        let holding: X11SelectionEngine.Holder?
        let holdingTarget: X11Atom?
        let othersChanges: Set<UInt32>
        let othersChangedLast: Bool
        let unmovedChange: Bool
        let incrWindows: Set<X11Window>
    }

    var steps: [Step] {
        var steps: [Step] = []
        if !outbound.isEmpty { steps.append(.serverTakes) }
        if !inbound.isEmpty { steps.append(.clientReads) }
        if !mutterRequests.isEmpty { steps.append(.mutterAnswers) }
        steps += pulls.indices.map(Step.pullCompletes)
        if let copy = budget.copies.first { steps.append(.copy(copy)) }
        if budget.publishes > 0 { steps.append(.publish) }
        if budget.retracts > 0, engine.standingPublication != nil { steps.append(.retract) }
        if budget.asks > 0, publicationOf[owner] != nil { steps.append(.ask) }
        if budget.reads > 0 { steps.append(.read) }
        if budget.serves > 0, holdingTarget != nil { steps.append(.serve) }
        return steps
    }

    mutating func take(_ step: Step) throws {
        switch step {
        case .serverTakes:
            try serverTakes(outbound.removeFirst())
        case .clientReads:
            try drive(.packet(inbound.removeFirst()))
        case .mutterAnswers:
            try mutterAnswers(mutterRequests.removeFirst())
        case .pullCompletes(let index):
            let pull = pulls.remove(at: index)
            try drive(.pulled(id: pull.id, Simulation.pulledBytes(pull.publication)))
        case .copy(let copy):
            budget.copies.removeFirst()
            mutterCopies(copy)
        case .publish:
            budget.publishes -= 1
            nextCall += 1
            let id = nextCall
            let outputs = try drive(
                .publish(
                    id: id, concealed: false,
                    offered: [Atoms.utf8, Atoms.plainUTF8].map { .init(target: $0, item: 0, representation: 0) }))
            for case .request(.createWindow(let window, _, let mask)) in outputs where mask != 0 {
                publicationOf[window] = id
            }
        case .retract:
            budget.retracts -= 1
            guard let id = engine.standingPublication else { return }
            try drive(.retract(id: id))
        case .ask:
            budget.asks -= 1
            consumerAsks()
        case .read:
            budget.reads -= 1
            nextCall += 1
            reads.insert(nextCall)
            try drive(.read(id: nextCall))
        case .serve:
            budget.serves -= 1
            guard let holding, let holdingTarget else { return }
            nextCall += 1
            serves[nextCall] = (holding, holdingTarget)
            try drive(.serve(id: nextCall, holding, target: holdingTarget))
        }
    }

    // MARK: This client's side

    /// Hands the engine `input` and takes what it gives back, checking (d) and each fact it reports.
    @discardableResult
    mutating func drive(_ input: X11SelectionEngine.Input) throws -> [X11SelectionEngine.Output] {
        let generation = engine.generation
        let own = engine.ownGeneration
        if case .packet(.event(_, .ownerChanged(_, _, let time))) = input, othersChanges.contains(time) {
            unmovedChange = true
        }
        let outputs = engine.handle(input)
        let moves = outputs.filter { $0 == .replaced }.count
        switch input {
        case .publish, .retract:
            guard moves == 0, engine.generation == generation + 1, engine.ownGeneration == engine.generation else {
                throw Violation(
                    description: "(d) an own write moved the generation \(generation) to \(engine.generation)")
            }
        default:
            guard engine.generation == generation + moves, engine.ownGeneration == own else {
                throw Violation(
                    description: "(d) the generation moved \(generation) to \(engine.generation) with \(moves) "
                        + "replacements, the own generation \(String(describing: own)) to "
                        + "\(String(describing: engine.ownGeneration))")
            }
        }
        try absorb(outputs)
        return outputs
    }

    /// Takes the engine's outputs, checking each fact it reports.
    private mutating func absorb(_ outputs: [X11SelectionEngine.Output]) throws {
        for output in outputs {
            switch output {
            case .request(let request):
                outbound.append(request)
            case .pull(let id, let publication, _, _):
                pulls.append(Pull(id: id, publication: publication))
            case .readEnded(let id, let reading):
                guard reads.remove(id) != nil else { throw Violation(description: "read \(id) ended twice") }
                if case .holds(let holder, let flavors) = reading, !flavors.isEmpty {
                    guard let holder else { throw Violation(description: "flavors without a holder") }
                    try checkAnothers(holder)
                    self.holding = holder
                    holdingTarget = flavors[0].target
                }
            case .serveEnded(let id, let served):
                guard let (holder, target) = serves.removeValue(forKey: id) else {
                    throw Violation(description: "serve \(id) ended twice")
                }
                if case .bytes(let bytes) = served, bytes != content(of: holder)?.bytes(target) {
                    throw Violation(
                        description: "(a) served \(String(decoding: bytes, as: UTF8.self)) for the holding of "
                            + "\(String(describing: content(of: holder)))")
                }
            case .failed(let reason):
                throw Violation(description: "the engine failed: \(reason)")
            case .replaced:
                guard unmovedChange else {
                    throw Violation(description: "(d) the generation moved with no other client's change read since")
                }
                unmovedChange = false
            case .released, .pasteRefused, .closed:
                break
            }
        }
    }

    /// What the owner change `holder` was resolved from made the owner hold.
    private func content(of holder: X11SelectionEngine.Holder) -> Content? {
        holder.time == 0 ? atStart : history[Change(owner: holder.owner, time: holder.time)]
    }

    /// (c): `holder` is another client's own holding.
    private func checkAnothers(_ holder: X11SelectionEngine.Holder) throws {
        switch content(of: holder) {
        case .mutter: return
        case let content:
            throw Violation(description: "(c) a read reported \(String(describing: content)) as another's holding")
        }
    }

    /// Takes every internal step, the first enabled each time, until none is.
    mutating func settle() throws {
        while let step = steps.first(where: \.isInternal) { try take(step) }
    }

    /// (b): a read now, run to its end with nothing else happening, reports what the server's owner holds; and no read
    /// or serve the end made is left waiting.
    func checkQuiescent() throws {
        guard reads.isEmpty, serves.isEmpty else {
            throw Violation(description: "(b) nothing is in flight, and reads \(reads) and serves \(serves.keys) wait")
        }
        guard !(othersChangedLast && unmovedChange) else {
            throw Violation(description: "(b) another client's change is the latest, and the generation did not move")
        }
        var probe = self
        probe.budget = Budget()
        probe.nextCall += 1
        let id = probe.nextCall
        probe.reads.insert(id)
        var reading: X11SelectionEngine.Reading?
        var outputs = try probe.drive(.read(id: id))
        while true {
            for case .readEnded(id, let ended) in outputs { reading = ended }
            if let reading { return try check(reading) }
            guard let step = probe.steps.first(where: \.isInternal) else {
                throw Violation(description: "(b) a read waits with nothing in flight")
            }
            outputs = []
            switch step {
            case .clientReads: outputs = try probe.drive(.packet(probe.inbound.removeFirst()))
            default: try probe.take(step)
            }
        }
    }

    private func check(_ reading: X11SelectionEngine.Reading) throws {
        let held: Content =
            owner == .none
            ? .nothing : owner == Simulation.mutterWindow ? mutterContent : .publication(publicationOf[owner] ?? -1)
        switch (held, reading) {
        case (.publication, .ownPublication):
            return
        case (_, .holds(let holder, let flavors)) where held.bytes(held.targets.first ?? .none)?.isEmpty ?? true:
            if flavors.isEmpty { return }
            throw Violation(description: "(b) the server holds \(held); a read found \(String(describing: holder))")
        case (_, .holds(let holder?, let flavors)) where !flavors.isEmpty && content(of: holder) == held:
            return
        default:
            throw Violation(description: "(b) the server's owner holds \(held), and a read found \(reading)")
        }
    }

    // MARK: The server

    private var sequence: UInt16 { UInt16(truncatingIfNeeded: processed) }

    private var currentContent: Content {
        if owner == .none { return .nothing }
        if owner == Simulation.mutterWindow { return mutterContent }
        return publicationOf[owner].map(Content.publication) ?? .nothing
    }

    private mutating func serverTakes(_ request: X11Request) throws {
        processed += 1
        time += 1
        switch request {
        case .createWindow(let window, _, let mask):
            windows[window] = Window(ours: true, propertyChanges: mask & 0x0040_0000 != 0)
        case .destroyWindow(let window):
            guard windows.removeValue(forKey: window) != nil else { return badWindow(window, request) }
            guard !incrWindows.contains(window) else {
                throw Violation(description: "(e) window \(window) was destroyed under Mutter's INCR answer")
            }
            if owner == window, let id = publicationOf[window] {
                // A destroyed owner: the selection is unowned, and Mutter owns what its clipboard manager read.
                setOwner(.none, at: time, holding: .nothing, byOthers: true)
                time += 1
                mutterContent = .copyOfPublication(id)
                setOwner(Simulation.mutterWindow, at: time, holding: mutterContent, byOthers: true)
            }
        case .changeProperty(let window, let property, let type, let format, let append, let data):
            guard var target = windows[window] else { return badWindow(window, request) }
            if append, var existing = target.properties[property] {
                existing.value += data
                target.properties[property] = existing
            } else {
                target.properties[property] = Property(type: type, format: format, value: data)
            }
            windows[window] = target
            if target.ours, target.propertyChanges {
                inbound.append(
                    .event(
                        sequence: sequence, .propertyNotify(window: window, atom: property, time: time, deleted: false))
                )
            }
        case .getProperty(let window, let property, let delete, let longLength):
            guard var target = windows[window] else { return badWindow(window, request) }
            let value = target.properties[property]
            let bytes = value?.value ?? Data()
            let read = bytes.prefix(Int(longLength) * 4)
            let after = UInt32(bytes.count - read.count)
            if delete, after == 0 { target.properties[property] = nil }
            windows[window] = target
            inbound.append(
                propertyReply(
                    sequence, type: value?.type ?? .none, format: value?.format ?? 0, after: after, Data(read)))
        case .setSelectionOwner(let window, let selection, let requested):
            guard selection == Atoms.clipboard else { return }
            let changed = requested == 0 ? time : requested
            guard changed >= lastChange, changed <= time else { return }
            setOwner(
                window, at: changed, holding: publicationOf[window].map(Content.publication) ?? .nothing,
                byOthers: false)
        case .getSelectionOwner:
            if atStart == nil { atStart = currentContent }
            inbound.append(ownerReply(sequence, owner))
        case .convertSelection(let requestor, let selection, let target, let property, let requested):
            let request = X11SelectionRequest(
                time: requested, owner: owner, requestor: requestor, selection: selection, target: target,
                property: property)
            if owner == .none {
                inbound.append(
                    .event(
                        sequence: sequence,
                        .selectionNotify(
                            time: requested, requestor: requestor, selection: selection, target: target,
                            property: .none)))
            } else if owner == Simulation.mutterWindow {
                mutterRequests.append(request)
            } else {
                inbound.append(.event(sequence: sequence, .selectionRequest(request)))
            }
        case .sendSelectionNotify(let requestor, let requested, let selection, let target, let property):
            guard let window = windows[requestor] else { return badWindow(requestor, request) }
            guard !window.ours else {
                // This client answering its own conversion.
                return inbound.append(
                    .event(
                        sequence: sequence,
                        .selectionNotify(
                            time: requested, requestor: requestor, selection: selection, target: target,
                            property: property)))
            }
            guard let ask = asks.removeValue(forKey: requestor) else {
                throw Violation(description: "a SelectionNotify to \(requestor), which asked nothing")
            }
            guard property != .none else { return }
            let expected = Content.publication(ask.publication).bytes(target)
            guard target == ask.target, window.properties[property]?.value == expected else {
                throw Violation(
                    description: "(a) a consumer asking publication \(ask.publication) got "
                        + "\(String(describing: window.properties[property]))")
            }
        case .xfixesSelectSelectionInput:
            selecting = true
        case .internAtom, .queryExtension, .xfixesQueryVersion, .bigRequestsEnable:
            throw Violation(description: "a handshake request after the handshake: \(request)")
        }
    }

    private mutating func badWindow(_ window: X11Window, _ request: X11Request) {
        inbound.append(
            .error(X11Error(code: 3, sequence: sequence, value: window.rawValue, minorOpcode: 0, majorOpcode: 0)))
    }

    private mutating func setOwner(_ window: X11Window, at changed: UInt32, holding: Content, byOthers: Bool) {
        owner = window
        lastChange = changed
        history[Change(owner: window, time: changed)] = holding
        if byOthers, atStart != nil, selecting { othersChanges.insert(changed) }
        othersChangedLast = byOthers && atStart != nil && selecting
        if selecting {
            inbound.append(
                .event(sequence: sequence, .ownerChanged(owner: window, selection: Atoms.clipboard, timestamp: changed))
            )
        }
    }

    // MARK: Mutter and the consumers

    private mutating func mutterCopies(_ copy: Copy) {
        time += 1
        if copy != .reassert {
            mutterSerial += 1
            mutterContent = .mutter(serial: mutterSerial, copy)
        }
        setOwner(Simulation.mutterWindow, at: time, holding: mutterContent, byOthers: true)
    }

    /// Mutter answers `request` from what the selection holds when it does, into the window it was asked from.
    private mutating func mutterAnswers(_ request: X11SelectionRequest) throws {
        time += 1
        let content = currentContent
        var answered = X11Atom.none
        guard var window = windows[request.requestor] else {
            throw Violation(description: "(e) Mutter answered into window \(request.requestor), which is gone")
        }
        if case .mutter(_, .largeImage) = content, request.target == Atoms.png {
            window.properties[request.property] = Property(type: Atoms.incr, format: 32, value: Data(count: 4))
            incrWindows.insert(request.requestor)
            answered = request.property
        } else if request.target == Atoms.targets, !content.targets.isEmpty {
            let atoms = content.targets + [Atoms.targets, Atoms.timestamp]
            window.properties[request.property] = Property(
                type: .atom, format: 32,
                value: Data(
                    atoms.flatMap { atom in (0..<4).map { UInt8(truncatingIfNeeded: atom.rawValue >> (8 * $0)) } }))
            answered = request.property
        } else if let bytes = content.bytes(request.target) {
            window.properties[request.property] = Property(type: request.target, format: 8, value: bytes)
            answered = request.property
        }
        windows[request.requestor] = window
        inbound.append(
            .event(
                sequence: sequence,
                .selectionNotify(
                    time: request.time, requestor: request.requestor, selection: request.selection,
                    target: request.target, property: answered)))
    }

    /// A consumer asks this client's publication, which owns the selection, for text.
    private mutating func consumerAsks() {
        guard let publication = publicationOf[owner] else { return }
        time += 1
        let requestor = X11Window(nextWindow)
        nextWindow += 1
        windows[requestor] = Window(ours: false, propertyChanges: false)
        asks[requestor] = Ask(publication: publication, target: Atoms.utf8)
        inbound.append(
            .event(
                sequence: sequence,
                .selectionRequest(
                    X11SelectionRequest(
                        time: lastChange, owner: owner, requestor: requestor, selection: Atoms.clipboard,
                        target: Atoms.utf8, property: Atoms.metaSelection))))
    }

    // MARK: Replies, as the X11 protocol's encoding lays them out

    private func ownerReply(_ sequence: UInt16, _ owner: X11Window) -> X11Packet {
        var reply = Data(count: 32)
        reply[0] = 1
        put(sequence, at: 2, in: &reply)
        put(owner.rawValue, at: 8, in: &reply)
        return .reply(sequence: sequence, reply)
    }

    private func propertyReply(
        _ sequence: UInt16, type: X11Atom, format: UInt8, after: UInt32, _ value: Data
    ) -> X11Packet {
        let padded = (value.count + 3) / 4 * 4
        var reply = Data(count: 32 + padded)
        reply[0] = 1
        reply[1] = format
        put(sequence, at: 2, in: &reply)
        put(UInt32(padded / 4), at: 4, in: &reply)
        put(type.rawValue, at: 8, in: &reply)
        put(after, at: 12, in: &reply)
        put(UInt32(format == 0 ? 0 : value.count / Int(format / 8)), at: 16, in: &reply)
        reply.replaceSubrange(32..<32 + value.count, with: value)
        return .reply(sequence: sequence, reply)
    }

    private func put<Value: FixedWidthInteger>(_ value: Value, at offset: Int, in data: inout Data) {
        for index in 0..<MemoryLayout<Value>.size {
            data[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index))
        }
    }
}
#endif
