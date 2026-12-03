import Foundation
import KernovaCommandModel

/// Which content the detail pane shows for a given VM, derived purely from
/// what its lifecycle shows (`VMLifecycle+Display.swift`) and related flags.
///
/// Whether a form it shows takes edits is the catalog's answer, not the
/// route's (`VMDetailRouterViewController`).
package enum DetailRoute: Equatable {
    /// Show the settings form.
    case settings
    /// VM exists but hasn't completed its initial boot; show the initial-boot
    /// banner stacked above the (editable) settings form.
    case initialBoot
    /// The VM's last operation failed permanently; show the error banner
    /// carrying `message` above the (editable) settings form.
    ///
    /// The message is part of the route so a second failure with different text
    /// re-renders rather than comparing equal to the first.
    case error(message: String?)
    /// A guest setup is running; show the setup-progress UI.
    case setup
    /// An operation (starting, suspending, restoring, …) with no editable
    /// content yet; show a spinner with `label`.
    case transition(label: String)
    /// The VM has a live display and the user has the display pane selected.
    case display

    /// Resolves the route the detail pane should display for a VM whose
    /// lifecycle is `lifecycle`, shown as `presentation`.
    package static func resolve(
        lifecycle: VMLifecycle,
        presentation: VMStatePresentation,
        hasSetupState: Bool,
        detailPaneMode: DetailPaneMode
    ) -> DetailRoute {
        let label = presentation.activity ?? presentation.text
        let displayRoute: DetailRoute
        if lifecycle.hasActiveDisplay {
            displayRoute = detailPaneMode == .settings ? .settings : .display
        } else {
            displayRoute = .transition(label: label)
        }
        switch lifecycle.shown {
        case .operation(let kind, let hasSession):
            if case .bringUp(.settingUp) = kind {
                return hasSetupState ? .setup : .transition(label: label)
            }
            // An operation claims an active display only while it still has a
            // session to host: a revert ends one before it copies, and a
            // cold capture never had one. Without this they route to the
            // display pane, which replaces the Settings form with the backing
            // view for the length of the copy.
            return hasSession ? displayRoute : .transition(label: label)
        case .standing(.rests(.stopped)):
            return .settings
        case .standing(.rests(.failed(let message))):
            return .error(message: message)
        case .standing(.rests(.initialBoot)):
            return .initialBoot
        case .standing(.rests(.suspended)), .standing(.live), .standing(.removed):
            return displayRoute
        }
    }
}
