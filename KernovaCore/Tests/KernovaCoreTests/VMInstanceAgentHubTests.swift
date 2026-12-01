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

    /// How the session came to run.
    enum Entry: CaseIterable, Sendable, CustomStringConvertible {
        /// A cold start, into macOS Recovery when `recovery` — a host Restart's start among them, which begins a
        /// new session as any start does.
        case boot(recovery: Bool)
        /// A hot resume of a session that started cold and was paused while it ran.
        case hotResume
        /// A restore of a saved state: a Start or Resume, or, when `revert`, a revert that resumes a warm
        /// snapshot.
        case restore(revert: Bool)

        static let allCases: [Entry] = [
            .boot(recovery: false), .boot(recovery: true), .hotResume, .restore(revert: false), .restore(revert: true),
        ]

        var description: String {
            switch self {
            case .boot(let recovery): recovery ? "Recovery boot" : "boot"
            case .hotResume: "hot resume"
            case .restore(let revert): revert ? "revert" : "restore"
            }
        }
    }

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

    /// When the agents are read, once the guest runs.
    enum Moment: CaseIterable, Sendable {
        /// Within every allowance.
        case withinGrace
        /// Every allowance, the rollback window included, has run out.
        case pastGrace
    }

    /// One row of the state table: a "Just for me" install where `system` is `.none`, a "For everyone" one
    /// otherwise.
    struct Row: Sendable, CustomTestStringConvertible {
        var entry: Entry
        var guestOS: VMGuestOS
        var login: History
        var system: History
        var moment: Moment

        var testDescription: String {
            "\(entry), \(guestOS), session agent \(login), system service \(system), \(moment)"
        }

        /// This row as it stands before any agent connects this session.
        var opening: Row {
            func before(_ history: History) -> History { history == .earlierRun ? .earlierRun : .none }
            return Row(
                entry: entry, guestOS: guestOS, login: before(login), system: before(system), moment: .withinGrace)
        }
    }

    /// Every row. A Recovery boot is macOS only.
    nonisolated static let rows: [Row] = Entry.allCases.flatMap { entry in
        VMGuestOS.allCases.flatMap { guestOS in
            History.allCases.flatMap { login in
                History.allCases.flatMap { system in
                    Moment.allCases.compactMap { moment in
                        guard entry != .boot(recovery: true) || guestOS == .macOS else { return nil }
                        return Row(entry: entry, guestOS: guestOS, login: login, system: system, moment: moment)
                    }
                }
            }
        }
    }

    /// What every surface reads for `row`, worked out from the rule: a session booted into Recovery, whose guest
    /// runs no agent until it restarts into macOS, has no agent surface until an agent connects in it. From then
    /// on, as in every other session, each agent reads as the host last heard it, and progress shows only for
    /// what the host knows is under way and ends on its own — an update's relaunch until the rollback window
    /// passes, or the wait for an agent the host expects (one seen in an earlier run and not yet in this one, or
    /// a system service it has seen) until the grace passes and it warns. A session agent that connected this
    /// session is never expected back.
    static func expected(_ row: Row) -> (status: VMAgentStatus?, lines: [VMAgentRole: VMAgentLineStatus]) {
        let histories = [row.login, row.system]
        let heardThisSession = histories.contains { ![.none, .earlierRun].contains($0) }
        guard row.entry != .boot(recovery: true) || heardThisSession else { return (nil, [:]) }
        let past = row.moment == .pastGrace
        let expected = row.login == .earlierRun || ![.none, .connected].contains(row.system)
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
        let status: VMAgentStatus =
            if past && expected {
                .agent(.expectedMissing)
            } else if !past && histories.contains(.relaunching) {
                .agent(.updating)
            } else if histories.contains(.connected) {
                .agent(.current)
            } else if expected {
                .connecting
            } else if histories.contains(.relaunching) || histories.contains(.left) {
                .agent(.disconnected)
            } else {
                .waiting
            }
        return (status, lines)
    }

    /// Drives each row the way production does — the bring-up, the pause and the resume through the VM's own
    /// operations, the agents through published hub snapshots, and the absence watchdog with long and negative
    /// allowances in place of elapsed time — and reads the status at each step: what the bring-up shows is what
    /// the running guest shows until an agent connects, and connecting never shows while the guest runs without
    /// the watchdog's timer armed.
    @Test("Every surface reads each row of the state table as the rule works it out", arguments: rows)
    func stateTable(_ row: Row) async throws {
        let (instance, probe) = Self.instance(
            guestOS: row.guestOS, phase: row.entry.restingPhase, session: row.login == .earlierRun ? "0.9" : nil,
            system: row.system == .earlierRun ? "0.9" : nil)
        defer { instance.sessionContext?.cancelAgentAbsenceWatchdog() }
        instance.agentAbsenceGrace = .seconds(3600)
        let readings = Readings()

        try await Self.bringUp(instance, probe, row.entry, readings)
        if row.entry == .hotResume {
            Self.publishHistories(of: row, to: instance)
            try await instance.activity.perform(.pausing) { _ in .rest(.live(.paused), ()) }
            readings.beforeRunning = instance.agentPresentation?.status.kind
            try await instance.activity.perform(.resuming) { _ in .rest(.live(.running), ()) }
        }
        let atRunning = instance.agentPresentation?.status.kind
        Self.expectArmedWhileConnecting(instance, "as the guest began running")

        // A paused guest has heard its agents already; a bring-up has heard none this session.
        let before = Self.expected(row.entry == .hotResume ? Row(from: row, at: .withinGrace) : row.opening)
        #expect(readings.beforeRunning == before.status)
        #expect(atRunning == before.status)

        if row.moment == .pastGrace {
            instance.agentAbsenceGrace = .seconds(-UpdateRollbackPolicy.latestRevertSeconds)
        }
        Self.publishHistories(of: row, to: instance)
        if row.moment == .pastGrace { try await instance.agentAbsenceTimerForTesting?.joined() }

        let expected = Self.expected(row)
        #expect(instance.agentPresentation?.status.kind == expected.status)
        Self.expectArmedWhileConnecting(instance, "once the agents were heard")
        let lines = VMCommandCore.agentLines(of: instance)
        #expect(Dictionary(lines.map { ($0.role, $0.status) }) { first, _ in first } == expected.lines)
        #expect(lines.count == expected.lines.count)
    }

    /// What a step of a row read before the guest ran.
    @MainActor
    private final class Readings {
        /// The status while the bring-up held the VM, or while the guest was paused.
        var beforeRunning: VMAgentStatus?
    }

    /// Brings `instance` up as `entry` does, its guest running once this returns: the session the bring-up
    /// begins is handed `probe` as its agent transport, the way the engine hands it the socket device's. Records
    /// the status the bring-up shows before its guest runs.
    private static func bringUp(
        _ instance: VMInstance, _ probe: AgentHubProbe, _ entry: Entry, _ readings: Readings
    ) async throws {
        let body: @MainActor (borrowing VMBringUpContext, Bool) async throws -> Void = { context, recovery in
            instance.beginSessionContext(context, bootedWithoutAgents: recovery)
            try await context.operation.executingGuest { _ in context.bindSessionForTesting(UUID()) }
            instance.attachAgentTransport(probe)
            readings.beforeRunning = instance.agentPresentation?.status.kind
        }
        switch entry {
        case .boot(let recovery):
            try await instance.activity.launchStartGuest(.starting(recovery: recovery)) { context in
                try await body(context.bringUp, recovery)
                return .rest(.live(.running), ())
            }.resolved()
        case .hotResume:
            try await instance.activity.launchStartGuest(.starting(recovery: false)) { context in
                try await body(context.bringUp, false)
                return .rest(.live(.running), ())
            }.resolved()
        case .restore(revert: false):
            try VMInstanceFixture.writeSaveFile(for: instance)
            try await instance.activity.launchStartGuest(.restoringSavedState) { context in
                try await body(context.bringUp, false)
                return .rest(.live(.running), ())
            }.resolved()
        case .restore(revert: true):
            try await instance.activity.launchRevert(to: Self.warmSnapshot, resumesAfter: true) { context in
                // As the revert installs the snapshot's saved state before it resumes it.
                try VMInstanceFixture.writeSaveFile(for: instance)
                try await body(context.bringUp, false)
                return .rest(.live(.running), ())
            }.resolved()
        }
    }

    /// Lands `row`'s agents as the hub publishes them: each that connects this session connects, then each that
    /// left goes away.
    private static func publishHistories(of row: Row, to instance: VMInstance) {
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
    }

    /// Expects the absence watchdog's timer armed whenever the status claims the session is connecting.
    private static func expectArmedWhileConnecting(
        _ instance: VMInstance, _ moment: String, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard instance.agentPresentation?.status.isConnecting == true else { return }
        #expect(instance.agentAbsenceTimerForTesting != nil, "connecting \(moment)", sourceLocation: sourceLocation)
    }

    private static let warmSnapshot = VMSnapshot(name: "Warm", macAddress: nil)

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

    /// A `guestOS` instance at `phase`, holding the warm snapshot a revert resumes, whose configuration
    /// remembers `session` and `system` agent versions, and the probe that stands in for its agent transport.
    private static func instance(
        guestOS: VMGuestOS, phase: VMLifecyclePhase, session: String? = nil, system: String? = nil
    ) -> (VMInstance, AgentHubProbe) {
        let probe = AgentHubProbe()
        let instance = VMInstanceFixture.make(
            guestOS: guestOS, phase: phase, snapshots: VMSnapshotManifest(snapshots: [warmSnapshot]),
            agentConnector: probe
        ) { config in
            config.lastSeenAgentVersion = session
            config.lastSeenSystemAgentVersion = system
        }
        return (instance, probe)
    }

    // MARK: Cold boot and the login screen

    @Test("The window and `kernova info` list the same agents in the same order, each with its wire status")
    func windowAndInfoAgree() async throws {
        let (instance, probe) = Self.instance(
            guestOS: .linux, phase: .running(sessionID: UUID()), system: "1.0")
        instance.beginSessionContextForTesting()
        defer { instance.sessionContext?.cancelAgentAbsenceWatchdog() }
        instance.agentAbsenceGrace = .milliseconds(10)
        instance.attachAgentTransport(probe)
        try await instance.agentAbsenceTimerForTesting?.joined()
        #expect(instance.warnedMissingAgents.map(\.scope) == [.system])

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

extension VMInstanceAgentHubTests.Entry: Equatable {}

extension VMInstanceAgentHubTests.Entry {
    /// Where the VM rests before the bring-up: suspended for a Start or Resume of a saved state, stopped
    /// otherwise.
    var restingPhase: VMLifecyclePhase { self == .restore(revert: false) ? .suspended : .stopped }
}

extension VMInstanceAgentHubTests.Row {
    /// `row` with its agents read at `moment`.
    init(from row: Self, at moment: VMInstanceAgentHubTests.Moment) {
        self = row
        self.moment = moment
    }
}
