import Foundation

/// The starts owed to library rows by work outside the VM's own activity — the
/// start a create owes the VM it writes, and the one a group start's run owes
/// each member until that member's turn — by row identifier, each counted
/// until it is decided: taken, refused, passed over or withdrawn.
///
/// A start the VM's activity owes itself — a follow-up queued on it, or a boot
/// owed to its session's end — is the activity's
/// (``VMActivity/hasGuestLiveOrQueued``).
@MainActor
@Observable
final class VMOwedStarts {
    /// How many undecided starts each row is owed.
    fileprivate var owed: [UUID: Int] = [:]

    /// Whether the row `id` names is owed a start nothing has decided yet.
    func isOwed(_ id: UUID) -> Bool { owed[id] != nil }

    /// Owes a start to each row `ids` names, from this step until the claim
    /// decides or withdraws it.
    func claim(_ ids: [UUID]) -> Claim { Claim(ids, in: self) }

    /// Runs `body` owing a start to each row `ids` names, which `body` decides
    /// through the claim it is handed; every start still owed when `body`
    /// returns is withdrawn then, so none outlives the run that owes it.
    func owing<T>(_ ids: [UUID], _ body: (Claim) async -> T) async -> T {
        let claim = claim(ids)
        defer { claim.withdrawAll() }
        return await body(claim)
    }

    /// The starts one holder owes, each counted until the holder decides or
    /// withdraws it.
    @MainActor
    final class Claim {
        private weak var ledger: VMOwedStarts?
        private var pending: [UUID]

        fileprivate init(_ ids: [UUID], in ledger: VMOwedStarts) {
            self.ledger = ledger
            pending = ids
            for id in ids { ledger.owed[id, default: 0] += 1 }
        }

        /// Runs `decision`, the step that decides the start owed to `id`, and
        /// stops owing that start in the same step.
        func decide<T>(_ id: UUID, _ decision: () throws -> T) rethrows -> T {
            defer { withdraw(id) }
            return try decision()
        }

        /// Withdraws every start still owed.
        func withdrawAll() {
            for id in pending { withdraw(id) }
        }

        private func withdraw(_ id: UUID) {
            guard let index = pending.firstIndex(of: id) else { return }
            pending.remove(at: index)
            guard let ledger, let count = ledger.owed[id] else { return }
            ledger.owed[id] = count > 1 ? count - 1 : nil
        }
    }
}
