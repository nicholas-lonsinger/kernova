import Foundation
import KernovaCommandModel

/// The user's preferred display hosting for a VM on start/resume.
package enum VMDisplayPreference: String, Codable, Sendable, Equatable, CaseIterable {
    case inline
    case popOut
    case fullscreen
}

/// When the VM display sends system hot keys to the guest instead of letting
/// the host act on them.
package enum VMSystemKeyForwarding: String, Codable, Sendable, Equatable, CaseIterable {
    /// The host keeps every system hot key.
    case never
    /// The guest takes them only while its display fills a screen of its own.
    case fullscreenOnly
    /// The guest takes them whenever the display has keyboard focus.
    case always
}

/// The part of a VM's host state this Mac keeps for the bundle's directory,
/// apart from the files in it
/// (``AppPreferences/localHostState(ofVM:inDirectory:)``): the settings that
/// act on this Mac with no further user action.
///
/// A copy of the bundle's files is another directory, so it brings none of
/// this with it, wherever it was made and however it reaches the VMs folder.
package struct VMLocalHostState: Sendable, Equatable {
    /// ``VMHostState/startsAutomaticallyOnLaunch``.
    package var startsAutomaticallyOnLaunch: Bool
    /// ``VMHostState/clipboardPassthroughEnabled``.
    package var clipboardPassthroughEnabled: Bool

    package init(startsAutomaticallyOnLaunch: Bool = false, clipboardPassthroughEnabled: Bool = false) {
        self.startsAutomaticallyOnLaunch = startsAutomaticallyOnLaunch
        self.clipboardPassthroughEnabled = clipboardPassthroughEnabled
    }
}

/// Kernova's own state for one VM — how it starts, reverts and presents it,
/// and what passes between its guest and this Mac — apart from the
/// ``VMConfiguration`` a snapshot captures.
///
/// Serialized to `host-state.json` inside the VM bundle, all but ``local``,
/// which this Mac keeps for the bundle's directory.
///
/// A snapshot revert restores the configuration and never this, so a per-VM
/// value that the guest's state does not decide belongs here.
package struct VMHostState: Codable, Sendable, Equatable {
    // MARK: - Startup

    /// When `true`, Kernova starts this VM as part of coming up — resuming it
    /// from saved state when one exists, cold-booting it otherwise.
    ///
    /// A VM still awaiting its initial boot is left alone: its start runs an
    /// install or an image download, which never begins unattended.
    ///
    /// Part of ``local``: it runs a guest with no user action.
    package var startsAutomaticallyOnLaunch: Bool

    /// When `true`, the end of every session returns this VM to the snapshot
    /// named by ``ephemeralBaselineSnapshotID`` — its disks and its
    /// ``VMConfiguration`` — discarding the session's guest changes and any
    /// setting edited since the capture.
    ///
    /// Suspend does not end a session: a suspended session survives, reverting
    /// at its next shutdown. Read as a session ends, so it is editable while
    /// the VM runs.
    package var ephemeralModeEnabled: Bool

    /// The snapshot a session's end reverts to while ``ephemeralModeEnabled``;
    /// `nil` once the mode is turned off, which clears the choice.
    ///
    /// Set through ``applyEphemeralMode(enabled:baseline:)``, which holds that
    /// pairing.
    package var ephemeralBaselineSnapshotID: UUID?

    /// `true` from the moment a guest session begins on this bundle — or a
    /// revert begins replacing its files — until what becomes of that session's
    /// changes is settled: the session ends and Ephemeral Mode's revert lands,
    /// or it ends with the mode off, or a suspend parks it, or the revert's
    /// files have all landed.
    ///
    /// Found set while no session is live in any copy, it says a session ended
    /// with that still owed — Kernova died under it, or a revert was cut short.
    /// A revert never restores this file, so the marker outlives one.
    var hasUnsettledSession: Bool

    // MARK: - Presentation

    package var displayPreference: VMDisplayPreference
    package var lastFullscreenDisplayID: UInt32?

    /// When `true`, the user has explicitly dismissed the sidebar "install
    /// guest agent" nudge for this VM.
    ///
    /// Suppresses only the `.waiting` affordance; every other status the badge
    /// shows still surfaces.
    package var agentInstallNudgeDismissed: Bool

    // MARK: - Between the guest and this Mac

    /// When `true`, the guest's clipboard can be shared with the Mac's: the
    /// clipboard commands, and passthrough when that is on too.
    package var clipboardSharingEnabled: Bool

    /// When `true`, the host clipboard is polled and forwarded to the guest
    /// automatically, and inbound guest clipboard content is written straight to
    /// the host clipboard — one clipboard, where the clipboard commands copy
    /// one side's to the other.
    ///
    /// Runs only while ``clipboardSharingEnabled`` carries it
    /// (``clipboardPassthroughIsEffective``), and turns on only with the
    /// user's consent for this VM (``ClipboardPassthroughConsent``).
    ///
    /// Part of ``local``: the consent was given on this Mac.
    package var clipboardPassthroughEnabled: Bool

    /// When `true`, files dragged onto this VM's display are sent to the guest
    /// agent, which writes them into the guest user's Downloads folder (on
    /// Linux, the XDG download directory), and files
    /// dragged out of the display in the guest, where its agent offers them, are
    /// copied where they are dropped on the Mac.
    ///
    /// Independent of `clipboardSharingEnabled` — a drag never touches either
    /// pasteboard — and honored at runtime, so the display stops being a drag
    /// destination, and stops taking the guest's drags over, the moment it is
    /// switched off.
    package var dropFilesEnabled: Bool

    /// When `true`, the running VM exposes its serial port over a host-side
    /// AF_UNIX socket so an external terminal (e.g. `socat`/`nc -U`) can attach.
    package var serialSocketRelayEnabled: Bool

    /// When the display hands system hot keys to the guest, backing
    /// `VZVirtualMachineView.capturesSystemKeys`.
    ///
    /// Which keys those are is the framework's to decide; this only says when
    /// it is asked to take them. Read on every observation pass rather than at
    /// boot, so both a change here and a fullscreen transition under
    /// ``VMSystemKeyForwarding/fullscreenOnly`` reach a running VM.
    package var systemKeyForwarding: VMSystemKeyForwarding

    /// When `true`, the guest agents forward their log records to the host so
    /// they appear in Console.app under `app.kernova.guest`.
    package var agentLogForwardingEnabled: Bool

    /// Whether passthrough actually runs: the flag alone leaves it inert,
    /// because it rides on the clipboard sharing that carries it.
    var clipboardPassthroughIsEffective: Bool {
        clipboardSharingEnabled && clipboardPassthroughEnabled
    }

    /// The fields `host-state.json` does not hold (``VMLocalHostState``).
    var local: VMLocalHostState {
        get {
            VMLocalHostState(
                startsAutomaticallyOnLaunch: startsAutomaticallyOnLaunch,
                clipboardPassthroughEnabled: clipboardPassthroughEnabled)
        }
        set {
            startsAutomaticallyOnLaunch = newValue.startsAutomaticallyOnLaunch
            clipboardPassthroughEnabled = newValue.clipboardPassthroughEnabled
        }
    }

    // MARK: - Organization

    /// The library tags this VM carries, by ``VMTag/id``; the library's
    /// definitions decide which of them it shows (``Swift/Sequence/assigned(_:)``),
    /// so an identifier no definition names is inert.
    package var tags: Set<UUID>

    // MARK: - History

    /// The last moment this VM was running — written as a session first runs
    /// and again as it ends; `nil` means no run is recorded.
    var lastRunAt: Date?

    init(
        startsAutomaticallyOnLaunch: Bool = false,
        ephemeralModeEnabled: Bool = false,
        ephemeralBaselineSnapshotID: UUID? = nil,
        hasUnsettledSession: Bool = false,
        displayPreference: VMDisplayPreference = .inline,
        lastFullscreenDisplayID: UInt32? = nil,
        agentInstallNudgeDismissed: Bool = false,
        clipboardSharingEnabled: Bool = false,
        clipboardPassthroughEnabled: Bool = false,
        dropFilesEnabled: Bool = true,
        serialSocketRelayEnabled: Bool = false,
        systemKeyForwarding: VMSystemKeyForwarding = .always,
        agentLogForwardingEnabled: Bool = false,
        tags: Set<UUID> = [],
        lastRunAt: Date? = nil
    ) {
        self.startsAutomaticallyOnLaunch = startsAutomaticallyOnLaunch
        self.ephemeralModeEnabled = ephemeralModeEnabled
        self.ephemeralBaselineSnapshotID = ephemeralBaselineSnapshotID
        self.hasUnsettledSession = hasUnsettledSession
        self.displayPreference = displayPreference
        self.lastFullscreenDisplayID = lastFullscreenDisplayID
        self.agentInstallNudgeDismissed = agentInstallNudgeDismissed
        self.clipboardSharingEnabled = clipboardSharingEnabled
        self.clipboardPassthroughEnabled = clipboardPassthroughEnabled
        self.dropFilesEnabled = dropFilesEnabled
        self.serialSocketRelayEnabled = serialSocketRelayEnabled
        self.systemKeyForwarding = systemKeyForwarding
        self.agentLogForwardingEnabled = agentLogForwardingEnabled
        self.tags = tags
        self.lastRunAt = lastRunAt
    }

    /// Every stored field `host-state.json` holds: all but ``local``'s.
    private enum CodingKeys: String, CodingKey {
        case ephemeralModeEnabled, ephemeralBaselineSnapshotID, hasUnsettledSession
        case displayPreference, lastFullscreenDisplayID, agentInstallNudgeDismissed
        case clipboardSharingEnabled, dropFilesEnabled, serialSocketRelayEnabled
        case systemKeyForwarding, agentLogForwardingEnabled, tags, lastRunAt
    }

    // Custom `init(from:)` so a key absent from the file takes the value a new
    // VM gets, where synthesized `Codable` would fail the whole decode on any
    // missing non-optional field.
    package init(from decoder: Decoder) throws {
        let defaults = VMHostState()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.startsAutomaticallyOnLaunch = defaults.startsAutomaticallyOnLaunch
        self.clipboardPassthroughEnabled = defaults.clipboardPassthroughEnabled
        self.ephemeralModeEnabled = try c.decode(
            Bool.self, forKey: .ephemeralModeEnabled, default: defaults.ephemeralModeEnabled,
            in: decoder)
        self.ephemeralBaselineSnapshotID =
            try c.decodeIfPresent(UUID.self, forKey: .ephemeralBaselineSnapshotID)
        self.hasUnsettledSession = try c.decode(
            Bool.self, forKey: .hasUnsettledSession, default: defaults.hasUnsettledSession,
            in: decoder)
        self.displayPreference = try c.decode(
            VMDisplayPreference.self, forKey: .displayPreference,
            default: defaults.displayPreference, in: decoder)
        self.lastFullscreenDisplayID = try c.decode(
            UInt32?.self, forKey: .lastFullscreenDisplayID, default: defaults.lastFullscreenDisplayID,
            in: decoder)
        self.agentInstallNudgeDismissed = try c.decode(
            Bool.self, forKey: .agentInstallNudgeDismissed,
            default: defaults.agentInstallNudgeDismissed, in: decoder)
        self.clipboardSharingEnabled = try c.decode(
            Bool.self, forKey: .clipboardSharingEnabled, default: defaults.clipboardSharingEnabled,
            in: decoder)
        self.dropFilesEnabled = try c.decode(
            Bool.self, forKey: .dropFilesEnabled, default: defaults.dropFilesEnabled, in: decoder)
        self.serialSocketRelayEnabled = try c.decode(
            Bool.self, forKey: .serialSocketRelayEnabled, default: defaults.serialSocketRelayEnabled,
            in: decoder)
        self.systemKeyForwarding = try c.decode(
            VMSystemKeyForwarding.self, forKey: .systemKeyForwarding,
            default: defaults.systemKeyForwarding, in: decoder)
        self.agentLogForwardingEnabled = try c.decode(
            Bool.self, forKey: .agentLogForwardingEnabled,
            default: defaults.agentLogForwardingEnabled, in: decoder)
        // A list, so an identifier that doesn't decode is removed alone and
        // the VM keeps every other tag.
        self.tags = try c.decode(Set<UUID>.self, forKey: .tags, default: defaults.tags, in: decoder)
        // A record whose absence states only that no run is recorded — true
        // of a value nobody can read — so it repairs to that.
        self.lastRunAt = try c.decode(Date?.self, forKey: .lastRunAt, default: defaults.lastRunAt, in: decoder)
    }

    // MARK: - Arrival

    /// Readies host state Kernova itself carries from one bundle into a copy
    /// of it — an import or a clone, which write the copy's host state from
    /// what the source's read held.
    ///
    /// Start at launch is the one setting that runs a guest with no user
    /// action, so it is local intent rather than something a copy carries in:
    /// a VM arriving pre-marked would boot on the next launch without ever
    /// being asked for, and an Exact Copy would start beside its source.
    /// Automatic clipboard passthrough hands the guest everything copied on
    /// this Mac, on the consent the user gave for one VM
    /// (``ClipboardPassthroughConsent``); a copy is another VM, so it arrives
    /// with passthrough off.
    /// The last run is the source's history, not the copy's, so a copy
    /// arrives with `nil`: `nil` means no run is recorded.
    mutating func arriveAsCopy() {
        startsAutomaticallyOnLaunch = false
        clipboardPassthroughEnabled = false
        lastRunAt = nil
    }

    /// The host state a New Machine clone of a VM holding `source` starts
    /// from: a new VM's, carrying the source's tags and what passes between
    /// its guest and this Mac as a copy arrives with it (``arriveAsCopy()``).
    static func newMachine(cloning source: VMHostState) -> VMHostState {
        var arrived = source
        arrived.arriveAsCopy()
        return VMHostState(
            clipboardSharingEnabled: arrived.clipboardSharingEnabled,
            clipboardPassthroughEnabled: arrived.clipboardPassthroughEnabled,
            dropFilesEnabled: arrived.dropFilesEnabled,
            serialSocketRelayEnabled: arrived.serialSocketRelayEnabled,
            systemKeyForwarding: arrived.systemKeyForwarding,
            agentLogForwardingEnabled: arrived.agentLogForwardingEnabled,
            tags: arrived.tags)
    }

    // MARK: - Ephemeral mode

    /// Turns Ephemeral Mode on with `baseline`, or off — which clears the
    /// baseline choice.
    ///
    /// The pairing lives here so no caller can leave a baseline recorded
    /// against a mode that is off.
    mutating func applyEphemeralMode(enabled: Bool, baseline: UUID?) {
        ephemeralModeEnabled = enabled
        ephemeralBaselineSnapshotID = enabled ? baseline : nil
    }
}
