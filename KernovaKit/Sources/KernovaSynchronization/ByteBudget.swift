/// A byte limit that several landings draw on together: each charges what it lands through an ``Account`` of
/// its own, and what an account charged returns to the budget unless the account keeps it.
///
/// The limit is read each time it is needed, so the budget follows a limit that moves: raised, there is that much
/// more room; lowered under what the accounts hold, there is none until enough returns.
///
/// Budgets compare by identity.
public final class ByteBudget: Sendable, Equatable {
    private let limitNow: @Sendable () -> UInt64
    private let spent = Locked<UInt64>(0)

    /// A budget of the bytes `limit` returns each time it is read, none spent.
    public init(limit: @escaping @Sendable () -> UInt64) {
        limitNow = limit
    }

    /// The most bytes every kept and open account may hold together, as it stands now.
    public var limit: UInt64 { limitNow() }

    /// The bytes its accounts hold.
    public var held: UInt64 { spent.withLock { $0 } }

    /// The bytes its accounts may still charge: the limit now, less what they hold.
    public var remaining: UInt64 { standing.remaining }

    /// The limit as it stands now and ``remaining`` under it, from one read of the limit.
    public var standing: (limit: UInt64, remaining: UInt64) {
        let limit = limit
        return (limit, spent.withLock { Self.room(under: limit, holding: $0) })
    }

    private static func room(under limit: UInt64, holding spent: UInt64) -> UInt64 {
        limit > spent ? limit - spent : 0
    }

    /// A fresh account, holding nothing.
    public func account() -> Account { Account(self) }

    /// Whether `lhs` and `rhs` are one budget.
    public static func == (lhs: ByteBudget, rhs: ByteBudget) -> Bool { lhs === rhs }

    private func take(_ bytes: UInt64) -> Bool {
        let limit = limit
        return spent.withLock { spent in
            guard bytes <= Self.room(under: limit, holding: spent) else { return false }
            spent += bytes
            return true
        }
    }

    private func give(_ bytes: UInt64) {
        spent.withLock { $0 -= bytes }
    }

    /// One landing's draw on a budget. What it charged returns to the budget when ``giveBack()`` runs or the
    /// account is released, unless ``keep()`` made it the budget's for good.
    public final class Account: Sendable {
        private struct State {
            var charged: UInt64 = 0
            var kept = false
        }

        /// The budget it draws on.
        public let budget: ByteBudget
        private let state = Locked(State())

        fileprivate init(_ budget: ByteBudget) {
            self.budget = budget
        }

        deinit { giveBack() }

        /// Charges `bytes` more, or nothing when the budget has fewer left.
        ///
        /// - Returns: whether it charged them.
        public func charge(_ bytes: UInt64) -> Bool {
            state.withLock { state in
                guard !state.kept, budget.take(bytes) else { return false }
                state.charged += bytes
                return true
            }
        }

        /// Makes what it charged the budget's for good: nothing it holds returns, and it charges no more.
        public func keep() {
            state.withLock { $0.kept = true }
        }

        /// Returns what it charged to the budget, unless it was kept.
        public func giveBack() {
            let returned = state.withLock { state -> UInt64 in
                guard !state.kept else { return 0 }
                defer { state.charged = 0 }
                return state.charged
            }
            if returned > 0 { budget.give(returned) }
        }
    }
}
