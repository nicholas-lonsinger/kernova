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
        /// One connected this session while updating itself, and left: the relaunch into the update it installed.
        case leftUpdating
        /// One connected this session and left otherwise: a logout, crash, uninstall or shutdown, which the host
        /// sees alike.
        case left
    }

    /// One row of the state table: a "Just for me" install where `system` is `.none`, a "For everyone" one
    /// otherwise.
    struct Row: Sendable, CustomTestStringConvertible {
        var entry: Entry
        var guestOS: VMGuestOS
        var login: History
        var system: History

        var testDescription: String {
            "\(entry), \(guestOS), session agent \(login), system service \(system)"
        }

        /// This row as it stands before any agent connects this session.
        var opening: Row {
            func before(_ history: History) -> History { history == .earlierRun ? .earlierRun : .none }
            return Row(entry: entry, guestOS: guestOS, login: before(login), system: before(system))
        }
    }

    /// Every row. A Recovery boot is macOS only.
    nonisolated static let rows: [Row] = Entry.allCases.flatMap { entry in
        VMGuestOS.allCases.flatMap { guestOS in
            History.allCases.flatMap { login in
                History.allCases.compactMap { system in
                    guard entry != .boot(recovery: true) || guestOS == .macOS else { return nil }
                    return Row(entry: entry, guestOS: guestOS, login: login, system: system)
                }
            }
        }
    }

    /// What every surface reads for `row`, worked out from the rule: a session booted into Recovery, whose guest
    /// runs no agent until it restarts into macOS, has no agent surface until an agent connects in it. From then
    /// on, as in every other session, only what the host holds now counts: each agent connected reads its
    /// standing, each that left this session reads disconnected whatever it was doing as it left, and the status
    /// is a connected agent's, else disconnected once one has left, else waiting. An agent heard in an earlier
    /// run counts for nothing.
    static func expected(_ row: Row) -> (status: VMAgentStatus?, lines: [VMAgentRole: VMAgentLineStatus]) {
        let histories = [row.login, row.system]
        let heardThisSession = histories.contains { ![.none, .earlierRun].contains($0) }
        guard row.entry != .boot(recovery: true) || heardThisSession else { return (nil, [:]) }
        func line(_ history: History) -> VMAgentLineStatus? {
            switch history {
            case .none, .earlierRun: nil
            case .connected: .current
            case .leftUpdating, .left: .disconnected
            }
        }
        let lines = [VMAgentRole.session: line(row.login), .system: line(row.system)].compactMapValues(\.self)
        let status: VMAgentStatus =
            if histories.contains(.connected) {
                .agent(.current)
            } else if heardThisSession {
                .agent(.disconnected)
            } else {
                .waiting
            }
        return (status, lines)
    }

    /// Drives each row the way production does — the bring-up, the pause and the resume through the VM's own
    /// operations, and the agents through published hub snapshots — and reads the status at each step: what the
    /// bring-up shows is what the running guest shows until an agent connects, and what a paused guest shows is
    /// what it shows once resumed.
    @Test("Every surface reads each row of the state table as the rule works it out", arguments: rows)
    func stateTable(_ row: Row) async throws {
        let (instance, probe) = Self.instance(
            guestOS: row.guestOS, lifecycle: row.entry.restingLifecycle,
            session: row.login == .earlierRun ? "0.9" : nil,
            system: row.system == .earlierRun ? "0.9" : nil)
        let readings = Readings()

        try await Self.bringUp(instance, probe, row.entry, readings)
        if row.entry == .hotResume {
            Self.publishHistories(of: row, to: instance)
            try await instance.activity.perform(.pausing) { context in
                try await context.pauseGuest(MockSnapshotSession(guestState: .running))
                return .rest(.live, ())
            }
            readings.beforeRunning = instance.agentPresentation?.status.kind
            try await instance.activity.perform(.resuming) { context in
                try await context.resumeGuest(MockSnapshotSession(guestState: .paused))
                return .rest(.live, ())
            }
        }
        let atRunning = instance.agentPresentation?.status.kind

        // A paused guest has heard its agents already; a bring-up has heard none this session.
        let before = Self.expected(row.entry == .hotResume ? row : row.opening)
        #expect(readings.beforeRunning == before.status)
        #expect(atRunning == before.status)

        Self.publishHistories(of: row, to: instance)

        let expected = Self.expected(row)
        #expect(instance.agentPresentation?.status.kind == expected.status)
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
            _ = instance.beginSessionContext(context, bootedWithoutAgents: recovery)
            try await context.operation.executingGuest { _ in context.bindSessionForTesting(UUID()) }
            instance.attachAgentTransport(probe)
            // The hub's first snapshot under this transport, which a later
            // one published here must not be overtaken by.
            try await waitForChange { instance.agentHubSnapshot.attachment != nil }
            readings.beforeRunning = instance.agentPresentation?.status.kind
        }
        switch entry {
        case .boot(let recovery):
            try await instance.activity.launchStartGuest(.starting(recovery: recovery)) { context in
                try await body(context.bringUp, recovery)
                return .rest(.live, ())
            }.resolved()
        case .hotResume:
            try await instance.activity.launchStartGuest(.starting(recovery: false)) { context in
                try await body(context.bringUp, false)
                return .rest(.live, ())
            }.resolved()
        case .restore(revert: false):
            try VMInstanceFixture.writeSaveFile(for: instance)
            try await instance.activity.launchStartGuest(.restoringSavedState) { context in
                try await body(context.bringUp, false)
                return .rest(.live, ())
            }.resolved()
        case .restore(revert: true):
            try await instance.activity.launchRevert(to: Self.warmSnapshot, resumesAfter: true) { context in
                // As the revert installs the snapshot's saved state before it resumes it.
                try VMInstanceFixture.writeSaveFile(for: instance)
                try await body(context.bringUp, false)
                return .rest(.live, ())
            }.resolved()
        }
    }

    /// Lands `row`'s agents as the hub publishes them: each that connects this session connects, then each that
    /// left goes away.
    private static func publishHistories(of row: Row, to instance: VMInstance) {
        let updating = PeerSummary.Standing.outdated(offeredVersionLabel: "1.1", update: .updating)
        var connected: [PeerSummary] = []
        var gone: [PeerSummary] = []
        for (history, role) in [(row.login, PeerRole.sessionPeer), (row.system, .systemPeer)] {
            var peer = Self.peer(role == .systemPeer ? 2 : 1, role: role, standing: .current)
            peer.os = row.guestOS == .macOS ? .macOS : .linux
            switch history {
            case .none, .earlierRun: continue
            case .connected: connected.append(peer)
            case .leftUpdating:
                peer.standing = updating
                gone.append(peer)
            case .left: gone.append(peer)
            }
        }
        instance.publishAgentHubSnapshotForTesting(Self.snapshot(connected + gone))
        instance.publishAgentHubSnapshotForTesting(Self.snapshot(connected, away: gone))
    }

    private static let warmSnapshot = VMSnapshot(name: "Warm", macAddress: nil)

    private static func peer(
        _ handle: UInt64, role: PeerRole = .sessionPeer, version: String = "1.0", standing: PeerSummary.Standing
    ) -> PeerSummary {
        PeerSummary(
            handle: PeerHandle(rawValue: handle), role: role, scope: role == .systemPeer ? .system : .user,
            os: .linux, sessionID: "2", userName: role == .systemPeer ? "" : "pbear", console: .on,
            versionLabel: version, standing: standing)
    }

    /// The snapshot of `peers` connected and `away` gone, the newest gone first.
    private static func snapshot(_ peers: [PeerSummary], away: [PeerSummary] = []) -> AgentHubSnapshot {
        AgentHubSnapshot(peers: peers, features: FeatureStatus.merge([]), away: away)
    }

    /// A `guestOS` instance placed at `lifecycle`, holding the warm snapshot a revert resumes, whose configuration
    /// remembers `session` and `system` agent versions, and the probe that stands in for its agent transport.
    private static func instance(
        guestOS: VMGuestOS, lifecycle: VMLifecycle, session: String? = nil, system: String? = nil
    ) -> (VMInstance, AgentHubProbe) {
        let probe = AgentHubProbe()
        let instance = VMInstanceFixture.make(
            guestOS: guestOS, lifecycle: lifecycle, snapshots: VMSnapshotManifest(snapshots: [warmSnapshot]),
            agentConnector: probe
        ) { config in
            config.lastSeenAgentVersion = session
            config.lastSeenSystemAgentVersion = system
        }
        return (instance, probe)
    }

    // MARK: The lines

    @Test("The window and `kernova info` list the same agents in the same order, each with its wire status")
    func windowAndInfoAgree() {
        let (instance, probe) = Self.instance(guestOS: .linux, lifecycle: .running(sessionID: UUID()))
        instance.beginSessionContextForTesting()
        instance.attachAgentTransport(probe)

        var erin = Self.peer(4, standing: .current)
        erin.userName = "erin"
        var alice = Self.peer(1, version: "0.9", standing: .outdated(offeredVersionLabel: "1.0", update: .updating))
        alice.userName = "alice"
        var bob = Self.peer(2, standing: .current)
        bob.userName = "bob"
        let system = Self.peer(3, role: .systemPeer, standing: .current)
        instance.publishAgentHubSnapshotForTesting(
            Self.snapshot([erin, Self.peer(5, standing: .current)], away: [bob, alice, system]))

        #expect(
            instance.agentPresentation?.windowLines == [
                .init(title: "Session agent — erin", state: "Up to date"),
                .init(title: "Session agent — pbear", state: "Up to date"),
                .init(title: "Session agent — bob", state: "Disconnected"),
                .init(title: "Session agent — alice", state: "Disconnected"),
                .init(title: "System service", state: "Disconnected"),
            ])
        #expect(
            VMCommandCore.agentLines(of: instance) == [
                VMAgentLine(role: .session, user: "erin", version: "1.0", status: .current),
                VMAgentLine(role: .session, user: "pbear", version: "1.0", status: .current),
                VMAgentLine(role: .session, user: "bob", version: "1.0", status: .disconnected),
                VMAgentLine(role: .session, user: "alice", version: "0.9", status: .disconnected),
                VMAgentLine(role: .system, user: nil, version: "1.0", status: .disconnected),
            ])
    }
}

extension VMInstanceAgentHubTests.Entry: Equatable {}

extension VMInstanceAgentHubTests.Entry {
    /// Where the VM rests before the bring-up: suspended for a Start or Resume of a saved state, stopped
    /// otherwise.
    var restingLifecycle: VMLifecycle { self == .restore(revert: false) ? .suspended : .stopped }
}
