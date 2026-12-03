import Cocoa
import KernovaCommandModel
import KernovaCore
import KernovaLogging

/// One VM as the scripting dictionary's `virtual machine`, each ``VMInfo``
/// field read by the key ``key(carrying:)`` names for it.
///
/// A copy of one read, not a handle: the container rebuilds the whole list on
/// every specifier evaluation, so a script always reads a VM as it stands now
/// and nothing here has to be kept current. Setting `name` is the rename verb,
/// which the gateway runs, recording a refusal on the command being answered;
/// its settings are written through its `setting` elements.
@MainActor
@objc(VMScriptObject)
package final class VMScriptObject: NSObject {
    nonisolated private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "VMScriptObject")

    /// The read every property answers from.
    private let info: VMInfo
    /// Where a write runs.
    private weak var gateway: VMScriptingGateway?

    init(_ info: VMInfo, gateway: VMScriptingGateway) {
        self.info = info
        self.gateway = gateway
    }

    /// How the command vocabulary addresses the VM this stands for.
    nonisolated var selector: VMSelector { .id(info.id) }

    // MARK: - Properties

    @objc var uniqueID: String { info.id.uuidString }

    @objc var name: String {
        get { info.name }
        set { gateway?.rename(info.id, to: newValue) }
    }

    /// The `VM state` enumerator for the VM's status, as the Apple event code
    /// the dictionary gives it.
    @objc var state: NSNumber { NSNumber(value: info.state.status.scriptingCode) }

    /// The `VM state group` enumerator for the VM's status's group, as the
    /// Apple event code the dictionary gives it.
    @objc var stateGroup: NSNumber { NSNumber(value: info.state.status.group.scriptingCode) }

    /// What ``VMStateReport/failure`` is of, as its wire name.
    @objc var failureKind: String? { info.state.failure?.kind.rawValue }

    /// What ``VMStateReport/failure``'s error said.
    @objc var failureMessage: String? { info.state.failure?.message }

    /// ``VMStateReport/operation`` as its wire name.
    @objc var operation: String? { info.state.operation?.rawValue }

    /// ``VMStateReport/owed`` as their wire names.
    @objc var owedWork: [String] { info.state.owed.map(\.rawValue) }

    @objc var sessionID: String? { info.state.session?.id.uuidString }

    /// ``VMSessionReport/guest`` as its wire name.
    @objc var guestState: String? { info.state.session?.guest?.rawValue }

    /// ``VMSessionReport/pendingStop`` as its wire name.
    @objc var pendingStop: String? { info.state.session?.pendingStop?.rawValue }

    @objc var shutdownRequestInFlight: Bool { info.state.session?.shutdownRequestInFlight ?? false }

    /// ``VMStateReport/network`` as its wire name.
    @objc var networkAttachment: String? { info.state.network?.rawValue }

    @objc var guestOperatingSystem: String { info.guestOS.rawValue }

    @objc var processorCount: Int { info.cpuCount }

    /// Guest memory in gigabytes — the unit the `memory` configuration key
    /// reads and writes, so one number means one thing on every surface.
    @objc var memory: Double { Double(info.memoryBytes) / Double(1 << 30) }

    /// The `VM network mode` enumerator for ``VMInfo/networkMode``, as the
    /// Apple event code the dictionary gives it.
    @objc var networkMode: NSNumber? {
        info.networkMode.map { NSNumber(value: VMScriptNetworkMode($0).code) }
    }

    @objc var networkMembership: String? { info.networkMembership }

    @objc var networkName: String? { info.networkName?.title }

    @objc var macAddress: String? { info.macAddress }

    @objc var ipAddress: String? { info.state.address.address }

    /// ``VMStateReport/agentStatus`` as its wire name.
    @objc var agentStatus: String? { info.state.agentStatus?.rawValue }

    /// ``VMInfo/guestAgent`` as its wire name.
    @objc var agentVersion: String? { info.guestAgent?.rawValue }

    @objc var hasSavedState: Bool { info.hasSavedState }

    @objc var savedStateVersion: String? { info.savedStateKernovaVersion }

    @objc var ephemeral: Bool { info.isEphemeral }

    @objc var snapshotCount: Int { info.snapshotCount }

    @objc var hasSnapshots: Bool { info.hasSnapshots }

    @objc var tags: [String]? { info.tags }

    @objc var creationDate: Date { info.createdAt }

    @objc var lastRunDate: Date? { info.lastRunAt }

    @objc var bundlePath: String { info.bundlePath }

    /// The Cocoa key of the property or element the dictionary reads `field`
    /// by — the key `Kernova.sdef` gives that term, which
    /// `KernovaScriptingDefinitionTests` checks — or `nil` for a field no term
    /// reads.
    static func key(carrying field: VMInfo.Field) -> String? {
        switch field {
        case .id: #keyPath(VMScriptObject.uniqueID)
        case .name: #keyPath(VMScriptObject.name)
        // Each of its fields is a property of its own (`keys(carrying:)`).
        case .state: nil
        case .guestOS: #keyPath(VMScriptObject.guestOperatingSystem)
        case .cpuCount: #keyPath(VMScriptObject.processorCount)
        case .memoryBytes: #keyPath(VMScriptObject.memory)
        case .networkMode: #keyPath(VMScriptObject.networkMode)
        case .networkMembership: #keyPath(VMScriptObject.networkMembership)
        case .networkName: #keyPath(VMScriptObject.networkName)
        case .macAddress: #keyPath(VMScriptObject.macAddress)
        case .hasSavedState: #keyPath(VMScriptObject.hasSavedState)
        case .savedStateKernovaVersion: #keyPath(VMScriptObject.savedStateVersion)
        case .isEphemeral: #keyPath(VMScriptObject.ephemeral)
        case .snapshotCount: #keyPath(VMScriptObject.snapshotCount)
        case .hasSnapshots: #keyPath(VMScriptObject.hasSnapshots)
        case .guestAgent: #keyPath(VMScriptObject.agentVersion)
        case .bundlePath: #keyPath(VMScriptObject.bundlePath)
        case .agents: Self.guestAgentsKey
        case .tags: #keyPath(VMScriptObject.tags)
        case .createdAt: #keyPath(VMScriptObject.creationDate)
        case .lastRunAt: #keyPath(VMScriptObject.lastRunDate)
        }
    }

    /// The Cocoa keys of the properties the dictionary reads `field` of a
    /// VM's state by, as ``key(carrying:)`` gives one for a ``VMInfo`` field.
    static func keys(carrying field: VMStateReport.Field) -> [String] {
        switch field {
        case .status: [#keyPath(VMScriptObject.state), #keyPath(VMScriptObject.stateGroup)]
        case .failure: [#keyPath(VMScriptObject.failureKind), #keyPath(VMScriptObject.failureMessage)]
        case .operation: [#keyPath(VMScriptObject.operation)]
        case .owed: [#keyPath(VMScriptObject.owedWork)]
        case .session:
            [
                #keyPath(VMScriptObject.sessionID), #keyPath(VMScriptObject.guestState),
                #keyPath(VMScriptObject.pendingStop), #keyPath(VMScriptObject.shutdownRequestInFlight),
            ]
        case .network: [#keyPath(VMScriptObject.networkAttachment)]
        case .agentStatus: [#keyPath(VMScriptObject.agentStatus)]
        case .address: [#keyPath(VMScriptObject.ipAddress)]
        }
    }

    // MARK: - Elements

    /// The literal KVC key the dictionary's `storage disk` element is declared
    /// with.
    nonisolated static let storageDisksKey = "storageDisks"

    /// The literal KVC key the dictionary's `guest agent` element is declared
    /// with.
    nonisolated static let guestAgentsKey = "guestAgents"

    /// The literal KVC key the dictionary's `snapshot` element is declared
    /// with.
    nonisolated static let snapshotsKey = "snapshots"

    /// The literal KVC key the dictionary's `setting` element is declared
    /// with.
    nonisolated static let settingsKey = "settings"

    /// The literal KVC key the dictionary's `shared directory` element is
    /// declared with.
    nonisolated static let sharedDirectoriesKey = "sharedDirectories"

    /// The literal KVC key the dictionary's `USB accessory` element is
    /// declared with, here and on the application.
    nonisolated static let usbAccessoriesKey = "usbAccessories"

    /// The literal KVC key the dictionary's `remembered USB accessory` element
    /// is declared with.
    nonisolated static let rememberedUSBAccessoriesKey = "rememberedUSBAccessories"

    /// Every disk the VM attaches, in attachment order, measured
    /// for the command being answered — see
    /// ``VMScriptingGateway/storageDisks(of:)``.
    @objc var storageDisks: [VMStorageDiskScriptObject] {
        gateway?.storageDisks(of: info.id) ?? []
    }

    /// ``VMInfo/agents``, in its order.
    @objc var guestAgents: [VMGuestAgentScriptObject] {
        info.agents.enumerated().map { VMGuestAgentScriptObject($0.element, at: $0.offset, of: info.id) }
    }

    /// The VM's snapshots, newest first — see
    /// ``VMScriptingGateway/snapshots(of:)``.
    @objc var snapshots: [VMSnapshotScriptObject] {
        gateway?.snapshots(of: info.id) ?? []
    }

    /// The named-element accessor Cocoa resolves `snapshot "…"` through —
    /// see ``VMScriptingGateway/snapshot(named:of:)``.
    @objc(valueInSnapshotsWithName:)
    func valueInSnapshots(withName name: String) -> VMSnapshotScriptObject? {
        gateway?.snapshot(named: name, of: info.id)
    }

    /// The settings the VM's guest has — see
    /// ``VMScriptingGateway/settings(of:)``.
    @objc var settings: [VMSettingScriptObject] {
        gateway?.settings(of: info.id) ?? []
    }

    /// The named-element accessor Cocoa resolves `setting "…"` through, which
    /// refuses a key in the core's words — see
    /// ``VMScriptingGateway/setting(named:of:)``.
    @objc(valueInSettingsWithName:)
    func valueInSettings(withName name: String) -> VMSettingScriptObject? {
        gateway?.setting(named: name, of: info.id)
    }

    /// The folders the VM shares with its guest, in the order it shares them
    /// — see ``VMScriptingGateway/sharedDirectories(of:)``.
    @objc var sharedDirectories: [VMSharedDirectoryScriptObject] {
        gateway?.sharedDirectories(of: info.id) ?? []
    }

    /// The named-element accessor Cocoa resolves `shared directory "…"`
    /// through, by a path or a share's name — see
    /// ``VMScriptingGateway/sharedDirectory(named:of:)``.
    @objc(valueInSharedDirectoriesWithName:)
    func valueInSharedDirectories(withName name: String) -> VMSharedDirectoryScriptObject? {
        gateway?.sharedDirectory(named: name, of: info.id)
    }

    /// The USB accessories the VM's guest holds — see
    /// ``VMScriptingGateway/usbAccessories(of:)``.
    @objc var usbAccessories: [VMUSBAccessoryScriptObject] {
        gateway?.usbAccessories(of: info.id) ?? []
    }

    /// The named-element accessor Cocoa resolves `USB accessory "…"` of a VM
    /// through — see ``VMScriptingGateway/usbAccessory(named:attachedTo:)``.
    ///
    /// KVC capitalizes only the key's first letter.
    @objc(valueInUsbAccessoriesWithName:)
    func valueInUSBAccessories(withName name: String) -> VMUSBAccessoryScriptObject? {
        gateway?.usbAccessory(named: name, attachedTo: info.id)
    }

    /// The USB accessories the VM takes back automatically — see
    /// ``VMScriptingGateway/rememberedUSBAccessories(of:)``.
    @objc var rememberedUSBAccessories: [VMRememberedUSBAccessoryScriptObject] {
        gateway?.rememberedUSBAccessories(of: info.id) ?? []
    }

    /// The named-element accessor Cocoa resolves `remembered USB accessory
    /// "…"` through, by a key or a name — see
    /// ``VMScriptingGateway/rememberedUSBAccessory(named:of:)``.
    @objc(valueInRememberedUSBAccessoriesWithName:)
    func valueInRememberedUSBAccessories(withName name: String) -> VMRememberedUSBAccessoryScriptObject? {
        gateway?.rememberedUSBAccessory(named: name, of: info.id)
    }

    /// Takes a snapshot of the VM for `make new snapshot at` it — see
    /// ``VMScriptingGateway/makeSnapshot(of:name:notes:)``.
    func makeSnapshot(name: String?, notes: String?) {
        gateway?.makeSnapshot(of: info.id, name: name, notes: notes)
    }

    /// Shares the folder at the full path `path` with the VM's guest for
    /// `make new shared directory at` it — see
    /// ``VMScriptingGateway/makeSharedDirectory(of:path:readOnly:)``.
    func makeSharedDirectory(path: String, readOnly: Bool) {
        gateway?.makeSharedDirectory(of: info.id, path: path, readOnly: readOnly)
    }

    /// Refuses `make new` at a VM of every element a script adds none of: a
    /// storage disk, a guest agent, a setting, a USB accessory, a remembered
    /// USB accessory. A snapshot's and a shared directory's make never reach
    /// this (``VMCreateScriptCommand``).
    ///
    /// Cocoa's own answer allocates the element's class with `init()`, which
    /// none of their classes has — so it would trap.
    package nonisolated override func newScriptingObject(
        of objectClass: AnyClass, forValueForKey key: String, withContentsValue contentsValue: Any?,
        properties: [String: Any]
    ) -> Any? {
        let refusal =
            switch key {
            case Self.guestAgentsKey: VMScriptingGateway.cannotMakeGuestAgent
            case Self.settingsKey: VMScriptingGateway.cannotMakeSetting
            case Self.usbAccessoriesKey: VMScriptingGateway.cannotMakeUSBAccessory
            case Self.rememberedUSBAccessoriesKey: VMScriptingGateway.cannotMakeRememberedUSBAccessory
            default: VMScriptingGateway.cannotMakeStorageDisk
            }
        MainActor.assumeIsolated { gateway?.refuseToMake(refusal) }
        return nil
    }

    /// Where Cocoa re-inserts a snapshot a `move` removed: there is no order
    /// to move one in, so there is nothing to insert. Without it, Cocoa's KVC
    /// falls back to a setter the element has none of, which raises.
    @objc(insertInSnapshots:)
    func insertInSnapshots(_ snapshot: Any) {}

    /// The positional spelling of ``insertInSnapshots(_:)``: the snapshots are
    /// ordered newest first, so the position names nothing.
    @objc(insertInSnapshots:atIndex:)
    func insertInSnapshots(_ snapshot: Any, at index: Int) {}

    /// Where Cocoa removes a snapshot by index, which only a `move` reaches —
    /// every `delete` naming a snapshot, one reference or a list of them, goes
    /// to ``VMScriptingGateway/delete(_:in:for:)`` — and
    /// ``VMScriptingGateway/refuseToMoveSnapshot()`` refuses.
    @objc(removeFromSnapshotsAtIndex:)
    func removeFromSnapshots(at index: Int) {
        gateway?.refuseToMoveSnapshot()
    }

    // MARK: - Specifier

    /// How a script names this VM back — `virtual machine id "…"` of the
    /// application, which is the one form no rename or reorder invalidates.
    package nonisolated override var objectSpecifier: NSScriptObjectSpecifier? {
        Self.specifier(for: info.id)
    }

    /// `virtual machine id "…"` of the application, for the VM `id` identifies.
    nonisolated static func specifier(for id: UUID) -> NSScriptObjectSpecifier? {
        guard let application = NSScriptClassDescription(for: NSApplication.self) else {
            Self.logger.log(.fault, "NSApplication has no scripting class description")
            assertionFailure("NSApplication has no scripting class description")
            return nil
        }
        return NSUniqueIDSpecifier(
            containerClassDescription: application,
            containerSpecifier: nil,
            key: VMScriptingRoot.virtualMachinesKey,
            uniqueID: id.uuidString)
    }
}

// MARK: - VM state

extension VMStatus {
    /// The Apple event code the dictionary's `VM state` enumeration gives this
    /// status's term — the other half of its enumerators in `Kernova.sdef`,
    /// which `KernovaScriptingDefinitionTests` checks.
    var scriptingCode: FourCharCode {
        switch self {
        case .stopped: FourCharCode(scriptingCode: "KsSt")
        case .initialBoot: FourCharCode(scriptingCode: "KsIb")
        case .suspended: FourCharCode(scriptingCode: "KsSu")
        case .running: FourCharCode(scriptingCode: "KsRn")
        case .paused: FourCharCode(scriptingCode: "KsPs")
        case .heldByAnotherCopy: FourCharCode(scriptingCode: "KsHc")
        case .preparing: FourCharCode(scriptingCode: "KsPr")
        }
    }
}

// MARK: - VM network mode

/// The dictionary's `VM network mode` enumeration, in Swift — the other half
/// of its enumerators in `Kernova.sdef`, which `KernovaScriptingDefinitionTests`
/// checks.
///
/// A mode whose word is also a `network kind` term takes that enumerator's
/// code, so `network mode of virtual machine 1 is nat` compares the one
/// constant `nat` names.
enum VMScriptNetworkMode {
    case nat
    case bridged
    case hostOnly

    /// The term `mode` is named by. Exhaustive, so a new mode has to be given
    /// a term before it compiles.
    init(_ mode: VMNetworkMode) {
        switch mode {
        case .nat: self = .nat
        case .bridged: self = .bridged
        case .hostOnly: self = .hostOnly
        }
    }

    /// The mode an Apple event naming `code` names, `nil` for a code from no
    /// vocabulary this app writes.
    init?(code: FourCharCode) {
        guard let mode = VMNetworkMode.allCases.first(where: { Self($0).code == code }) else { return nil }
        self.init(mode)
    }

    /// The Apple event code the dictionary gives this case's term.
    var code: FourCharCode {
        switch self {
        case .nat: VMScriptNetworkKind.nat.code
        case .bridged: FourCharCode(scriptingCode: "KnBr")
        case .hostOnly: VMScriptNetworkKind.hostOnly.code
        }
    }

    /// The mode this term names.
    var mode: VMNetworkMode {
        switch self {
        case .nat: .nat
        case .bridged: .bridged
        case .hostOnly: .hostOnly
        }
    }
}

// MARK: - VM state group

extension VMStateBucket {
    /// The Apple event code the dictionary's `VM state group` enumeration
    /// gives this group's term — the other half of its enumerators in
    /// `Kernova.sdef`, which `KernovaScriptingDefinitionTests` checks.
    ///
    /// Every group is spelled like a `VM state` term and takes that
    /// enumerator's code, so `state group of virtual machine 1 is running`
    /// compares the one constant `running` names.
    var scriptingCode: FourCharCode {
        switch self {
        case .running: VMStatus.running.scriptingCode
        case .suspended: VMStatus.suspended.scriptingCode
        case .stopped: VMStatus.stopped.scriptingCode
        case .heldByAnotherCopy: VMStatus.heldByAnotherCopy.scriptingCode
        case .preparing: VMStatus.preparing.scriptingCode
        }
    }
}

// MARK: - Apple event codes

extension FourCharCode {
    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "ScriptingCode")

    /// The Apple event code four ASCII characters spell.
    ///
    /// Every caller passes a literal that also appears as a `code` attribute in
    /// `Kernova.sdef`; anything else is a typo rather than input.
    init(scriptingCode text: String) {
        let bytes = Array(text.utf8)
        guard bytes.count == 4 else {
            Self.logger.log(
                .fault,
                "Apple event code '\(text, privacy: .public)' is not four ASCII characters")
            assertionFailure("Apple event code '\(text)' is not four ASCII characters")
            self = 0
            return
        }
        self = bytes.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }
}
