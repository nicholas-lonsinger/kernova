import Foundation

/// Which edit classes may write each stored field of one state file — the one
/// classification a commit checks every write against, whatever its caller
/// asked admission for.
///
/// A field's classes are the ones any *one* of which may write the move: an
/// ``VMEditPermit/Authority/edit(_:)`` permit writes a field only when its
/// classes meet the field's, and an empty set is a field no edit writes — only
/// the operation holding the VM.
struct VMStateFieldClasses<Root: Sendable>: Sendable {
    /// One stored field and the classes that may write a move of it.
    struct Field: Sendable {
        let name: String
        let keyPath: PartialKeyPath<Root> & Sendable
        /// The classes that may write the move from the first value to the
        /// second, or `nil` when the field did not move.
        let classes: @Sendable (Root, Root) -> VMEditClasses?

        /// A field these classes write, whatever the values.
        static func field<Value: Equatable & SendableMetatype>(
            _ name: String, _ keyPath: KeyPath<Root, Value> & Sendable, _ classes: VMEditClasses
        ) -> Field {
            field(name, keyPath) { _, _ in classes }
        }

        /// A field whose writers depend on what it moves from and to.
        static func field<Value: Equatable & SendableMetatype>(
            _ name: String, _ keyPath: KeyPath<Root, Value> & Sendable,
            byValue classes: @escaping @Sendable (_ old: Value, _ new: Value) -> VMEditClasses
        ) -> Field {
            Field(name: name, keyPath: keyPath) { old, new in
                let (from, to) = (old[keyPath: keyPath], new[keyPath: keyPath])
                return from == to ? nil : classes(from, to)
            }
        }

        /// A field whose writers depend on the rest of the root it moves
        /// within, read off the root it moves from, as well as on what it
        /// moves from and to.
        static func field<Value: Equatable & SendableMetatype>(
            _ name: String, _ keyPath: KeyPath<Root, Value> & Sendable,
            byRoot classes:
                @escaping @Sendable (_ root: Root, _ old: Value, _ new: Value) -> VMEditClasses
        ) -> Field {
            Field(name: name, keyPath: keyPath) { old, new in
                let (from, to) = (old[keyPath: keyPath], new[keyPath: keyPath])
                return from == to ? nil : classes(old, from, to)
            }
        }
    }

    let fields: [Field]

    /// The fields that moved from `old` to `new` which `authority` may not
    /// write, by name.
    func refused(
        from old: Root, to new: Root, by authority: VMEditPermit.Authority
    ) -> [String] {
        fields.compactMap { field in
            guard let classes = field.classes(old, new), !authority.mayWrite(classes) else {
                return nil
            }
            return field.name
        }
    }
}

/// A write refused because it moved fields its permit's authority may not
/// write; the file is left as it was.
package struct VMStateFieldRefusal: Error, Equatable {
    let fields: [String]
}

extension VMConfiguration {
    /// Every stored field of `config.json` and what may write it.
    static let fieldClasses = VMStateFieldClasses<VMConfiguration>(fields: [
        // Identity, and what creation and setup alone record.
        .field("id", \.id, []),
        .field("name", \.name, .rename),
        .field("guestOS", \.guestOS, []),
        .field("bootMode", \.bootMode, []),
        .field("hardwareModelData", \.hardwareModelData, []),
        .field("machineIdentifierData", \.machineIdentifierData, []),
        .field("genericMachineIdentifierData", \.genericMachineIdentifierData, []),
        .field("installContext", \.installContext, []),
        .field("linuxInstallContext", \.linuxInstallContext, []),
        .field("installedImage", \.installedImage, []),
        .field("createdAt", \.createdAt, []),
        // What a cold boot records of the machine it built.
        .field("deviceShape", \.deviceShape, []),
        // Hardware the machine is built from.
        .field("cpuCount", \.cpuCount, .machineKeys),
        .field("memorySizeInGB", \.memorySizeInGB, .machineKeys),
        .field("displayWidth", \.displayWidth, .machineKeys),
        .field("displayHeight", \.displayHeight, .machineKeys),
        .field("displayDensity", \.displayDensity, .machineKeys),
        .field("displaySizesToWindow", \.displaySizesToWindow, .machineKeys),
        .field("displayHiDPI", \.displayHiDPI, .machineKeys),
        .field("audioInputEnabled", \.audioInputEnabled, .machineKeys),
        .field("audioOutputEnabled", \.audioOutputEnabled, .machineKeys),
        .field("inputDeviceMode", \.inputDeviceMode, .machineKeys),
        .field("kernelPath", \.kernelPath, .machineKeys),
        .field("initrdPath", \.initrdPath, .machineKeys),
        .field("kernelCommandLine", \.kernelCommandLine, .machineKeys),
        .field("kernelBookmarkData", \.kernelBookmarkData, .machineKeys),
        .field("kernelBookmarkReadOnly", \.kernelBookmarkReadOnly, .machineKeys),
        .field("initrdBookmarkData", \.initrdBookmarkData, .machineKeys),
        .field("initrdBookmarkReadOnly", \.initrdBookmarkReadOnly, .machineKeys),
        .field("storageDisks", \.storageDisks, .machineKeys),
        // Every share rides one device on some guests, so a move that keeps
        // at least one share is a swap of that device's share; adding the
        // first or removing the last adds or removes the device.
        .field(
            "sharedDirectories", \.sharedDirectories,
            byRoot: { root, old, new in
                root.guestOS.sharesDirectoriesThroughOneDevice && !(old ?? []).isEmpty
                    && !(new ?? []).isEmpty
                    ? [.machineKeys, .liveShares] : .machineKeys
            }),
        .field("removableMedia", \.removableMedia) { old, new in
            RemovableMediaItem.isRemoval(from: old ?? [], to: new ?? [])
                ? [.hotPlugMedia, .removableMediaRemoval] : .hotPlugMedia
        },
        // The network device: adding or removing it is hardware, and a mode
        // or interface change on the device it has is the live swap. A device
        // added with no address mints its first one.
        .field("networkEnabled", \.networkEnabled) { _, enabled in
            enabled ? [.machineKeys, .networkAttachment] : .machineKeys
        },
        .field("networkMode", \.networkMode, [.machineKeys, .networkAttachment]),
        // A saved state restores onto another network of the same mode
        // (docs/research/2026-09-30-separate-vmnet-networks-isolate-their-guests.md),
        // so membership alone has a class of its own, which admission keeps
        // open beside a saved state of a mode that was measured doing so.
        .field(
            "networkMembership", \.networkMembership,
            [.machineKeys, .networkAttachment, .networkMembership]),
        .field(
            "bridgedInterfaceIdentifier", \.bridgedInterfaceIdentifier,
            [.machineKeys, .networkAttachment]),
        .field("macAddress", \.macAddress) { old, _ in
            old == nil ? [.machineKeys, .networkAttachment] : .machineKeys
        },
        // A setting read at moments other than boot.
        .field("displayAutoResizes", \.displayAutoResizes, .liveKeys),
        // An observation retracts the account once the boot that delivers it
        // has run; only the user's own choice skips it otherwise.
        .field("pendingGuestAccount", \.pendingGuestAccount) { _, account in
            account == nil ? [.liveKeys, .observations] : []
        },
        // What the guest reported.
        .field("lastSeenAgentVersion", \.lastSeenAgentVersion, .observations),
        .field("lastSeenSystemAgentVersion", \.lastSeenSystemAgentVersion, .observations),
        .field("lastSeenAgentPayloadHash", \.lastSeenAgentPayloadHash, .observations),
        .field("lastSeenSystemAgentPayloadHash", \.lastSeenSystemAgentPayloadHash, .observations),
        .field("lastSeenGuestOSVersion", \.lastSeenGuestOSVersion, .observations),
    ])
}

extension VMHostState {
    /// Every stored field of `host-state.json` and what may write it.
    static let fieldClasses = VMStateFieldClasses<VMHostState>(fields: [
        .field("startsAutomaticallyOnLaunch", \.startsAutomaticallyOnLaunch, .liveKeys),
        .field("ephemeralModeEnabled", \.ephemeralModeEnabled, .liveKeys),
        .field("ephemeralBaselineSnapshotID", \.ephemeralBaselineSnapshotID, .liveKeys),
        .field("displayPreference", \.displayPreference, .hostPresentation),
        .field("lastFullscreenDisplayID", \.lastFullscreenDisplayID, .hostPresentation),
        .field("agentInstallNudgeDismissed", \.agentInstallNudgeDismissed, .liveKeys),
        .clipboardFlag(clipboardFlagNames.sharing, \.clipboardSharingEnabled),
        .clipboardFlag(clipboardFlagNames.passthrough, \.clipboardPassthroughEnabled),
        .field("dropFilesEnabled", \.dropFilesEnabled, .liveKeys),
        .field("serialSocketRelayEnabled", \.serialSocketRelayEnabled, .liveKeys),
        .field("systemKeyForwarding", \.systemKeyForwarding, .liveKeys),
        .field("agentLogForwardingEnabled", \.agentLogForwardingEnabled, .liveKeys),
        .field("tags", \.tags, .hostPresentation),
        .field("lastRunAt", \.lastRunAt, .observations),
        // Only the operation beginning or settling a session moves it, and the
        // activity settling a session's end.
        .field("hasUnsettledSession", \.hasUnsettledSession, .sessionSettlement),
    ])
}

extension VMHostState {
    /// The names ``fieldClasses`` gives the two clipboard flags.
    fileprivate static let clipboardFlagNames = (
        sharing: "clipboardSharingEnabled", passthrough: "clipboardPassthroughEnabled"
    )
}

extension VMStateFieldClasses<VMHostState>.Field {
    /// One of the two clipboard flags: a move that leaves passthrough running
    /// where the file had it not (``ClipboardPassthroughConsent``) is written
    /// only under the grant the user's consent gives, whichever flag moved.
    fileprivate static func clipboardFlag(
        _ name: String, _ keyPath: KeyPath<VMHostState, Bool> & Sendable
    ) -> Self {
        Self(name: name, keyPath: keyPath) { old, new in
            guard old[keyPath: keyPath] != new[keyPath: keyPath] else { return nil }
            return ClipboardPassthroughConsent.isNewlyEffective(from: old, to: new)
                ? .clipboardPassthroughGrant : .liveKeys
        }
    }
}

extension VMStateFieldRefusal {
    /// Whether the write was refused for starting clipboard passthrough
    /// without the grant, and nothing else.
    var isUngrantedClipboardPassthrough: Bool {
        let flags = VMHostState.clipboardFlagNames
        return Set(fields).isSubset(of: [flags.sharing, flags.passthrough])
    }
}

extension VMSnapshotManifest {
    /// Every stored field of `Snapshots/manifest.json` and what may write it:
    /// which snapshot is current changes only with a capture or a revert.
    static let fieldClasses = VMStateFieldClasses<VMSnapshotManifest>(fields: [
        .field("snapshots", \.snapshots, .snapshotMetadata),
        .field("currentID", \.currentID, []),
    ])
}

extension USBAccessoryPairingSet {
    /// Every stored field of `usb-accessories.json` and what may write it.
    static let fieldClasses = VMStateFieldClasses<USBAccessoryPairingSet>(fields: [
        .field("pairings", \.pairings, .pairingRules)
    ])
}
