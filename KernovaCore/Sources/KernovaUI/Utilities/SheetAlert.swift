import AppKit
import KernovaCore

/// An ``AlertConfiguration`` with the view drawn between its message and its
/// buttons.
///
/// Reads through to the configuration it draws, so `alert.buttons` is that
/// configuration's buttons.
@dynamicMemberLookup
struct SheetAlert {
    let configuration: AlertConfiguration
    /// Shown between the message and the buttons; `nil` for a text-only alert.
    let accessoryView: NSView?
    /// The control the sheet opens with keyboard focus in.
    ///
    /// An alert whose accessory view is something to fill in has to name it: an
    /// `NSAlert` puts the focus on its default button otherwise, leaving a sheet
    /// that exists to take typing with nowhere for the first keystroke to land.
    let initialFirstResponder: NSView?
    /// The checkbox drawn as the alert's `suppressionButton`, or `nil` for
    /// none.
    let suppression: Suppression?

    /// An alert's suppression checkbox: its title, and what learns its state
    /// as the sheet ends — before the chosen button's action runs, so that
    /// action can read it.
    struct Suppression {
        let title: String
        let ended: (_ isChecked: Bool) -> Void
    }

    init(
        _ configuration: AlertConfiguration, accessoryView: NSView? = nil,
        initialFirstResponder: NSView? = nil, suppression: Suppression? = nil
    ) {
        self.configuration = configuration
        self.accessoryView = accessoryView
        self.initialFirstResponder = initialFirstResponder
        self.suppression = suppression
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<AlertConfiguration, Value>) -> Value {
        configuration[keyPath: keyPath]
    }
}

/// What a sheet alert's dismissal does, in the order its callers' state
/// machines depend on.
///
/// `didDismiss` runs first because the sheet is already off screen by then:
/// state meaning *an alert is up* has to be clear before the chosen button's
/// action, or an action that puts up its own alert is refused by the flag its
/// own dismissal is about to drop. `completion` runs last, once the action has
/// had its turn — which is what lets a queue drain into the slot the action did
/// not take. `unanswered` runs in the action's place, as
/// ``dispatchAction(for:buttons:unanswered:)`` states.
@MainActor
func makeSheetAlertDismissal(
    buttons: [AlertButton], didDismiss: (() -> Void)?, unanswered: (() -> Void)?,
    completion: (() -> Void)?
) -> @MainActor (NSApplication.ModalResponse) -> Void {
    { response in
        didDismiss?()
        dispatchAction(for: response, buttons: buttons, unanswered: unanswered)
        completion?()
    }
}

/// Presents an `NSAlert` as a window-modal sheet on `window`, answering with
/// the alert it put up — what a caller ending the sheet itself passes to
/// `endSheet(_:returnCode:)`.
///
/// The hooks fire around the chosen button's action — see
/// ``makeSheetAlertDismissal(buttons:didDismiss:unanswered:completion:)``.
@MainActor
@discardableResult
func presentSheetAlert(
    _ sheet: SheetAlert,
    in window: NSWindow,
    didDismiss: (() -> Void)? = nil,
    unanswered: (() -> Void)? = nil,
    completion: (() -> Void)? = nil
) -> NSAlert {
    assert(
        sheet.buttons.filter { $0.role == .default }.count <= 1,
        "An alert takes at most one Return key: '\(sheet.title)'")

    let alert = NSAlert()
    alert.messageText = sheet.title
    alert.informativeText = sheet.message
    alert.accessoryView = sheet.accessoryView
    if let suppression = sheet.suppression {
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = suppression.title
    }

    for button in sheet.buttons {
        let nsButton = alert.addButton(withTitle: button.title)
        configureNSAlertButton(nsButton, role: button.role)
    }

    // After the buttons, so the alert's window is built from the finished
    // layout — reading `alert.window` is what creates it.
    if let responder = sheet.initialFirstResponder {
        alert.window.initialFirstResponder = responder
    }
    // AppKit turns a quit away, without asking the app, while a sheet prevents
    // termination.
    alert.window.preventsApplicationTerminationWhenModal = false

    let dismissal = makeSheetAlertDismissal(
        buttons: sheet.buttons, didDismiss: didDismiss, unanswered: unanswered,
        completion: completion)
    alert.beginSheetModal(for: window) { [suppression = sheet.suppression] response in
        suppression?.ended(alert.suppressionButton?.state == .on)
        dismissal(response)
    }
    return alert
}

/// ``presentSheetAlert(_:in:didDismiss:unanswered:completion:)`` for an alert with no
/// accessory view and nothing to run as it is dismissed.
@MainActor
@discardableResult
func presentSheetAlert(_ config: AlertConfiguration, in window: NSWindow) -> NSAlert {
    presentSheetAlert(SheetAlert(config), in: window)
}

/// Applies the key-equivalent and destructive tint for a role to an
/// `NSAlert`-managed `NSButton`.
@MainActor
func configureNSAlertButton(_ button: NSButton, role: AlertButtonRole) {
    switch role {
    case .default:
        button.keyEquivalent = "\r"
    case .cancel:
        button.keyEquivalent = "\u{1B}"
    case .destructive:
        button.keyEquivalent = ""
        button.hasDestructiveAction = true
    case .standard:
        button.keyEquivalent = ""
    }
}

/// Maps an `NSAlert` modal response to the corresponding ``AlertButton``
/// and fires its action.
///
/// Responses are zero-indexed from `.alertFirstButtonReturn` (1000), so
/// `response.rawValue - 1000` is the index of the button the user picked.
///
/// A response naming no button means the alert was not answered, whoever ended
/// it: `unanswered` runs, or, with none given, the `.cancel` button's action
/// where the alert has one.
@MainActor
func dispatchAction(
    for response: NSApplication.ModalResponse, buttons: [AlertButton], unanswered: (() -> Void)? = nil
) {
    let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    if buttons.indices.contains(index) {
        buttons[index].action()
    } else if let unanswered {
        unanswered()
    } else {
        buttons.first { $0.role == .cancel }?.action()
    }
}

/// Runs `change`, one a pane makes from its own controls — such as a rename
/// typed in place — showing what it was refused with as a sheet on `window`
/// under `title`, such as "Couldn’t Rename the Folder", then `retry` once a
/// button of that sheet is chosen: for a rename, opening the edit again holding
/// the text it was committed with.
///
/// The sheet offers the steps the refusal names
/// (``VMLibraryViewModel/steps(offeredBy:)``) through `viewModel`; a pane
/// showing those steps itself passes none.
@MainActor
func showingRefusal(
    _ title: String, in window: NSWindow?,
    offeringStepsThrough viewModel: VMLibraryViewModel?, retry: (() -> Void)? = nil,
    _ change: () throws -> Void
) {
    do {
        try change()
    } catch {
        let raised = RaisedMessage.raise(title: title, message: error.localizedDescription)
        guard let window else { return }
        let alert =
            viewModel.map {
                AppAlertConfigurations(viewModel: $0).errorConfig(raised, offering: $0.steps(offeredBy: error))
            } ?? .acknowledgement(raised)
        presentSheetAlert(retry.map { alert.following($0) } ?? alert, in: window)
    }
}
