import Foundation
import KernovaAgentCore
import KernovaAgentHost
import KernovaAgentRuntime
import KernovaCommandModel
import KernovaTestSupport
import KernovaWire
import Testing

@testable import KernovaCore
@testable import KernovaCoreTestSupport

/// What `VMInstance`'s lifecycle drives its agent hub to do, seen through a
/// probe standing in for the hub's connections and transport.
@MainActor
@Suite("VMInstance agent hub", .caseScoped)
struct VMInstanceAgentHubTests {
    // MARK: The state table

    /// What the host has heard of one agent scope, as the state table's rows name it.
    enum History: CaseIterable, Sendable {
        /// No agent of the scope has connected on this VM.
        case none
        /// One connected in an earlier run, and none has this session.
        case earlierRun
        /// One connected this session and is connected now.
        case connected
        /// One connected this session and left having installed an update, to relaunch into it.
        case relaunching
        /// One connected this session and left with nothing announced: a logout, crash, uninstall or
        /// shutdown, which the host sees alike.
        case left
    }

    /// When the agents are read.
    enum Moment: CaseIterable, Sendable {
        /// The guest runs, within every allowance.
        case withinGrace
        /// The guest runs, and every allowance, the rollback window included, has run out.
        case pastGrace
        /// The session booted into Recovery, which runs no agent.
        case recovery
    }

    /// One row of the state table: a "Just for me" install where `system` is `.none`, a "For everyone" one
    /// otherwise.
    struct Row: Sendable, CustomTestStringConvertible {
        var guestOS: VMGuestOS
        var login: History
        var system: History
        var moment: Moment

        var testDescription: String { "\(guestOS), session agent \(login), system service \(system), \(moment)" }
    }

    /// Every row: a Recovery session has none connect, so it has only rows of agents seen before it.
    nonisolated static let rows: [Row] = VMGuestOS.allCases.flatMap { guestOS in
        History.allCases.flatMap { login in
            History.allCases.flatMap { system in
                Moment.allCases.compactMap { moment in
                    let seenThisSession = [login, system].contains { ![.none, .earlierRun].contains($0) }
                    guard moment != .recovery || !seenThisSession else { return nil }
                    return Row(guestOS: guestOS, login: login, system: system, moment: moment)
                }
            }
        }
    }

    /// What every surface reads for `row`, worked out from the rule: each agent reads as the host last
    /// heard it, and progress shows only for what the host knows is under way and ends on its own — an
    /// update's relaunch until the rollback window passes, or the wait for an agent the host expects (one
    /// seen in an earlier run and not yet in this one, or a system service it has seen) until the grace
    /// passes and it warns. A session agent that connected this session is never expected back.
    static func expected(_ row: Row) -> (status: VMAgentStatus, lines: [VMAgentRole: VMAgentLineStatus]) {
        let past = row.moment == .pastGrace
        let expected =
            row.moment != .recovery && (row.login == .earlierRun || ![.none, .connected].contains(row.system))
        func line(_ history: History, expectedBack: Bool) -> VMAgentLineStatus? {
            switch history {
            case .none: nil
            case .earlierRun: past ? .expectedMissing : nil
            case .connected: .current
            case .relaunching where !past: .updating
            case .relaunching, .left: past && expectedBack ? .expectedMissing : .disconnected
            }
        }
        let lines = [
            VMAgentRole.session: line(row.login, expectedBack: false),
            .system: line(row.system, expectedBack: true),
        ].compactMapValues(\.self)
        let histories = [row.login, row.system]
        let status: VMAgentStatus =
            if past && expected {
                .agent(.expectedMissing)
            } else if !past && histories.contains(.relaunching) {
                .agent(.updating)
            } else if histories.contains(.connected) {
                .agent(.current)
            } else if expected {
                .agent(.connecting)
            } else if histories.contains(.relaunching) || histories.contains(.left) {
                .agent(.disconnected)
            } else {
                .waiting
            }
        return (status, lines)
    }

    @Test("Every surface reads each row of the state table as the rule works it out", arguments: rows)
    func stateTable(_ row: Row) async throws {
        let instance = Self.instance(
            guestOS: row.guestOS, session: row.login == .earlierRun ? "0.9" : nil,
            system: row.system == .earlierRun ? "0.9" : nil, bootedIntoRecovery: row.moment == .recovery)
        defer { instance.sessionContext?.cancelAgentAbsenceWatchdog() }
        instance.agentAbsenceGrace = .seconds(3600)
        let updating = PeerSummary.Standing.outdated(offeredVersionLabel: "1.1", update: .updating)
        var connected: [PeerSummary] = []
        var gone: [(PeerSummary, relaunching: Bool)] = []
        for (history, role) in [(row.login, PeerRole.sessionPeer), (row.system, .systemPeer)] {
            var peer = Self.peer(role == .systemPeer ? 2 : 1, role: role, standing: .current)
            peer.os = row.guestOS == .macOS ? .macOS : .linux
            switch history {
            case .none, .earlierRun: continue
            case .connected: connected.append(peer)
            case .relaunching:
                peer.standing = updating
                gone.append((peer, relaunching: true))
            case .left: gone.append((peer, relaunching: false))
            }
        }
        instance.publishAgentHubSnapshotForTesting(Self.snapshot(connected + gone.map(\.0)))
        instance.publishAgentHubSnapshotForTesting(Self.snapshot(connected, away: gone))
        if row.moment == .pastGrace {
            instance.agentAbsenceGrace = .seconds(-UpdateRollbackPolicy.latestRevertSeconds)
        }
        instance.startAgentAbsenceWatch()
        if row.moment == .pastGrace { try await instance.agentAbsenceTimerForTesting?.joined() }

        let expected = Self.expected(row)
        #expect(instance.agentPresentation?.status.kind == expected.status)
        let lines = VMCommandCore.agentLines(of: instance)
        #expect(Dictionary(lines.map { ($0.role, $0.status) }) { first, _ in first } == expected.lines)
        #expect(lines.count == expected.lines.count)
    }

    private static func peer(
        _ handle: UInt64, role: PeerRole = .sessionPeer, version: String = "1.0", standing: PeerSummary.Standing
    ) -> PeerSummary {
        PeerSummary(
            handle: PeerHandle(rawValue: handle), role: role, scope: role == .systemPeer ? .system : .user,
            os: .linux, sessionID: "2", userName: role == .systemPeer ? "" : "pbear", console: .on,
            versionLabel: version, standing: standing, isResponsive: true)
    }

    /// The snapshot of `peers` connected and `away` gone, the newest gone first, each gone now.
    private static func snapshot(
        _ peers: [PeerSummary], away: [(PeerSummary, relaunching: Bool)] = []
    ) -> AgentHubSnapshot {
        let count = UInt64(away.count)
        return snapshot(
            peers,
            away: away.enumerated().map {
                Self.away($0.element.0, relaunching: $0.element.relaunching, order: count - UInt64($0.offset))
            })
    }

    /// The snapshot of `peers` connected and `away` gone.
    private static func snapshot(_ peers: [PeerSummary], away: [AwayPeer]) -> AgentHubSnapshot {
        AgentHubSnapshot(peers: peers, features: FeatureStatus.merge([]), away: away)
    }

    /// `peer`, gone at `since`.
    private static func away(
        _ peer: PeerSummary, relaunching: Bool = false, order: UInt64, since: CoreInstant = SystemScheduler().now
    ) -> AwayPeer {
        AwayPeer(summary: peer, relaunching: relaunching, order: order, since: since)
    }

    /// A running Linux instance with its hub attached, whose configuration remembers `session` and `system`
    /// agent versions.
    private static func linuxInstance(session: String? = nil, system: String? = nil) -> VMInstance {
        instance(guestOS: .linux, session: session, system: system)
    }

    /// A running `guestOS` instance with its hub attached, whose configuration remembers `session` and
    /// `system` agent versions, in a session booted into Recovery when `bootedIntoRecovery`.
    private static func instance(
        guestOS: VMGuestOS, session: String? = nil, system: String? = nil, bootedIntoRecovery: Bool = false
    ) -> VMInstance {
        let probe = AgentHubProbe()
        let instance = VMInstanceFixture.make(
            guestOS: guestOS, phase: .running(sessionID: UUID()), agentConnector: probe
        ) { config in
            config.lastSeenAgentVersion = session
            config.lastSeenSystemAgentVersion = system
        }
        instance.beginSessionContextForTesting(bootedIntoRecovery: bootedIntoRecovery)
        instance.attachAgentTransport(probe)
        return instance
    }

    // MARK: Cold boot and the login screen

    @Test("The window and `kernova info` list the same agents in the same order, each with its wire status")
    func windowAndInfoAgree() async throws {
        let instance = Self.linuxInstance(system: "1.0")
        instance.agentAbsenceGrace = .milliseconds(10)
        instance.startAgentAbsenceWatch()
        try await instance.agentAbsenceTimerForTesting?.joined()
        #expect(instance.warnedMissingAgents.map(\.scope) == [.system])
        defer { instance.sessionContext?.cancelAgentAbsenceWatchdog() }

        instance.agentAbsenceGrace = .seconds(60)
        var erin = Self.peer(4, standing: .current)
        erin.userName = "erin"
        var alice = Self.peer(1, version: "0.9", standing: .outdated(offeredVersionLabel: "1.0", update: .updating))
        alice.userName = "alice"
        var bob = Self.peer(2, standing: .current)
        bob.userName = "bob"
        let system = Self.peer(3, role: .systemPeer, standing: .current)
        instance.publishAgentHubSnapshotForTesting(
            Self.snapshot(
                [erin, Self.peer(5, standing: .current)],
                away: [(bob, relaunching: false), (alice, relaunching: true), (system, relaunching: false)]))
        #expect(instance.warnedMissingAgents.map(\.scope) == [.system])

        // The system scope's line stands in place of its away one.
        #expect(
            instance.agentPresentation?.windowLines == [
                .init(title: "Session agent — erin", state: "Up to date"),
                .init(title: "Session agent — pbear", state: "Up to date"),
                .init(title: "Session agent — bob", state: "Disconnected"),
                .init(title: "Session agent — alice", state: "Updating\u{2026}"),
                .init(title: "System service", state: "Didn\u{2019}t reconnect"),
            ])
        #expect(
            VMCommandCore.agentLines(of: instance) == [
                VMAgentLine(role: .session, user: "erin", version: "1.0", status: .current),
                VMAgentLine(role: .session, user: "pbear", version: "1.0", status: .current),
                VMAgentLine(role: .session, user: "bob", version: "1.0", status: .disconnected),
                VMAgentLine(role: .session, user: "alice", version: "0.9", status: .updating),
                VMAgentLine(role: .system, user: nil, version: "1.0", status: .expectedMissing),
            ])
    }
}
