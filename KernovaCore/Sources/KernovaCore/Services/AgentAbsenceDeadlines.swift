import KernovaAgentCore
import KernovaAgentHost
import KernovaCommandModel

/// One absence the agent absence watchdog waits out, and when it stops waiting.
package struct AgentAbsence: Equatable, Sendable {
    /// What is absent.
    package enum Subject: Hashable, Sendable {
        /// An away peer of the hub's snapshot relaunching into an update, by its ``AwayPeer/order``: at the
        /// deadline its relaunch lapses, and it reads as any other away peer.
        case relaunch(order: UInt64)
        /// A scope the session waits for: at the deadline it warns.
        case scope(GuestAgentScope)
    }

    package var subject: Subject
    /// On the platform's monotonic timeline (`SystemScheduler`), as ``AwayPeer/since`` is.
    package var deadline: CoreInstant
}

/// When each absence of a VM's guest agents stops being waited for: a pure function of what is absent now,
/// so evaluating it again never moves a deadline.
package enum AgentAbsenceDeadlines {
    /// The absences still waited for, each with its deadline: its effective start — its own start, never
    /// earlier than `floor`, the moment absences count from (``VMSessionContext/agentAbsenceFloor``) — plus its
    /// allowance.
    ///
    /// - An away peer relaunching into an update, not in `lapsed`, starts at its ``AwayPeer/since``.
    /// - A scope in `awaited` starts at the `since` of the newest away peer of that scope, lapsed or not, and
    ///   at `floor` with none.
    ///
    /// The allowance is `grace`, and for a relaunch the rollback window on top, since the guest reverts a new
    /// version that never connects only that late (``UpdateRollbackPolicy``).
    package static func pending(
        awaited: [GuestAgentScope], away: [AwayPeer], floor: CoreInstant, grace: Duration, lapsed: Set<UInt64>
    ) -> [AgentAbsence] {
        func deadline(since: CoreInstant, relaunching: Bool) -> CoreInstant {
            let allowance = relaunching ? grace + .seconds(UpdateRollbackPolicy.latestRevertSeconds) : grace
            return max(since, floor).advanced(by: CoreDuration(allowance))
        }
        let relaunches = away.filter { $0.relaunching && !lapsed.contains($0.order) }.map { peer in
            AgentAbsence(
                subject: .relaunch(order: peer.order), deadline: deadline(since: peer.since, relaunching: true))
        }
        let scopes = awaited.map { scope in
            let newest = away.filter { GuestAgentScope(of: $0.summary) == scope }.max { $0.order < $1.order }
            return AgentAbsence(
                subject: .scope(scope),
                deadline: deadline(since: newest?.since ?? floor, relaunching: newest?.relaunching ?? false))
        }
        return relaunches + scopes
    }
}

extension CoreDuration {
    /// `duration`, to the nanosecond, saturating.
    package init(_ duration: Duration) {
        let (seconds, attoseconds) = duration.components
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        let (total, sumOverflow) = whole.addingReportingOverflow(attoseconds / 1_000_000_000)
        self.init(nanoseconds: overflow || sumOverflow ? (seconds < 0 ? .min : .max) : total)
    }
}

extension GuestAgentScope {
    /// The scope `peer` is an agent of.
    package init(of peer: PeerSummary) {
        self = peer.role == .systemPeer ? .system : .login
    }
}
