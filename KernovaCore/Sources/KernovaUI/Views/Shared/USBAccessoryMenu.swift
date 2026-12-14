import AppKit
import KernovaCommandModel
import KernovaCore

/// The "USB Device" submenu: the accessories this guest holds, then the ones
/// available to attach.
///
/// The list is only ever what macOS assigned to Kernova, so nothing here can
/// offer a device Kernova cannot actually reach.
@MainActor
enum USBAccessoryMenu {
    static let title = "USB Device"

    /// Shown in place of the list when there is nothing on either side, so the
    /// submenu is never empty and its parent reads as unavailable rather than
    /// broken.
    static let emptyTitle = "No USB Accessories"

    /// The entries of `instance`'s submenu: a detach for each attached accessory, then an attach for each
    /// available one.
    ///
    /// Each is enabled by the edit gate, so an attach is never offered on a VM that could not take one.
    static func entries(
        attached: [USBAccessorySummary], available: [USBAccessorySummary], on instance: VMInstance?,
        viewModel: VMLibraryViewModel
    ) -> [VMCommandMenuEntry] {
        let detaches = attached.compactMap { accessory in
            accessory.deviceID.map {
                VMCommand.detachUSBAccessory(registryID: accessory.registryID, deviceID: $0, name: accessory.name)
            }
        }
        let attaches = available.map {
            VMCommand.attachUSBAccessory(registryID: $0.registryID, name: $0.name)
        }
        return (detaches + attaches).map {
            VMCommandMenuEntry(command: $0, presentation: viewModel.menuPresentation(of: $0, on: instance))
        }
    }

    /// Fills `menu` with one item per entry, the accessories this guest holds checked, each acting on
    /// `instance`.
    static func rebuild(_ menu: NSMenu, for instance: VMInstance?, entries: [VMCommandMenuEntry]) {
        menu.removeAllItems()
        menu.autoenablesItems = false

        guard let instance, !entries.isEmpty else {
            let empty = NSMenuItem(title: emptyTitle, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }

        var previousWasDetach = false
        for entry in entries {
            // A checkmark is what says "in this guest" without a second column
            // of copy, and detaching is what clicking a checked row does.
            let isDetach = if case .detachUSBAccessory = entry.command { true } else { false }
            if previousWasDetach && !isDetach { menu.addItem(.separator()) }
            previousWasDetach = isDetach
            menu.addItem(
                NSMenuItem(
                    invocation: VMCommandInvocation(entry.command, .vm(instance)), presentation: entry.presentation))
        }
    }
}
