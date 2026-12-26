import AppKit
import KernovaCommandModel
import KernovaCore

/// AppKit-surface properties derived from a VM's status.
extension VMInstance {
    /// What this VM's settings ask of the view showing its display right now.
    ///
    /// The one derivation of the set, so the inline display and the display
    /// window cannot disagree — and reading it inside an observation `track`
    /// closure registers exactly what it depends on, `displayMode` included.
    var displayViewSettings: VMDisplayViewSettings {
        let sendsSystemKeysWhileFocused =
            switch hostState.systemKeyForwarding {
            case .never: false
            case .fullscreenOnly: isInFullscreen
            case .always: true
            }
        return VMDisplayViewSettings(
            automaticallyReconfiguresDisplay: configuration.displayAutoResizes,
            sendsSystemKeysWhileFocused: sendsSystemKeysWhileFocused)
    }

    /// The overlays this VM's display carries now: the operation covering it
    /// by its name, else the pause overlay while its guest is paused.
    var displayOverlays: (isPaused: Bool, transitionText: String?) {
        let shown = statePresentation
        if lifecycle.operationCoversDisplay, let activity = shown.activity {
            return (false, activity + "\u{2026}")
        }
        return (shown.status == .paused, nil)
    }
}

extension VMStatusTint {
    /// The color a VM's state is shown in.
    var color: NSColor {
        switch self {
        // A concrete gray (not `.secondaryLabelColor`) so the icon keeps its
        // stopped color on the selection highlight instead of inverting to white.
        case .stopped: .systemGray
        case .running: StatusColor.running
        case .pausedInMemory: StatusColor.pausedInMemory
        case .warning: StatusColor.warning
        case .error: StatusColor.error
        case .heldByAnotherCopy: StatusColor.heldByAnotherCopy
        }
    }
}
