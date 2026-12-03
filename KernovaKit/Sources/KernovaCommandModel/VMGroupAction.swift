import Foundation

/// One lifecycle action taken on every virtual machine in a smart group or a
/// folder — the header menu's Start All, Suspend All, Stop All and Restart
/// All, and the same action from every other door — and, as ``start``, the
/// app's launch pass over the VMs marked to start automatically.
public enum VMGroupAction: String, Codable, Sendable, Hashable, CaseIterable {
    /// Brings up each VM whose state takes it: a start, the restore of a
    /// suspended session, or the resume of a paused guest.
    case start
    /// Saves each running or paused guest's session to its bundle.
    case suspend
    /// Asks each running guest to shut down.
    case stop
    /// Shuts every running guest down and starts it again, all at once, so a
    /// guest that holds its shutdown holds back no other.
    case restart

    /// The verb a refusal of the whole group names.
    public var verb: VMVerb {
        switch self {
        case .start: .start
        case .suspend: .suspend
        case .stop: .stop
        case .restart: .restart
        }
    }
}

/// What one group action did, VM by VM.
public struct VMGroupActionReport: Codable, Sendable, Hashable {
    /// The action taken.
    public let action: VMGroupAction
    /// What kind of group it was taken on.
    public let groupKind: VMGroupKind
    /// The group's identifier.
    public let groupID: UUID
    /// The group's name, as the library holds it.
    public let groupName: String
    /// One per VM in the group, in the group's order.
    public let results: [VMGroupActionResult]

    /// Describes one group action.
    public init(
        action: VMGroupAction, groupKind: VMGroupKind, groupID: UUID, groupName: String,
        results: [VMGroupActionResult]
    ) {
        self.action = action
        self.groupKind = groupKind
        self.groupID = groupID
        self.groupName = groupName
        self.results = results
    }

    /// The VMs the action concerned and left undone, in the group's order.
    public var undone: [VMGroupActionResult] { results.undone }

    /// The VMs the action was done to, in the group's order.
    public var done: [VMGroupActionResult] {
        results.filter { if case .done = $0.outcome { true } else { false } }
    }

    /// What a surface heads its account of ``undone`` with.
    public var undoneTitle: String {
        let verb =
            switch action {
            case .start: "Start"
            case .suspend: "Suspend"
            case .stop: "Stop"
            case .restart: "Restart"
            }
        return "Couldn\u{2019}t \(verb) Every VM in \u{201C}\(groupName)\u{201D}"
    }

    /// One line per VM in ``undone``, saying why, naming verbs in
    /// `vocabulary`.
    public func undoneMessage(in vocabulary: VMVerbVocabulary) -> String {
        results.undoneMessage(for: action, in: vocabulary)
    }
}

extension Collection<VMGroupActionResult> {
    /// The VMs the action concerned and left undone, in order.
    public var undone: [VMGroupActionResult] { filter(\.outcome.isUndone) }

    /// One line per VM in ``undone``, saying why `action` left it undone,
    /// naming verbs in `vocabulary`.
    public func undoneMessage(for action: VMGroupAction, in vocabulary: VMVerbVocabulary) -> String {
        undone.map { $0.line(for: action, in: vocabulary) }.joined(separator: "\n")
    }
}

/// What a group action did to one VM.
public struct VMGroupActionResult: Codable, Sendable, Hashable {
    /// The VM, as it stood once the action was done with it.
    public let vm: VMSummary
    /// What happened to it.
    public let outcome: VMGroupActionOutcome

    /// Pairs one VM with what happened to it.
    public init(vm: VMSummary, outcome: VMGroupActionOutcome) {
        self.vm = vm
        self.outcome = outcome
    }

    /// What the group's `action` did to this VM, or why it did not, in one
    /// line naming verbs in `vocabulary`.
    public func line(for action: VMGroupAction, in vocabulary: VMVerbVocabulary) -> String {
        let name = vm.name
        switch outcome {
        case .done(.resume):
            return "Resumed \(name)"
        case .done(.suspend):
            return "Suspended \(name)"
        case .done(.stop):
            return "Asked \(name) to shut down"
        case .done(.restart):
            return "Restarted \(name)"
        case .done:
            return "Started \(name)"
        case .passedOver(.state(let standing)):
            return "Skipped \(name): it is \(standing)."
        case .passedOver(.refused(let error)):
            return "Skipped \(name): \(error.message(in: vocabulary))"
        case .passedOver(.guestSetup):
            return "Skipped \(name): its first start sets up its guest, which a group never begins."
                + (vocabulary.name(of: .start).map { " To begin it, use \($0) on \(name) alone." } ?? "")
        case .passedOver(.cancelled):
            return "Skipped \(name): the \(action.rawValue) was cancelled before its turn."
        case .passedOver(.removed):
            return "Skipped \(name): it left the library before its turn."
        case .passedOver(.leftGroup):
            return "Skipped \(name): it was no longer in the group when its turn came."
        case .needsAnswer(let verb, let question):
            // Every other question's own words already say where it is answered.
            let answer =
                if case .confirmationRequired = question, let named = vocabulary.name(of: verb) {
                    " To answer, use \(named) on \(name) alone."
                } else {
                    ""
                }
            return "Skipped \(name): \(question.message(in: vocabulary))\(answer)"
        case .failed(let error):
            return "Couldn\u{2019}t \(action.rawValue) \(name): \(error.message(in: vocabulary))"
        }
    }
}

/// What happened to one VM in a group action.
public enum VMGroupActionOutcome: Codable, Sendable, Hashable {
    /// `verb` ran to completion on the VM: a start, a resume, a suspend, a
    /// request to shut down, or a restart.
    case done(verb: VMVerb)
    /// The action does not concern the VM, for `reason`, and asked nothing of
    /// it.
    case passedOver(reason: PassOver)
    /// The VM's own verb `verb` asks a question first — a confirmation or its
    /// account's password — which a group action asks nobody. `question` is that refusal.
    case needsAnswer(verb: VMVerb, question: CommandErrorDTO)
    /// The verb was tried and did not complete.
    case failed(error: CommandErrorDTO)

    /// Why an action does not concern a VM.
    public enum PassOver: Codable, Sendable, Hashable {
        /// The state the action was decided against is not one it acts on:
        /// the VM is already where the action would take it, or somewhere the
        /// action does not reach from. `standing` is that state as it reads
        /// after "is" in a sentence.
        case state(standing: String)
        /// Something other than its state refuses it — work in flight, the app
        /// quitting — and `error` is what its own verb would answer.
        case refused(error: CommandErrorDTO)
        /// Starting it would begin the guest setup it still owes — a macOS
        /// install or an installer download — which a group never begins.
        case guestSetup
        /// The caller cancelled the action before the VM's turn came.
        case cancelled
        /// The VM left the library after the action began and before its turn
        /// came; the summary is the last this copy knew of it.
        case removed
        /// The VM had left the set the run acts on when its turn came, though
        /// it was in it when the run began.
        case leftGroup

        private enum CodingKeys: String, CodingKey {
            case state, refused
        }

        private enum StateKeys: String, CodingKey {
            case standing
        }

        private enum RefusedKeys: String, CodingKey {
            case error
        }

        /// The name a reason carrying nothing codes as, `nil` for one carrying
        /// data.
        private var bareName: String? {
            switch self {
            case .guestSetup: "guestSetup"
            case .cancelled: "cancelled"
            case .removed: "removed"
            case .leftGroup: "leftGroup"
            case .state, .refused: nil
            }
        }

        /// Reads the shape ``encode(to:)`` writes.
        public init(from decoder: Decoder) throws {
            if let name = try? decoder.singleValueContainer().decode(String.self) {
                guard
                    let reason = [Self.guestSetup, .cancelled, .removed, .leftGroup]
                        .first(where: { $0.bareName == name })
                else {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(
                            codingPath: decoder.codingPath, debugDescription: "\(name) names no reason"))
                }
                self = reason
                return
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if container.contains(.state) {
                let state = try container.nestedContainer(keyedBy: StateKeys.self, forKey: .state)
                self = .state(standing: try state.decode(String.self, forKey: .standing))
                return
            }
            let refused = try container.nestedContainer(keyedBy: RefusedKeys.self, forKey: .refused)
            self = .refused(error: try refused.decode(CommandErrorDTO.self, forKey: .error))
        }

        /// Writes a reason carrying nothing as its bare name — `"guestSetup"`,
        /// `"cancelled"`, `"removed"`, `"leftGroup"` — ``state(standing:)`` as
        /// `{"state": {"standing": …}}`, and ``refused(error:)`` as
        /// `{"refused": {"error": …}}`.
        public func encode(to encoder: Encoder) throws {
            switch self {
            case .state(let standing):
                var container = encoder.container(keyedBy: CodingKeys.self)
                var state = container.nestedContainer(keyedBy: StateKeys.self, forKey: .state)
                try state.encode(standing, forKey: .standing)
            case .refused(let error):
                var container = encoder.container(keyedBy: CodingKeys.self)
                var refused = container.nestedContainer(keyedBy: RefusedKeys.self, forKey: .refused)
                try refused.encode(error, forKey: .error)
            case .guestSetup, .cancelled, .removed, .leftGroup:
                var container = encoder.singleValueContainer()
                try container.encode(bareName)
            }
        }
    }

    /// Whether the action concerned the VM and left it undone.
    public var isUndone: Bool {
        switch self {
        case .needsAnswer, .failed: true
        case .done, .passedOver: false
        }
    }
}
