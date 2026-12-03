import Foundation
import KernovaCommandModel

/// A mirrored boolean: a setting a panel row writes, which an overview card may
/// carry as a switch of its own.
package enum VMOverviewToggle: String, Sendable {
    case autoStart
    case ephemeralMode
    case clipboardSharing
    case clipboardPassthrough
    case dropFiles

    package var title: String {
        switch self {
        case .autoStart: "Start when Kernova opens"
        case .ephemeralMode: "Ephemeral Mode"
        case .clipboardSharing: "Clipboard sharing"
        case .clipboardPassthrough: "Automatic clipboard passthrough"
        case .dropFiles: "Drag and drop files"
        }
    }

    /// The configuration key the switch writes.
    var key: VMConfigurationKey {
        switch self {
        case .autoStart: VMConfigurationKeyRegistry.autoStart
        case .ephemeralMode: VMConfigurationKeyRegistry.ephemeral
        case .clipboardSharing: VMConfigurationKeyRegistry.clipboardSharing
        case .clipboardPassthrough: VMConfigurationKeyRegistry.clipboardPassthrough
        case .dropFiles: VMConfigurationKeyRegistry.dropFiles
        }
    }

    /// Whether a switch showing `isOn` takes a flip on `instance` right now —
    /// what every surface carrying this switch reads for its `isEnabled`.
    @MainActor
    package func isFlippable(
        from isOn: Bool, on instance: VMInstance, capabilities: VMCapabilityCatalog
    ) -> Bool {
        if self == .ephemeralMode, !isOn {
            return capabilities.isEphemeralModeEnableAvailable(on: instance)
        }
        return capabilities.isAvailable(key, writing: String(!isOn), on: instance)
    }
}

/// A command a card offers at its foot, run through the same view-model gate the
/// category's panel runs it through.
package enum VMOverviewAction: String, Sendable {
    case takeSnapshot

    package var title: String {
        switch self {
        case .takeSnapshot: AppCommandTitle.takeSnapshot + "\u{2026}"
        }
    }
}

/// Values the settings pane resolves from host state, an injected service or an
/// async read, which the configuration alone cannot answer.
///
/// Produced by ``VMOverviewResolver`` and read by every surface stating one of
/// them — the overview's cards and the panel rows showing the same figure.
package struct VMOverviewResolved: Sendable {
    /// How the network the VM joins names itself; the Mode picker's closed
    /// title and the Network card read its ``NetworkChoiceLabel/text``.
    var networkModeLabel: NetworkChoiceLabel?
    /// What the guest's address resolves to for the mode it is on.
    package var ipAddress: GuestAddressReading = .notRunning
    /// Each storage disk's and removable medium's sizes by attachment id, once
    /// the off-main measurement covering it lands.
    package var attachmentSizes: [UUID: VMBundleLayout.DiskSizes] = [:]
    /// Each snapshot's size, once the off-main size read
    /// lands; a snapshot whose size can't be read has no entry.
    package var snapshotSizes: [UUID: SnapshotSize] = [:]
    /// Whether a capture is offered right now — the view model's own gate.
    var canTakeSnapshot = false
    /// What the Audio section shows beneath its input toggle.
    package var micWarning: MicWarningState = .none
    /// The banner message a category's panel shows, by category.
    package var warnings: [VMSettingsCategory: String] = [:]
    /// Whether the Network banner offers Reconnect
    /// (``NetworkAttachmentNotice/offersReconnect``).
    package var offersNetworkReconnect = false
    /// The note naming the other VMs holding this one's machine ID: the
    /// Machine ID row's note, and the General card's closing line.
    package var sharedMachineIDNote: String?
}

/// What each overview card states about a VM: the facts answering "what is this
/// VM right now", never the panel's full row list.
///
/// Status, guest OS version, cores, memory and the number of disks are the
/// header's facts line, so no card repeats them; the Storage card lists the
/// disks themselves.
package enum VMOverviewSummary {
    /// A trailing copy button on a row.
    package struct RowCopy: Equatable, Sendable {
        /// What the button writes to the pasteboard.
        package let value: String
        /// How the button names itself, in a tooltip and to accessibility.
        package let name: String
    }

    /// One key-value line on a card.
    package struct Row: Equatable, Sendable {
        package let label: String
        package let value: String
        /// The copy affordance trailing the value, `nil` on a row offering none.
        package let copy: RowCopy?

        init(label: String, value: String, copy: RowCopy? = nil) {
            self.label = label
            self.value = value
            self.copy = copy
        }
    }

    /// A card switch and the state it renders in — `isEnabled` false dims it
    /// where the panel's own row would be dimmed too.
    package struct ToggleState: Equatable, Sendable {
        package let toggle: VMOverviewToggle
        package let isOn: Bool
        package let isEnabled: Bool
    }

    /// A card's foot command and whether it can be run right now.
    package struct ActionState: Equatable, Sendable {
        package let action: VMOverviewAction
        package let isEnabled: Bool
    }

    @MainActor
    package static func rows(
        for category: VMSettingsCategory, instance: VMInstance, resolved: VMOverviewResolved
    ) -> [Row] {
        let config = instance.configuration
        switch category {
        case .general:
            // Everything General holds is either on the header — the name and
            // the status — or one of the card's own two switches.
            return []
        case .system:
            var rows = [
                Row(label: "Display", value: displayValue(config)),
                Row(label: "Audio", value: audioValue(config)),
            ]
            // Runtime-only, and so shown only while a guest holds something. A
            // standing "None" would read as a setting that is off, and a
            // passthrough accessory is not a setting — nothing about it is
            // configured or persisted.
            let accessories = instance.liveUSBAccessories
            if !accessories.isEmpty {
                rows.append(Row(label: "USB devices", value: usbAccessoriesValue(accessories)))
            }
            return rows
        case .storage:
            let disks = instance.effectiveStorageDisks.map { disk in
                Row(label: disk.label, value: diskValue(disk, sizes: resolved.attachmentSizes[disk.id]))
            }
            return disks + [
                Row(label: "Removable media", value: mediaValue((config.removableMedia ?? []).count))
            ]
        case .network:
            guard config.networkEnabled, let mode = resolved.networkModeLabel?.text else {
                return [Row(label: "Mode", value: "None")]
            }
            // The network names the row, so the address it hands the guest is
            // the value beside it rather than a line of its own.
            return [
                Row(
                    label: mode,
                    value: resolved.ipAddress.displayText ?? "",
                    copy: resolved.ipAddress.address.map { RowCopy(value: $0, name: "Copy IP Address") })
            ]
        case .sharing:
            // Sharing states its facts in the closing line instead — see `note`.
            return []
        case .snapshots:
            // The count and the footprint are the card's header summary.
            guard let latest = instance.snapshotManifest.ordered.first else { return [] }
            return [
                Row(
                    label: "Latest",
                    value:
                        "\(latest.name) \u{2014} \(latest.createdAt.formatted(date: .abbreviated, time: .shortened))"
                )
            ]
        }
    }

    /// The small secondary line beside `category`'s title, `nil` where the
    /// category states none.
    @MainActor
    package static func headerSummary(for category: VMSettingsCategory, instance: VMInstance) -> String? {
        guard category == .snapshots else { return nil }
        let count = instance.snapshotManifest.ordered.count
        return count > 0 ? "\(count)" : nil
    }

    /// The live switches `category`'s card carries for a `guestOS` guest, in
    /// card order.
    package static func toggleKinds(
        for category: VMSettingsCategory, guestOS: VMGuestOS
    ) -> [VMOverviewToggle] {
        switch category {
        case .general:
            [.autoStart, .ephemeralMode]
        case .sharing:
            // Passthrough is a panel setting: its enable confirms in a sheet,
            // which is more weight than a card switch carries.
            [.clipboardSharing, .dropFiles].filter { $0.key.applies(to: guestOS) }
        case .system, .storage, .network, .snapshots:
            []
        }
    }

    /// The live switches `category`'s card carries, in card order, each enabled
    /// exactly when `capabilities` takes its flip.
    @MainActor
    package static func toggles(
        for category: VMSettingsCategory, instance: VMInstance,
        capabilities: VMCapabilityCatalog
    ) -> [ToggleState] {
        toggleKinds(for: category, guestOS: instance.configuration.guestOS).map { toggle in
            let isOn = toggle.key.read(instance.settings) == String(true)
            return ToggleState(
                toggle: toggle, isOn: isOn,
                isEnabled: toggle.isFlippable(from: isOn, on: instance, capabilities: capabilities))
        }
    }

    /// The command `category`'s card closes with, `nil` where it offers none.
    @MainActor
    package static func action(
        for category: VMSettingsCategory, resolved: VMOverviewResolved
    ) -> ActionState? {
        // A capture works on a running VM, so the card offers it whatever the
        // pane's read-only state — the view model's own gate decides.
        guard category == .snapshots else { return nil }
        return ActionState(action: .takeSnapshot, isEnabled: resolved.canTakeSnapshot)
    }

    /// The line `category`'s card closes with, below its switches — one
    /// full-width sentence rather than a key and a value, `nil` where the
    /// category states none.
    @MainActor
    package static func note(
        for category: VMSettingsCategory, instance: VMInstance, resolved: VMOverviewResolved
    ) -> String? {
        switch category {
        case .general:
            return resolved.sharedMachineIDNote
        case .sharing:
            let config = instance.configuration
            let count = (config.sharedDirectories ?? []).count
            let folders =
                switch count {
                case 0: "No shared folders"
                case 1: "1 shared folder"
                default: "\(count) shared folders"
                }
            guard VMConfigurationKeyRegistry.clipboardPassthrough.applies(config) else { return folders }
            // Turning sharing off leaves the stored flag set, so the line
            // states what is running, as the panel dims the switch that isn't.
            let passthrough = config.clipboardPassthroughIsEffective ? "on" : "off"
            return "Passthrough \(passthrough) \u{00B7} \(folders)"
        case .snapshots:
            return unreadableSnapshotsNote(instance)
        case .system, .storage, .network:
            return nil
        }
    }

    /// Names the listed snapshots whose settings the last read of the bundle
    /// refused, `nil` when it refused none.
    @MainActor
    private static func unreadableSnapshotsNote(_ instance: VMInstance) -> String? {
        let ids = Set(instance.unreadableFiles.compactMap(\.snapshotID))
        let unreadable = instance.snapshotManifest.ordered.filter { ids.contains($0.id) }
        switch unreadable.count {
        case 0: return nil
        case 1: return "The settings of \u{201C}\(unreadable[0].name)\u{201D} can\u{2019}t be read"
        default: return "The settings of \(unreadable.count) snapshots can\u{2019}t be read"
        }
    }

    /// A disk's capacity once measured, and whether it attaches over USB.
    private static func diskValue(_ disk: StorageDisk, sizes: VMBundleLayout.DiskSizes?) -> String {
        let capacity = sizes?.allocatedText
        guard disk.kind == .usbMassStorage else { return capacity ?? "" }
        return capacity.map { "\($0) \u{00B7} USB" } ?? "USB"
    }

    /// One accessory names itself; several are counted, because the USB Device
    /// menu is where they are listed and acted on.
    private static func usbAccessoriesValue(_ accessories: [AttachedUSBAccessory]) -> String {
        if accessories.count == 1, let only = accessories.first {
            return only.accessory.displayName
        }
        return "\(accessories.count) devices"
    }

    private static func mediaValue(_ count: Int) -> String {
        switch count {
        case ..<1: "None"
        case 1: "1 medium"
        default: "\(count) media"
        }
    }

    /// The resolution the guest boots at, or that it is sized to the window.
    private static func displayValue(_ config: VMConfiguration) -> String {
        guard !config.displaySizesToWindow else { return "Matches window" }
        let base = config.displayBaseSize
        return "\(base.width) \u{00D7} \(base.height)"
    }

    private static func audioValue(_ config: VMConfiguration) -> String {
        switch (config.audioInputEnabled, config.audioOutputEnabled) {
        case (true, true): "Input and output"
        case (true, false): "Input only"
        case (false, true): "Output only"
        case (false, false): "Off"
        }
    }
}
