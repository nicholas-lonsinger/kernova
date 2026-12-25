import Foundation
import KernovaClipboardItems
import KernovaCommandModel
import KernovaLogging
import Observation

/// App-wide user preferences backed by `UserDefaults`, and the one place
/// anything reads or writes them.
///
/// Distinct from per-VM `VMConfiguration`: this holds settings that apply to the
/// whole app and live in the standard defaults domain.
///
/// Each accessor reports its read and write to `Observation`, so reading a
/// preference inside `withObservationTracking` — or an `@Observable`-driven
/// view — wakes on the next write through this object. The store holds the
/// value; nothing else keeps a copy.
///
/// `@unchecked Sendable` because it holds no mutable state of its own: its
/// `UserDefaults` is not marked `Sendable` though Apple documents it thread-safe
/// ([UserDefaults](https://developer.apple.com/documentation/foundation/userdefaults), "Thread Safety"),
/// and its `ObservationRegistrar` is `Sendable`. A read from any thread — the
/// clipboard's paste ceiling is read off the main actor — is therefore sound.
@Observable
package final class AppPreferences: @unchecked Sendable {
    /// Shared production instance over the standard defaults domain.
    @MainActor package static let shared = AppPreferences(defaults: .standard)

    private static let logger = KernovaLogger(subsystem: "app.kernova", category: "AppPreferences")

    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The literal `UserDefaults` key strings.
    ///
    /// Renaming one orphans the value every existing install has already stored
    /// under the old string, so each key stays as written — including where its
    /// namespacing reads inconsistently against its neighbours.
    private enum Keys {
        static let alwaysShowAdvancedOptions = "alwaysShowAdvancedOptions"
        static let collapsedSidebarSections = "KernovaSidebarCollapsedSections"
        static let sidebarViewOptions = "KernovaSidebarViewOptions"
        static let sidebarSelection = "KernovaSidebarSelection"
        static let vmOrder = "vmOrder"
        static let vmBundleFileNumbers = "KernovaVMBundleFileNumbers"
        /// Followed by the VM's identifier.
        static let vmLocalHostStatePrefix = "KernovaVMLocalHostState."
        static let quitTerminatesApp = "quitTerminatesApp"
        static let menuBarQuitReminderDismissed = "menuBarQuitReminderDismissed"
        static let agentInstallPromptDisabled = "agentInstallPromptDisabled"
        static let mainToolbarNewVMCollapseIndex = "KernovaMainToolbarNewVMCollapseIndex"
        static let allowDuplicateMachineIDBoot = "allowDuplicateMachineIDBoot"
        static let duplicateMachineIDQuestionDismissed = "duplicateMachineIDQuestionDismissed"
        static let ephemeralSettingsBannerDismissed = "ephemeralSettingsBannerDismissed"
        static let cloneKeepsMachineID = "cloneKeepsMachineID"
        static let clipboardMaxPasteBytes = "clipboardMaxPasteBytes"
        static let disabledReservedShortcuts = "disabledReservedShortcuts"
    }

    // MARK: - Observed Access

    /// Reads `keyPath`'s value, registering the read with any observation
    /// tracking the caller.
    private func observed<Value>(_ keyPath: KeyPath<AppPreferences, Value>, _ read: () -> Value) -> Value {
        access(keyPath: keyPath)
        return read()
    }

    /// Stores `newValue` through `write` and wakes the observers of `keyPath`,
    /// unless it already is the value — an unchanged write neither touches the
    /// store nor wakes anyone.
    ///
    /// A `label` marks a setting the user chose, and a change to it is logged;
    /// the state the app keeps for itself (selection, order) has none.
    private func assign<Value: Equatable>(
        _ keyPath: KeyPath<AppPreferences, Value>, to newValue: Value, label: String? = nil,
        write: (Value) -> Void
    ) {
        guard newValue != self[keyPath: keyPath] else { return }
        if let label {
            Self.logger.log(
                .notice, "Setting \(label, privacy: .public)=\(String(describing: newValue), privacy: .public)")
        }
        withMutation(keyPath: keyPath) { write(newValue) }
    }

    // MARK: - Inverted Storage

    /// Reads the inverse of the boolean stored under the given key, so an unset
    /// key yields a `true` default.
    ///
    /// Every `true`-defaulting preference is stored through this pair, under a
    /// key naming the inverse it literally holds, so no defaults are registered.
    private func invertedBool(forKey key: String) -> Bool {
        !defaults.bool(forKey: key)
    }

    /// Writes the inverse of `value` under the given key, the counterpart of
    /// ``invertedBool(forKey:)``.
    private func setInvertedBool(_ value: Bool, forKey key: String) {
        defaults.set(!value, forKey: key)
    }

    /// When `true`, advanced menu actions (e.g. *Start in Recovery Mode*) are
    /// always visible.
    ///
    /// When `false` (the default), they are revealed only while holding the
    /// Option (⌥) key, as Option-alternate menu items.
    package var alwaysShowAdvancedOptions: Bool {
        get { observed(\.alwaysShowAdvancedOptions) { defaults.bool(forKey: Keys.alwaysShowAdvancedOptions) } }
        set {
            assign(\.alwaysShowAdvancedOptions, to: newValue, label: "always show advanced options") {
                defaults.set($0, forKey: Keys.alwaysShowAdvancedOptions)
            }
        }
    }

    /// Identifiers of the sidebar sections the user has collapsed; every other
    /// section is expanded.
    package var collapsedSidebarSections: [String] {
        get {
            observed(\.collapsedSidebarSections) {
                defaults.array(forKey: Keys.collapsedSidebarSections) as? [String] ?? []
            }
        }
        set {
            assign(\.collapsedSidebarSections, to: newValue) { defaults.set($0, forKey: Keys.collapsedSidebarSections) }
        }
    }

    /// How the sidebar narrows, orders and groups the library, defaulting to
    /// ``SidebarViewOptions/init()``.
    ///
    /// A filter value the library no longer lists — a deleted tag or named
    /// network — is kept as stored: the filter menu offers to clear it.
    var sidebarViewOptions: SidebarViewOptions {
        get {
            observed(\.sidebarViewOptions) {
                decoded(SidebarViewOptions.self, forKey: Keys.sidebarViewOptions) ?? SidebarViewOptions()
            }
        }
        set { assign(\.sidebarViewOptions, to: newValue) { setEncoded($0, forKey: Keys.sidebarViewOptions) } }
    }

    /// The most recently selected sidebar row, or `nil` when none is.
    var sidebarSelection: SidebarRowKey? {
        get { observed(\.sidebarSelection) { decoded(SidebarRowKey.self, forKey: Keys.sidebarSelection) } }
        set { assign(\.sidebarSelection, to: newValue) { setEncoded($0, forKey: Keys.sidebarSelection) } }
    }

    /// The value stored as JSON under `key`, each config field that does not
    /// decode at its fallback (``JSONDecoder/decodeRepairing(_:from:)``) — or
    /// `nil` when none is stored or it does not decode as `type` even so, a
    /// failure logged and the caller's default standing in for the value.
    private func decoded<Value: Decodable>(_ type: Value.Type, forKey key: String) -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try JSONDecoder().decodeRepairing(type, from: data)
        } catch {
            Self.logger.log(
                .error,
                "Stored \(key, privacy: .public) did not decode; using the default: \(error.localizedDescription, privacy: .public)"
            )
            return nil
        }
    }

    /// Stores `value` as JSON under `key`, or removes the key for `nil`; a
    /// value that fails to encode is logged and leaves the stored one.
    private func setEncoded<Value: Encodable>(_ value: Value?, forKey key: String) {
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }
        do {
            defaults.set(try JSONEncoder().encode(value), forKey: key)
        } catch {
            Self.logger.log(
                .error,
                "Could not store \(key, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// The user's custom VM ordering, or `nil` when no order has been saved yet.
    ///
    /// Entries that no longer parse as a UUID are dropped on read.
    var vmOrder: [UUID]? {
        get {
            observed(\.vmOrder) { defaults.stringArray(forKey: Keys.vmOrder)?.compactMap { UUID(uuidString: $0) } }
        }
        set { assign(\.vmOrder, to: newValue) { defaults.set($0?.map(\.uuidString), forKey: Keys.vmOrder) } }
    }

    /// The bundle directory each VM was last built from, by identifier: the
    /// directory's ``VMBundleIdentity/fileNumber``. An identifier with no
    /// entry has not been bound to a directory.
    ///
    /// Entries that no longer parse are dropped on read.
    var vmBundleFileNumbers: [UUID: UInt64] {
        get {
            observed(\.vmBundleFileNumbers) {
                let stored = defaults.dictionary(forKey: Keys.vmBundleFileNumbers) as? [String: String] ?? [:]
                let entries = stored.compactMap { key, value -> (UUID, UInt64)? in
                    guard let id = UUID(uuidString: key), let fileNumber = UInt64(value) else { return nil }
                    return (id, fileNumber)
                }
                return Dictionary(entries, uniquingKeysWith: { first, _ in first })
            }
        }
        set {
            assign(\.vmBundleFileNumbers, to: newValue) {
                defaults.set(
                    Dictionary(uniqueKeysWithValues: $0.map { ($0.key.uuidString, String($0.value)) }),
                    forKey: Keys.vmBundleFileNumbers)
            }
        }
    }

    /// The part of VM `id`'s host state this Mac keeps apart from its bundle
    /// (``VMLocalHostState``), while that bundle is the directory `fileNumber`
    /// numbers (``VMBundleIdentity/fileNumber``) — a new VM's for any other
    /// directory.
    ///
    /// Read only as a bundle's host state is (``VMBundleStateFile/hostState``),
    /// which is what publishes it, so it reports nothing to `Observation`.
    func localHostState(ofVM id: UUID, inDirectory fileNumber: UInt64) -> VMLocalHostState {
        guard let kept = defaults.dictionary(forKey: Keys.vmLocalHostStatePrefix + id.uuidString),
            kept[LocalHostStateKeys.directory] as? String == String(fileNumber)
        else { return VMLocalHostState() }
        return VMLocalHostState(
            startsAutomaticallyOnLaunch: kept[LocalHostStateKeys.startsAutomaticallyOnLaunch] as? Bool ?? false,
            clipboardPassthroughEnabled: kept[LocalHostStateKeys.clipboardPassthroughEnabled] as? Bool ?? false)
    }

    /// Keeps `state` as ``localHostState(ofVM:inDirectory:)`` answers it for
    /// VM `id` in the directory `fileNumber` numbers.
    ///
    /// One entry per VM, under a key of its own, so two copies of Kernova
    /// writing for different VMs replace nothing of each other's.
    func setLocalHostState(_ state: VMLocalHostState, ofVM id: UUID, inDirectory fileNumber: UInt64) {
        guard state != localHostState(ofVM: id, inDirectory: fileNumber) else { return }
        let key = Keys.vmLocalHostStatePrefix + id.uuidString
        guard state != VMLocalHostState() else {
            defaults.removeObject(forKey: key)
            return
        }
        defaults.set(
            [
                LocalHostStateKeys.directory: String(fileNumber),
                LocalHostStateKeys.startsAutomaticallyOnLaunch: state.startsAutomaticallyOnLaunch,
                LocalHostStateKeys.clipboardPassthroughEnabled: state.clipboardPassthroughEnabled,
            ] as [String: Any],
            forKey: key)
    }

    /// The keys of one VM's entry.
    private enum LocalHostStateKeys {
        static let directory = "directory"
        static let startsAutomaticallyOnLaunch = "startsAutomaticallyOnLaunch"
        static let clipboardPassthroughEnabled = "clipboardPassthroughEnabled"
    }

    /// Whether a GUI-origin quit (⌘Q, the app menu's soft-quit item, the Dock's
    /// Quit) keeps Kernova resident in the menu bar with its VMs running instead
    /// of terminating it, defaulting to `true`.
    package var keepInMenuBarOnQuit: Bool {
        get { observed(\.keepInMenuBarOnQuit) { invertedBool(forKey: Keys.quitTerminatesApp) } }
        set {
            assign(\.keepInMenuBarOnQuit, to: newValue, label: "keep in menu bar") {
                setInvertedBool($0, forKey: Keys.quitTerminatesApp)
            }
        }
    }

    /// Whether the user dismissed the "still running in the menu bar" reminder
    /// popover shown on a soft quit.
    package var menuBarQuitReminderDismissed: Bool {
        get { observed(\.menuBarQuitReminderDismissed) { defaults.bool(forKey: Keys.menuBarQuitReminderDismissed) } }
        set {
            assign(\.menuBarQuitReminderDismissed, to: newValue, label: "menu bar quit reminder dismissed") {
                defaults.set($0, forKey: Keys.menuBarQuitReminderDismissed)
            }
        }
    }

    /// Whether the sidebar's guest-agent install nudge is turned off for every
    /// VM, defaulting to `false`.
    ///
    /// Suppresses only the gentle `.waiting` prompt, matching the scope of the
    /// per-VM `VMHostState.agentInstallNudgeDismissed` flag it overrides.
    package var agentInstallPromptDisabled: Bool {
        get { observed(\.agentInstallPromptDisabled) { defaults.bool(forKey: Keys.agentInstallPromptDisabled) } }
        set {
            assign(\.agentInstallPromptDisabled, to: newValue, label: "app-wide agent install prompt disabled") {
                defaults.set($0, forKey: Keys.agentInstallPromptDisabled)
            }
        }
    }

    /// The main toolbar index New VM was removed from while the sidebar is
    /// collapsed, or `nil` when it sits in the toolbar.
    ///
    /// Mirroring the removal here is what lets the next launch tell it apart from
    /// a deliberate customization removal, and put the item back in the slot it
    /// came from.
    package var mainToolbarNewVMCollapseIndex: Int? {
        get {
            observed(\.mainToolbarNewVMCollapseIndex) {
                defaults.object(forKey: Keys.mainToolbarNewVMCollapseIndex) as? Int
            }
        }
        set {
            assign(\.mainToolbarNewVMCollapseIndex, to: newValue) {
                defaults.set($0, forKey: Keys.mainToolbarNewVMCollapseIndex)
            }
        }
    }

    /// Whether a start refused because another active VM has the same machine
    /// identifier asks the user whether to start anyway, defaulting to `false`.
    package var allowsDuplicateMachineIDOverride: Bool {
        get { observed(\.allowsDuplicateMachineIDOverride) { defaults.bool(forKey: Keys.allowDuplicateMachineIDBoot) } }
        set {
            assign(\.allowsDuplicateMachineIDOverride, to: newValue, label: "allow duplicate machine ID override") {
                defaults.set($0, forKey: Keys.allowDuplicateMachineIDBoot)
            }
        }
    }

    /// Whether the user chose not to be asked the question
    /// ``allowsDuplicateMachineIDOverride`` asks, so that every bring-up beside
    /// a VM sharing its machine identity starts without asking while that
    /// setting is on.
    package var duplicateMachineIDQuestionDismissed: Bool {
        get {
            observed(\.duplicateMachineIDQuestionDismissed) {
                defaults.bool(forKey: Keys.duplicateMachineIDQuestionDismissed)
            }
        }
        set {
            assign(
                \.duplicateMachineIDQuestionDismissed, to: newValue, label: "duplicate machine ID question dismissed"
            ) {
                defaults.set($0, forKey: Keys.duplicateMachineIDQuestionDismissed)
            }
        }
    }

    /// Whether the user turned off the Ephemeral Mode notice that the settings
    /// a revert restores go back at the next shutdown — the VM Settings banner
    /// and the `kernova` notice alike.
    package var ephemeralSettingsBannerDismissed: Bool {
        get {
            observed(\.ephemeralSettingsBannerDismissed) {
                defaults.bool(forKey: Keys.ephemeralSettingsBannerDismissed)
            }
        }
        set {
            assign(\.ephemeralSettingsBannerDismissed, to: newValue, label: "Ephemeral Mode settings banner dismissed")
            {
                defaults.set($0, forKey: Keys.ephemeralSettingsBannerDismissed)
            }
        }
    }

    /// What Clone makes of a VM that offers both outcomes, defaulting to New
    /// Machine.
    package var cloneOutcome: CloneOutcome {
        get { observed(\.cloneOutcome) { defaults.bool(forKey: Keys.cloneKeepsMachineID) ? .exactCopy : .newMachine } }
        set {
            assign(\.cloneOutcome, to: newValue, label: "clone outcome") {
                defaults.set($0 == .exactCopy, forKey: Keys.cloneKeepsMachineID)
            }
        }
    }

    /// What Clone makes of the VM `configuration` describes: ``cloneOutcome``,
    /// or Exact Copy where New Machine is absent
    /// (``VMConfiguration/offersNewMachineClone``). `nil` is no VM, which
    /// offers both.
    func cloneOutcome(for configuration: VMConfiguration?) -> CloneOutcome {
        configuration?.offersNewMachineClone == false ? .exactCopy : cloneOutcome
    }

    /// Ceiling on the total of one paste's file representations, in bytes.
    ///
    /// Always one of `ClipboardPasteLimit.choices`: an unset key and any value
    /// off the ladder both resolve to the nearest offered stop, so no
    /// enforcement point ever sees a ceiling with no derivation behind it.
    package var clipboardMaxPasteBytes: Int {
        get {
            observed(\.clipboardMaxPasteBytes) {
                ClipboardPasteLimit.resolve(defaults.object(forKey: Keys.clipboardMaxPasteBytes) as? Int)
            }
        }
        set {
            assign(\.clipboardMaxPasteBytes, to: newValue, label: "clipboard max paste bytes") {
                defaults.set($0, forKey: Keys.clipboardMaxPasteBytes)
            }
        }
    }

    /// The reserved shortcuts the user turned off; every other one is on, so
    /// an unset key leaves them all on.
    ///
    /// A stored name no ``ReservedShortcut`` case carries is dropped on read.
    package var disabledReservedShortcuts: Set<ReservedShortcut> {
        get {
            observed(\.disabledReservedShortcuts) {
                Set(
                    (defaults.stringArray(forKey: Keys.disabledReservedShortcuts) ?? [])
                        .compactMap(ReservedShortcut.init(rawValue:)))
            }
        }
        set {
            assign(\.disabledReservedShortcuts, to: newValue, label: "reserved shortcuts off") {
                defaults.set($0.map(\.rawValue).sorted(), forKey: Keys.disabledReservedShortcuts)
            }
        }
    }

    /// Turns `shortcut` on or off.
    package func setReservedShortcut(_ shortcut: ReservedShortcut, isOn: Bool) {
        var disabled = disabledReservedShortcuts
        if isOn {
            disabled.remove(shortcut)
        } else {
            disabled.insert(shortcut)
        }
        disabledReservedShortcuts = disabled
    }

    /// The Clone menu items for the VM `configuration` describes: `primary`
    /// makes what ``cloneOutcome(for:)`` resolves to, and `alternate` the
    /// other outcome — `nil` where only one is offered.
    package func cloneMenuItems(
        for configuration: VMConfiguration?
    ) -> (primary: CloneMenuItem, alternate: CloneMenuItem?) {
        let primary = cloneOutcome(for: configuration)
        let other: CloneOutcome = primary == .newMachine ? .exactCopy : .newMachine
        let offersOther = other == .exactCopy || configuration?.offersNewMachineClone != false
        return (CloneMenuItem(outcome: primary), offersOther ? CloneMenuItem(outcome: other) : nil)
    }
}

/// One Clone menu item: the outcome it makes, and its title.
package struct CloneMenuItem: Equatable {
    let outcome: CloneOutcome

    package var title: String { "\(AppCommandTitle.clone) as \(outcome.displayName)" }
}

extension CloneOutcome {
    /// How every app surface names the outcome.
    package var displayName: String {
        switch self {
        case .newMachine: "New Machine"
        case .exactCopy: "Exact Copy"
        }
    }
}
