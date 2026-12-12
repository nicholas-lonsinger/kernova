import Foundation
import KernovaAgentHost
import KernovaClipboardItems
import KernovaCommandModel
import KernovaPasteboard
import KernovaWire

/// Whether the VM display takes files dragged onto it, and if not, why.
package enum DisplayDropAvailability {
    /// This VM has never run a guest agent, or has drag and drop switched off, so
    /// the display is not a drag destination at all — a drag over it behaves as
    /// if Kernova were not there.
    case none
    /// The feature is on and the agent has connected before, but the guest cannot
    /// take a drop now — it is paused or stopped, or the channel is down. The
    /// display takes part in the drag and refuses it, which is what puts the
    /// "not allowed" cursor under the pointer and springs a release back.
    case disconnected
    /// Files dropped now will be sent to the guest.
    case available
}

/// Why Copy Guest Clipboard to Mac and Copy Mac Clipboard to Guest can't be
/// invoked on a VM, where its settings or its guest agent are why.
package enum ClipboardCommandsGap: Equatable, Sendable {
    /// An agent carries the clipboard, and automatic clipboard passthrough is on.
    case passthroughOn
    /// No agent carries the clipboard: `DISABLED_BY_POLICY` while clipboard
    /// sharing is off in the VM's settings, and otherwise why no agent at the
    /// guest's screen does, as the agent hub reports it.
    case notCarried(AbsenceReason)

    /// What a disabled command says of it.
    package var reason: String {
        switch self {
        case .passthroughOn: "Unavailable while automatic clipboard passthrough is on."
        // A session agent tries the desktop's clipboard once per process, and each login starts a new one.
        case .notCarried(.missingOsComponent):
            "The guest agent can't use the guest desktop's clipboard. Log out of the guest and back in to try again."
        case .notCarried(let absence): GuestAgentPresentation.consoleReason(absence)
        }
    }
}

extension ClipboardFilesAbsence {
    /// Why files copied on this Mac aren't pasted in the guest, and what supplies what is missing where the guest
    /// agent knows: the Sharing settings' note and the notice at a copy.
    package var reason: String {
        switch self {
        // The agent looks fusermount3 up on PATH; fuse3 installs it on Ubuntu and Fedora. A login starts the new
        // agent process that mounts again.
        case .fuseMissing:
            "Files copied on this Mac can\u{2019}t be pasted in this guest because it doesn\u{2019}t have fusermount3. Install the fuse3 package in the guest, then log out of the guest and back in."
        case .mountFailed:
            "Files copied on this Mac can\u{2019}t be pasted in this guest because the guest agent couldn\u{2019}t mount the folder they\u{2019}re pasted from. Log out of the guest and back in to try again."
        }
    }
}

/// What a live VM's surfaces say while its network device is off the network
/// the user chose (``VMInstance/networkAttachmentNotice``).
package struct NetworkAttachmentNotice: Equatable, Sendable {
    package let message: String
    /// Whether Reconnect is offered beside the message: recovery has no
    /// attempt of its own scheduled, and would act on Reconnect now.
    package let offersReconnect: Bool
}

/// What every surface that shows a VM reads of it.
extension VMInstance {
    /// Why the clipboard commands can't be invoked as far as the VM's settings
    /// and its guest agent decide, or `nil` when they take them: the first of
    /// what a copy needs that is missing — sharing on, an agent carrying the
    /// clipboard, then the commands as the way it crosses. A surface says it
    /// through ``VMCapabilityCatalog/clipboardCommandsGap(on:)``, which leaves
    /// out the VM's state.
    package var clipboardCommandsGap: ClipboardCommandsGap? {
        guard configuration.clipboardSharingEnabled else { return .notCarried(.disabledByPolicy) }
        guard hubClipboard.isConnected else {
            return .notCarried(agentHubSnapshot.features.consoleAbsence(of: .clipboard))
        }
        guard hubClipboard.gate == .onCommand else { return .passthroughOn }
        return nil
    }

    /// Why files copied on this Mac can't be pasted in the guest, as the agent carrying its clipboard says; nil while
    /// sharing is off, no agent carries the clipboard, or they can be.
    package var clipboardFilesAbsence: ClipboardFilesAbsence? {
        guard configuration.clipboardSharingEnabled, hubClipboard.isConnected else { return nil }
        return agentHubSnapshot.clipboardFilesAbsence
    }

    /// Whether files dragged onto this VM's display can be sent to the guest.
    ///
    /// The single read site for the gesture's three states. `.none` is decided
    /// from persisted state (`dropFilesEnabled`, `lastSeenAgentVersion`), so it
    /// survives restarts and a VM that has never had an agent — or has the
    /// feature switched off — never advertises a drop it cannot do; the hub
    /// decides the rest, so an agent that goes away mid-session downgrades to a
    /// refusal on the next observation tick.
    ///
    /// A guest that does not run (``VMLifecycle/guestRuns``) refuses too:
    /// pausing ends no connection, so the hub keeps DROP's console peer while
    /// the guest is frozen and cannot answer.
    package var displayDropAvailability: DisplayDropAvailability {
        guard configuration.dropFilesEnabled, lastSeenAgentVersion != nil else { return .none }
        guard lifecycle.guestRuns, agentHubSnapshot.consolePeers[.drop] != nil else { return .disconnected }
        return .available
    }

    /// Sends what is dropped on the display to the guest agent to land,
    /// reporting whether the drop was taken up: `pasteboard` is the drag's,
    /// and `promises` its file promises as `readObjects` returns them.
    ///
    /// Re-checks availability itself: a drag can outlive the agent it was
    /// started toward, and a drop that cannot be offered must spring back
    /// rather than silently vanish.
    package func dropOnGuest(
        _ pasteboard: any ClipboardReadPasteboard, promises: [any FilePromiseReceiving]
    ) -> Bool {
        guard displayDropAvailability == .available else { return false }
        return dropService.drop(pasteboard, promises: promises, peerName: name)
    }

    /// The guest drag this VM's display may take over when the pointer leaves
    /// it holding the press, or `nil` when there is none it can.
    ///
    /// The setting gates it at once, ahead of the policy that tells the guest to
    /// stop offering, and only a guest that runs (``VMLifecycle/guestRuns``)
    /// can answer the take.
    package var displayGuestDrag: GuestDragOffer? {
        guard configuration.dropFilesEnabled, lifecycle.guestRuns else { return nil }
        return dragOut.offer
    }

    /// Records that a press began on this VM's display.
    package func displayPressBegan() {
        dragOut.displayPressBegan()
    }

    /// Takes over ``displayGuestDrag`` for `display`, or returns `nil` when
    /// there is none to take.
    ///
    /// The take holds only while the guest runs: a paused guest cannot answer
    /// the hand-off, and the press goes back to the guest at once.
    package func takeGuestDrag(display: any GuestDragDisplay) -> (any GuestDragTaking)? {
        guard displayGuestDrag != nil else { return nil }
        return dragOut.takeGuestDrag(display: display, while: { [weak self] in self?.lifecycle.guestRuns == true })
    }

    /// The guest-reported OS version for display, or `nil` when no agent has
    /// reported one and there is nothing to show.
    package var guestOSVersionDisplay: String? {
        guard let reported = configuration.lastSeenGuestOSVersion, !reported.isEmpty else {
            return nil
        }
        return reported
    }

    /// What a person reads while the live network device isn't on the network
    /// the user chose — detached, or a Bridged VM on its own NAT network —
    /// and `nil` while it is.
    package var networkAttachmentNotice: NetworkAttachmentNotice? {
        let bridgedFallbackNetwork =
            "\(NetworkModeChoice.isolatedTitle.lowercased()) \(VMNetworkMode.nat.title) network"
        // The interface is named by identifier: the host no longer offers it,
        // so it has no display name to show.
        let missingInterface = configuration.bridgedInterfaceIdentifier.map {
            "network interface \($0) isn\u{2019}t available"
        }
        let retrying: Bool
        switch reportedNetwork {
        case .attached?, nil:
            return nil
        case .bridgedFallback?:
            let message =
                missingInterface.map { "The \($0), so this VM is on an \(bridgedFallbackNetwork)." }
                ?? "No network interface can be bridged, so this VM is on an \(bridgedFallbackNetwork)."
            return NetworkAttachmentNotice(message: message, offersReconnect: reconcilesNetworkAttachment)
        case .detached?:
            retrying = false
        case .detachedRetrying?:
            retrying = true
        }
        // NAT and Host Only wait on the app's own network, not a host
        // interface — pointing the user at Wi-Fi/Ethernet would misdirect
        // them.
        let reason: String
        if let network = configuration.joinedNetwork, !network.isCommon {
            reason = network.isOwn ? "its isolated network is unavailable" : "its network is unavailable"
        } else {
            reason =
                switch configuration.networkMode {
                case .hostOnly, .nat:
                    "the \(configuration.networkMode.title) network is unavailable"
                case .bridged:
                    "\(missingInterface ?? "no network interface can be bridged"), "
                        + "and its \(bridgedFallbackNetwork) isn\u{2019}t ready"
                }
        }
        return NetworkAttachmentNotice(
            message: "This VM isn\u{2019}t connected to a network: \(reason)."
                + (retrying ? " Kernova is trying again." : ""),
            offersReconnect: !retrying && reconcilesNetworkAttachment)
    }

    /// What the stop slot — the toolbar segment and the menu item sharing it —
    /// performs for a VM, and the words each surface renders it with.
    ///
    /// Resolved by ``VMCapabilityCatalog/stopAction(for:)`` from what the
    /// catalog answers, so the title, the tooltip and the command the slot
    /// invokes come from one derivation and a VM is never offered a word its
    /// state won't honour.
    package enum StopAction {
        /// A live guest, which takes a graceful shutdown request.
        case stop
        /// No live guest to shut down: the slot deletes the bundle's saved state.
        case discardSavedState
        /// An Ephemeral VM's suspended session, whose discard is a revert to the
        /// baseline — so the slot names the outcome the revert produces rather
        /// than a deletion the VM never performs.
        case revertToBaseline

        /// Menu title; the two confirming variants take the ellipsis.
        package var menuTitle: String {
            switch self {
            case .stop: AppCommandTitle.stop
            case .discardSavedState: "Discard Saved State…"
            case .revertToBaseline: "Revert to Baseline…"
            }
        }

        /// Toolbar label — the menu title without the trailing ellipsis, which
        /// is a menu-only convention.
        package var toolbarLabel: String {
            switch self {
            case .stop: AppCommandTitle.stop
            case .discardSavedState: "Discard Saved State"
            case .revertToBaseline: "Revert to Baseline"
            }
        }

        /// Toolbar tooltip for the slot while it can be invoked.
        package var toolTip: String {
            switch self {
            case .stop: "Stop the virtual machine"
            case .discardSavedState: "Discard the virtual machine's saved state"
            case .revertToBaseline: "Return the virtual machine to its baseline snapshot"
            }
        }
    }

    /// How a menu offers Cancel Restart for a VM owing a restart
    /// (``VMCapabilityCatalog/cancelRestartOffer(for:)``).
    package struct CancelRestartOffer: Equatable {
        /// How admission decides it as offered.
        let decision: VMAdmission.Decision?
        /// Whether choosing it asks first: an Ephemeral Mode VM returns to its
        /// baseline if its guest then shuts down.
        package let asks: Bool
        /// What Kernova is still doing to the session that it waits for, said
        /// beneath it while it is disabled.
        package let reason: String?

        /// The offer admission decides as `decision` on a VM whose lifecycle
        /// is `lifecycle`.
        init(decision: VMAdmission.Decision?, asks: Bool, on lifecycle: VMLifecycle) {
            self.decision = decision
            self.asks = asks
            reason =
                switch decision {
                case .refuse(.stopRequestInFlight)?:
                    "Unavailable while the shutdown request is being sent."
                case .refuse(.busy(let kind))?:
                    "Unavailable while the virtual machine is \(lifecycle.holdingOperation(kind).phrase)."
                default:
                    nil
                }
        }

        /// Whether it can be chosen now.
        package var isEnabled: Bool { decision == .admit }

        /// The menu title, with an ellipsis where choosing it asks first.
        package var title: String {
            asks ? AppCommandTitle.cancelRestart + "\u{2026}" : AppCommandTitle.cancelRestart
        }
    }
}
