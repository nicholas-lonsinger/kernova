import Foundation
import KernovaCommandModel
import KernovaKit

/// When a key takes a write, and which capability answers that for a given VM.
///
/// The predicate itself stays in ``VMCapabilityCatalog`` — this only says which
/// of them a key is gated on, and answers the presentation question
/// ``ConfigurationKeyDescriptor/editableWhileRunning`` asks.
enum VMConfigurationKeyGate: Hashable, Sendable {
    /// Only while the VM's hardware is not pinned by a live session or a saved
    /// state.
    case atRest
    /// Wherever the VM's state takes a settings edit, a live session included:
    /// the value is read at a moment other than boot. An operation holding the
    /// VM — a bring-up among them — refuses it.
    case live
    /// Wherever the VM's state takes an edit of how the host presents it
    /// (``VMEditClasses/hostPresentation``), which neither a session nor a
    /// saved state reads — so a bring-up, a save, a capture and a Force Stop
    /// all take it.
    case presentation
    /// The network a VM joins — a hot swap on a running VM, except for the
    /// value that takes its device away.
    case networkMode
    /// A property of the network device the VM already has, which hot-swaps
    /// with the attachment.
    case networkDevice
    /// Which network of its mode the device joins: a hot swap on a running VM,
    /// and a move a suspended VM of some modes takes beside its saved state.
    case networkMembership

    /// Whether a running VM can take a write of a key gated on this.
    var editableWhileRunning: Bool { self != .atRest }
}

/// What a key's write needs beyond the settings it edits.
struct VMConfigurationWriteContext: Sendable {
    /// The VM's restore points, which an Ephemeral Mode enable pins its
    /// baseline from.
    let snapshots: VMSnapshotManifest
    /// What this build authorizes, which decides the networks a write may
    /// move the VM onto.
    let entitlements: EntitlementService
    /// The library's named networks, which a membership names and whose kind
    /// a VM on one runs in.
    let networks: VMNetworkDirectory.State
    /// The CPU and memory bounds this Mac holds a guest to.
    let resourceLimits: VMResourceLimits
    /// The app-wide install reminder, which decides whether a VM's own choice
    /// takes a change.
    let agentInstallReminder: AgentInstallReminder

    init(
        snapshots: VMSnapshotManifest, entitlements: EntitlementService, networks: VMNetworkDirectory.State,
        resourceLimits: VMResourceLimits, agentInstallReminder: AgentInstallReminder
    ) {
        self.snapshots = snapshots
        self.entitlements = entitlements
        self.networks = networks
        self.resourceLimits = resourceLimits
        self.agentInstallReminder = agentInstallReminder
    }

    /// What `instance`, and the `library` holding it, hold for a key's write
    /// to read.
    @MainActor
    init(_ instance: VMInstance, in library: VMLibrary) {
        self.init(
            snapshots: instance.snapshotManifest, entitlements: library.entitlements,
            networks: library.networks.state, resourceLimits: library.virtualizationHost.resourceLimits,
            agentInstallReminder: AgentInstallReminder(
                isOffForAllVMs: library.preferences.agentInstallPromptDisabled))
    }
}

/// One dotted configuration key: what it is called, what it reads, and what a
/// written value has to be.
///
/// Reading a key and writing back what it answered changes nothing, which is
/// what makes `get` output valid `set` input.
package struct VMConfigurationKey: Sendable {
    /// A key whose value lives in the VM's configuration.
    struct ConfigurationField: Sendable {
        /// The value as `set` accepts it back.
        let read: @Sendable (VMConfiguration) -> String
        /// Applies a value, refusing with ``CommandError/invalidArgument(_:)``
        /// one this key cannot take.
        let write: @Sendable (String, inout VMConfiguration, VMConfigurationWriteContext) throws -> Void
        /// Why the value this key ended up holding cannot stand — `nil` when it
        /// can.
        ///
        /// Read off the *whole* candidate once every assignment in the batch has
        /// landed, so a key another key in the same call makes inert, or leaves
        /// naming something the VM still needs, is judged on the result rather
        /// than on the order the two arrived in. Asked only of a key the call
        /// actually moved, so writing back what a read answered stays a no-op.
        let refusalOnResult: @Sendable (VMConfiguration, VMConfigurationWriteContext) -> String?
    }

    /// A key whose value lives in the VM's host state.
    struct HostStateField: Sendable {
        /// The value as `set` accepts it back.
        let read: @Sendable (VMHostState) -> String
        /// Parses a value into the change it makes, refusing with
        /// ``CommandError/invalidArgument(_:)`` one this key cannot take.
        ///
        /// Every refusal is made here or by ``refusalOnResult``, before any
        /// file is touched: the change itself cannot fail, so a batch's
        /// host-state half never refuses after its configuration half has
        /// landed.
        let change: @Sendable (String, VMConfigurationWriteContext) throws -> (inout VMHostState) -> Void
        /// Why the value this key ended up holding cannot stand — `nil` when it
        /// can — read off the host state every host-state assignment in the
        /// batch produced from what the VM holds. Asked only of a key the call
        /// actually moved, so writing back what a read answered stays a no-op.
        let refusalOnResult: @Sendable (VMHostState, VMConfigurationWriteContext) -> String?
    }

    /// Which file holds the value, and how a written value lands there.
    enum Field: Sendable {
        case configuration(ConfigurationField)
        case hostState(HostStateField)
    }

    /// The dotted name a caller addresses the value by.
    let name: String
    /// One line naming the unit or the accepted values.
    let summary: String
    /// What its value is: its codec's kind, so the parser a write runs through
    /// is the kind's.
    let kind: ConfigurationValueKind
    /// When a write of this key is taken.
    let gate: VMConfigurationKeyGate
    /// Whether the key means anything for a guest of each OS at all. A key
    /// that does not apply is left out of a whole-VM read and refused when named.
    private let appliesToGuest: @Sendable (VMGuestOS) -> Bool
    /// The edit classes a write of this key holds beyond its gate's, for the
    /// consent its caller gave.
    private let classesGranted: @Sendable (Consent) -> VMEditClasses
    let field: Field

    /// A key over the VM's configuration, taken under `gate`, whose value is
    /// `codec`'s: read as `read` answers it, written as `codec` parses it.
    init<Value>(
        name: String,
        summary: String,
        gate: VMConfigurationKeyGate,
        applies: @escaping @Sendable (VMGuestOS) -> Bool = { _ in true },
        codec: ConfigurationCodec<Value>,
        read: @escaping @Sendable (VMConfiguration) -> Value,
        write:
            @escaping @Sendable (Value, inout VMConfiguration, VMConfigurationWriteContext)
            throws -> Void,
        refusalOnResult: @escaping @Sendable (VMConfiguration, VMConfigurationWriteContext) -> String? = {
            _, _ in nil
        }
    ) {
        self.name = name
        self.summary = summary
        kind = codec.kind
        self.gate = gate
        self.appliesToGuest = applies
        classesGranted = { _ in [] }
        field = .configuration(
            ConfigurationField(
                read: { codec.text(read($0)) },
                write: { text, config, context in try write(try codec.parse(text, name), &config, context) },
                refusalOnResult: refusalOnResult))
    }

    /// A key over the VM's host state, gated on `gate` —
    /// ``VMConfigurationKeyGate/live`` or ``VMConfigurationKeyGate/presentation``
    /// — whose value is `codec`'s, as the configuration's keys are.
    ///
    /// Its gate is asked before either file is touched, whether or not the
    /// value moves: host state commits after the configuration, where a
    /// refusal would leave the configuration landed without it. So an
    /// assignment that leaves the value where it is is refused wherever the
    /// gate is, an operation holding the VM among them.
    ///
    /// `classesGranted` names what the caller's consent lets a write of this
    /// key move beyond its gate's classes.
    init<Value>(
        name: String,
        summary: String,
        gate: VMConfigurationKeyGate = .live,
        applies: @escaping @Sendable (VMGuestOS) -> Bool = { _ in true },
        codec: ConfigurationCodec<Value>,
        readHostState: @escaping @Sendable (VMHostState) -> Value,
        changeHostState:
            @escaping @Sendable (Value, VMConfigurationWriteContext) throws
            -> (inout VMHostState) -> Void,
        refusalOnResult: @escaping @Sendable (VMHostState, VMConfigurationWriteContext) -> String? = {
            _, _ in nil
        },
        classesGranted: @escaping @Sendable (Consent) -> VMEditClasses = { _ in [] }
    ) {
        self.name = name
        self.summary = summary
        kind = codec.kind
        self.gate = gate
        self.appliesToGuest = applies
        self.classesGranted = classesGranted
        field = .hostState(
            HostStateField(
                read: { codec.text(readHostState($0)) },
                change: { text, context in try changeHostState(try codec.parse(text, name), context) },
                refusalOnResult: refusalOnResult))
    }

    /// Whether the key means anything for a `guestOS` guest.
    func applies(to guestOS: VMGuestOS) -> Bool { appliesToGuest(guestOS) }

    /// Whether the key means anything for the VM `configuration` describes.
    package func applies(_ configuration: VMConfiguration) -> Bool { applies(to: configuration.guestOS) }

    /// The value as `set` accepts it back.
    func read(_ settings: VMSettings) -> String {
        switch field {
        case .configuration(let field): field.read(settings.configuration)
        case .hostState(let field): field.read(settings.hostState)
        }
    }

    /// Lands `value` on `settings` the way a write does, refusing with
    /// ``CommandError/invalidArgument(_:)`` a value this key cannot take.
    ///
    /// The whole-result refusal is not asked here;
    /// ``accepts(_:settings:context:)`` adds it.
    func apply(
        _ value: String, to settings: inout VMSettings, context: VMConfigurationWriteContext
    ) throws {
        switch field {
        case .configuration(let field):
            try field.write(value, &settings.configuration, context)
        case .hostState(let field):
            try field.change(value, context)(&settings.hostState)
        }
    }

    /// Whether a write of `value` to `settings` would be taken on its value
    /// alone: this key's own parsing and refusals, and the whole-result refusal
    /// when the value moved. Nothing is written, and the VM's state is not
    /// consulted — that is the verb's gate.
    func accepts(
        _ value: String, settings: VMSettings, context: VMConfigurationWriteContext
    ) -> Bool {
        guard applies(settings.configuration) else { return false }
        var candidate = settings
        do {
            try apply(value, to: &candidate, context: context)
        } catch {
            return false
        }
        guard read(candidate) != read(settings) else { return true }
        return refusalOnResult(candidate, context: context) == nil
    }

    /// Why the value this key holds in `settings` cannot stand — `nil` when it
    /// can.
    func refusalOnResult(_ settings: VMSettings, context: VMConfigurationWriteContext) -> String? {
        switch field {
        case .configuration(let field): field.refusalOnResult(settings.configuration, context)
        case .hostState(let field): field.refusalOnResult(settings.hostState, context)
        }
    }

    /// ``accepts(_:settings:context:)`` against what `instance`, and the
    /// `library` holding it, hold.
    @MainActor
    func accepts(_ value: String, for instance: VMInstance, in library: VMLibrary) -> Bool {
        accepts(value, settings: instance.settings, context: VMConfigurationWriteContext(instance, in: library))
    }

    /// An assignment of `value` to this key.
    package func assigning(_ value: String) -> ConfigurationEntry {
        ConfigurationEntry(key: name, value: value)
    }

    /// An assignment of `value` to this key, spelled the way a read answers it.
    package func assigning(_ value: Bool) -> ConfigurationEntry {
        assigning(String(value))
    }

    /// How this key describes itself to a client listing the keyspace, which
    /// names no VM: whether a running VM takes it, for each guest it applies to.
    var descriptor: ConfigurationKeyDescriptor {
        ConfigurationKeyDescriptor(
            name: name, summary: summary, kind: kind,
            editableWhileRunning: Dictionary(
                uniqueKeysWithValues: VMGuestOS.allCases.filter(applies(to:)).map {
                    ($0.rawValue, gate.editableWhileRunning)
                }))
    }

    /// What a write of `value` under `consent` touches — the edit classes the
    /// permit for it is minted for: those of ``capability(writing:)``, and
    /// what `consent` grants this key.
    func editClasses(writing value: String, consent: Consent) -> VMEditClasses {
        let capability = capability(writing: value)
        guard let classes = capability.editClasses else {
            assertionFailure("The gate capability \(capability) names no edit class")
            return .all
        }
        return classes.union(classesGranted(consent))
    }

    /// The capability a write of `value` has to pass.
    ///
    /// Only the network mode's gate depends on the value: a device cannot be
    /// added or removed at runtime, so the mode that leaves the VM without one
    /// is not a hot swap however live the rest of the picker is.
    func capability(writing value: String) -> VMCapability {
        switch gate {
        case .atRest: .editConfiguration
        case .live: .editLiveConfiguration
        case .presentation: .editPresentation
        case .networkDevice: .switchNetworkMode
        case .networkMembership: .switchNetworkMembership
        case .networkMode:
            value == VMConfigurationKeyRegistry.noNetworkValue
                ? .editConfiguration : .switchNetworkMode
        }
    }
}

/// The keyspace `get` and `set` address, and the only place a configuration
/// value's name, spelling and gate are decided.
///
/// Every automation surface and every settings pane writes through
/// ``VMCommandCore/setConfiguration(_:assignments:consent:)`` with these keys,
/// so a key added here becomes addressable everywhere at once. ``keys`` order
/// is presentation order.
package enum VMConfigurationKeyRegistry {
    /// What the network mode key answers, and takes, for a VM with no network
    /// device at all.
    package static let noNetworkValue = "none"

    /// What the MAC address key takes for a fresh address. A read answers the
    /// address itself, never this.
    package static let newMACAddressValue = "new"

    static let keys: [VMConfigurationKey] = [
        cpus, memory, displayWidth, displayHeight, displayHiDPI, displaySizeToWindow,
        displayAutoResize, displayPreference, audioInput, audioOutput, inputDevices,
        inputSystemKeys, serialSocket, networkMode, networkBridgedInterface, networkMembership,
        networkMAC,
        autoStart, ephemeral, ephemeralBaseline, clipboardSharing, clipboardPassthrough,
        dropFiles, agentLogForwarding, agentInstallReminder,
    ]

    /// The key `name` addresses, or `nil` when the keyspace holds none.
    static func key(named name: String) -> VMConfigurationKey? {
        keys.first { $0.name == name }
    }

    // MARK: - Resources

    package static let cpus = VMConfigurationKey(
        name: "cpus",
        summary: "Virtual CPU cores, within what Virtualization allows on this Mac.",
        gate: .atRest,
        codec: .integer,
        read: \.cpuCount,
        write: { count, config, context in
            config.cpuCount = try ConfigurationValue.require(count, key: "cpus", in: context.resourceLimits.cpuCount)
        })

    package static let memory = VMConfigurationKey(
        name: "memory",
        summary: "Guest memory in gigabytes, to the nearest megabyte: 8, or 1.5 for 1536 MB.",
        gate: .atRest,
        codec: .gigabytes,
        read: \.memorySizeInGB,
        write: { size, config, context in
            config.memorySizeInGB = try ConfigurationValue.require(
                size, key: "memory", in: context.resourceLimits.memorySize)
        })

    // MARK: - Display

    package static let displayWidth = VMConfigurationKey(
        name: "display.width",
        summary: "Display width the guest lays out at; a Retina guest boots at twice this.",
        gate: .atRest,
        codec: .integer,
        read: \.displayBaseSize.width,
        write: { width, config, _ in
            let width = try ConfigurationValue.require(width, key: "display.width", in: config.displayBaseSizeBounds)
            config.setDisplayBaseSize(width: width, height: config.displayBaseSize.height)
        },
        refusalOnResult: sizedToWindowRefusal("display.width"))

    package static let displayHeight = VMConfigurationKey(
        name: "display.height",
        summary: "Display height the guest lays out at; a Retina guest boots at twice this.",
        gate: .atRest,
        codec: .integer,
        read: \.displayBaseSize.height,
        write: { height, config, _ in
            let height = try ConfigurationValue.require(
                height, key: "display.height", in: config.displayBaseSizeBounds)
            config.setDisplayBaseSize(width: config.displayBaseSize.width, height: height)
        },
        refusalOnResult: sizedToWindowRefusal("display.height"))

    package static let displayHiDPI = VMConfigurationKey(
        name: "display.hidpi",
        summary: "Boot a display that doesn\u{2019}t resize with its window at twice the pixels: true or false.",
        gate: .atRest,
        codec: .boolean,
        read: \.displayIsHiDPI,
        write: { hiDPI, config, _ in
            guard hiDPI != config.displayIsHiDPI else { return }
            config.displayHiDPI = hiDPI
            // While the display is sized to the window the stored trio is
            // the last boot's artifact and the next boot recomputes it; outside
            // that it is the resolution the VM boots at, so it carries the
            // change now.
            guard !config.displaySizesToWindow else { return }
            config.displayResolution = DisplayBootSizing.rescaled(
                config.displayResolution, to: DisplayDensity(hiDPI: hiDPI))
        },
        refusalOnResult: { config, _ in
            guard config.displayFollowsWindow else { return nil }
            return
                "display.hidpi doesn\u{2019}t apply while display.autoResize is on: the display takes the "
                + "screen\u{2019}s pixel density as it follows its window. Set display.autoResize=false to choose "
                + "the density."
        })

    package static let displaySizeToWindow = VMConfigurationKey(
        name: "display.sizeToWindow",
        summary: "Size the display to its window at each cold start: true or false.",
        gate: .atRest,
        codec: .boolean,
        read: \.displaySizesToWindow,
        write: { sizesToWindow, config, _ in
            guard sizesToWindow != config.displaySizesToWindow else { return }
            // Writing this key leaves the density the VM answers unchanged:
            // entering the mode the flag takes over from the stored trio,
            // and leaving it the trio takes over from the flag.
            let hiDPI = config.displayIsHiDPI
            config.displaySizesToWindow = sizesToWindow
            config.displayHiDPI = hiDPI
            guard !sizesToWindow, DisplayDensity(hiDPI: hiDPI) != config.displayDensity else { return }
            config.displayResolution = DisplayBootSizing.rescaled(
                config.displayResolution, to: DisplayDensity(hiDPI: hiDPI))
        })

    package static let displayAutoResize = VMConfigurationKey(
        name: "display.autoResize",
        summary: "Let the guest follow the window as it is resized: true or false.",
        gate: .live,
        codec: .boolean,
        read: \.displayAutoResizes,
        write: { autoResizes, config, _ in config.displayAutoResizes = autoResizes })

    package static let displayPreference = VMConfigurationKey(
        name: "display.preference",
        summary: "Where the display opens: inline, popOut or fullscreen.",
        gate: .presentation,
        codec: .choice(of: VMDisplayPreference.self),
        readHostState: \.displayPreference,
        changeHostState: { preference, _ in { $0.displayPreference = preference } })

    // MARK: - Audio and Input

    package static let audioInput = VMConfigurationKey(
        name: "audio.input",
        summary: "Let the guest capture from this Mac's audio input: true or false.",
        gate: .atRest,
        codec: .boolean,
        read: \.audioInputEnabled,
        write: { enabled, config, _ in config.audioInputEnabled = enabled })

    package static let audioOutput = VMConfigurationKey(
        name: "audio.output",
        summary: "Play the guest's sound through this Mac: true or false.",
        gate: .atRest,
        codec: .boolean,
        read: \.audioOutputEnabled,
        write: { enabled, config, _ in config.audioOutputEnabled = enabled })

    package static let inputDevices = VMConfigurationKey(
        name: "input.devices",
        summary: "The keyboard and pointer a macOS guest sees: automatic, mac or usb.",
        gate: .atRest,
        applies: { $0 == .macOS },
        codec: .choice(of: VMInputDeviceMode.self),
        read: \.inputDeviceMode,
        write: { mode, config, _ in config.inputDeviceMode = mode })

    package static let inputSystemKeys = VMConfigurationKey(
        name: "input.systemKeys",
        summary: "When system hot keys go to the guest: never, fullscreenOnly or always.",
        codec: .choice(of: VMSystemKeyForwarding.self),
        readHostState: \.systemKeyForwarding,
        changeHostState: { forwarding, _ in { $0.systemKeyForwarding = forwarding } })

    package static let serialSocket = VMConfigurationKey(
        name: "serial.socket",
        summary: "Expose the serial port over a local UNIX socket: true or false.",
        codec: .boolean,
        readHostState: \.serialSocketRelayEnabled,
        changeHostState: { enabled, _ in { $0.serialSocketRelayEnabled = enabled } })

    // MARK: - Network

    package static let networkMode = VMConfigurationKey(
        name: "network.mode",
        summary: "The network the guest joins: none, nat, bridged or hostOnly.",
        gate: .networkMode,
        codec: .networkMode,
        read: \.effectiveNetworkMode,
        write: { mode, config, context in
            let before = config
            config.applyNetworkMode(mode)
            guard mode != nil else { return }
            try requireAttachableNetwork(movingFrom: before, to: config, context: context)
        },
        refusalOnResult: namedNetworkRefusal)

    package static let networkBridgedInterface = VMConfigurationKey(
        name: "network.bridgedInterface",
        summary: "BSD name of the interface a bridged guest attaches to; empty is automatic.",
        gate: .networkDevice,
        codec: .text,
        read: { $0.bridgedInterfaceIdentifier ?? "" },
        write: { value, config, _ in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            config.bridgedInterfaceIdentifier = trimmed.isEmpty ? nil : trimmed
        })

    package static let networkMembership = VMConfigurationKey(
        name: "network.membership",
        summary:
            "Which network of its mode a nat or hostOnly guest joins: common, the one every "
            + "other guest in the mode joins; isolated, a network of its own; or a named "
            + "network, by name or identifier, which only the guests naming it join.",
        gate: .networkMembership,
        codec: .text,
        read: { $0.networkMembership.rawValue },
        write: { value, config, context in
            let before = config
            config.networkMembership = try membership(value, networks: context.networks)
            try requireAttachableNetwork(movingFrom: before, to: config, context: context)
        },
        refusalOnResult: membershipRefusal)

    /// The membership `value` spells: `common`, `isolated`, a network's
    /// identifier, or the name of one `networks` lists.
    ///
    /// An identifier is taken whether or not the library lists it, so a read
    /// written back stays a no-op; only a name needs the list.
    static func membership(_ value: String, networks: VMNetworkDirectory.State) throws -> VMNetworkMembership {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let membership = VMNetworkMembership(rawValue: trimmed) { return membership }
        guard let networks = networks.listed else {
            throw CommandError.invalidArgument(VMNetworkDirectory.unreadableMessage)
        }
        if let network = NameRule.sibling(named: trimmed, in: networks, name: \.name) {
            return .network(network.id)
        }
        let named = networks.map(\.name)
        throw CommandError.invalidArgument(
            "network.membership takes common, isolated, or a network\u{2019}s name or identifier"
                + (named.isEmpty ? "" : " (\(named.joined(separator: ", ")))")
                + ", not \u{201C}\(value)\u{201D}.")
    }

    /// Why the network the VM ends up on cannot stand, judged once both
    /// network keys have landed: a named network the library lists runs its
    /// VMs in its own kind, so a VM joins it only in that mode
    /// (``VMNamedNetwork/kind``), and a VM joining a named network joins one
    /// the library lists.
    private static func namedNetworkRefusal(
        _ config: VMConfiguration, context: VMConfigurationWriteContext
    ) -> String? {
        guard let joined = config.joinedNetwork, case .vmnet(let id) = joined,
            case .named(let networkID) = id.scope
        else { return nil }
        guard let networks = context.networks.listed else { return VMNetworkDirectory.unreadableMessage }
        guard let network = networks.first(where: { $0.id == networkID }) else {
            return unlistedNetworkRefusal
        }
        guard network.kind != id.kind else { return nil }
        return
            "\u{201C}\(network.name)\u{201D} is a \(network.mode.rawValue) network, so a guest on it "
            + "runs in that mode. Set network.mode=\(network.mode.rawValue) as well, or choose "
            + "another network.membership."
    }

    /// ``namedNetworkRefusal(_:context:)``, and a membership naming a network
    /// the library does not list whatever the VM's mode — the key's own value
    /// is refused where it is entered, not at the mode change that would make
    /// it count.
    private static func membershipRefusal(
        _ config: VMConfiguration, context: VMConfigurationWriteContext
    ) -> String? {
        if let networkID = config.networkMembership.namedNetwork {
            guard let networks = context.networks.listed else { return VMNetworkDirectory.unreadableMessage }
            if !networks.contains(where: { $0.id == networkID }) { return unlistedNetworkRefusal }
        }
        return namedNetworkRefusal(config, context: context)
    }

    private static let unlistedNetworkRefusal =
        "network.membership names a network this library does not list. "
        + "Set network.membership to common, isolated, or a network it lists."

    /// Refuses a write that moves the VM onto a network this build cannot
    /// attach (``EntitlementService/canAttach(_:)``), where the user enters it
    /// rather than at the next start. A VM already on
    /// such a network can still be moved off it, and a write that leaves the
    /// network where it is stays a no-op.
    private static func requireAttachableNetwork(
        movingFrom old: VMConfiguration, to new: VMConfiguration,
        context: VMConfigurationWriteContext
    ) throws {
        guard let network = new.joinedNetwork, network != old.joinedNetwork,
            !context.entitlements.canAttach(network)
        else { return }
        throw CommandError.unsupportedByBuild(capability: network.entitledCapability)
    }

    package static let networkMAC = VMConfigurationKey(
        name: "network.mac",
        summary:
            "The guest's MAC address as six colon-separated hex pairs, or \(newMACAddressValue) "
            + "for a fresh one; empty removes it.",
        gate: .atRest,
        codec: .text,
        read: { $0.macAddress ?? "" },
        write: { value, config, _ in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                config.macAddress = nil
                return
            }
            guard trimmed.lowercased() != newMACAddressValue else {
                config.macAddress = GuestMACAddress.random()
                return
            }
            guard let normalized = GuestMACAddress.normalized(trimmed) else {
                throw CommandError.invalidArgument(
                    "\u{201C}\(value)\u{201D} is not a MAC address a guest can send from. "
                        + "Give six colon-separated hex pairs, unicast and not all zero, "
                        + "or \(newMACAddressValue) for a fresh one.")
            }
            config.macAddress = normalized
        },
        refusalOnResult: { config, _ in
            guard config.networkEnabled, config.macAddress == nil else { return nil }
            return
                "A guest with a network device sends from a MAC address, and network.mac "
                + "names none. Give an address, or set network.mode=\(noNetworkValue) to take "
                + "the device away."
        })

    // MARK: - Startup

    package static let autoStart = VMConfigurationKey(
        name: "autoStart",
        summary: "Start the VM each time Kernova opens: true or false.",
        codec: .boolean,
        readHostState: \.startsAutomaticallyOnLaunch,
        changeHostState: { enabled, _ in { $0.startsAutomaticallyOnLaunch = enabled } })

    package static let ephemeral = VMConfigurationKey(
        name: "ephemeral",
        summary: "Return the VM to its baseline snapshot at every shutdown: true or false.",
        codec: .boolean,
        readHostState: \.ephemeralModeEnabled,
        changeHostState: { enabled, context in
            guard enabled else {
                return { $0.applyEphemeralMode(enabled: false, baseline: nil) }
            }
            let snapshots = context.snapshots
            guard snapshots.defaultEphemeralBaseline(preferring: nil) != nil else {
                throw CommandError.stepRequired(
                    StepRequirement(
                        message: "Ephemeral Mode returns the virtual machine to a snapshot, and "
                            + "this one has none. Take a snapshot first."))
            }
            return { hostState in
                hostState.applyEphemeralMode(
                    enabled: true,
                    baseline: snapshots.defaultEphemeralBaseline(
                        preferring: hostState.ephemeralBaselineSnapshotID))
            }
        })

    package static let ephemeralBaseline = VMConfigurationKey(
        name: "ephemeral.baseline",
        summary:
            "The snapshot Ephemeral Mode returns to, by identifier or name; setting one turns "
            + "the mode on.",
        codec: .text,
        readHostState: { $0.ephemeralBaselineSnapshotID?.uuidString ?? "" },
        changeHostState: { value, context in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            // What a read answers while the mode is off, so it writes back as
            // no change.
            guard !trimmed.isEmpty else { return { _ in } }
            guard
                let snapshot = NameRule.sibling(
                    identifiedOrNamedBy: trimmed, in: context.snapshots.ordered, id: \.id, name: \.name)
            else {
                throw CommandError.invalidArgument(
                    "This virtual machine has no snapshot \u{201C}\(trimmed)\u{201D}.")
            }
            return { $0.applyEphemeralMode(enabled: true, baseline: snapshot.id) }
        })

    // MARK: - Guest Agent

    package static let clipboardSharing = VMConfigurationKey(
        name: "clipboard.sharing",
        summary: "Share the clipboard with the guest: true or false.",
        codec: .boolean,
        readHostState: \.clipboardSharingEnabled,
        changeHostState: { enabled, _ in { $0.clipboardSharingEnabled = enabled } },
        classesGranted: clipboardPassthroughGrant)

    package static let clipboardPassthrough = VMConfigurationKey(
        name: "clipboard.passthrough",
        summary:
            "Share one clipboard both ways, with no copy command, which needs sharing on.",
        codec: .boolean,
        readHostState: \.clipboardPassthroughEnabled,
        changeHostState: { enabled, _ in { $0.clipboardPassthroughEnabled = enabled } },
        refusalOnResult: { hostState, _ in
            guard hostState.clipboardPassthroughEnabled, !hostState.clipboardSharingEnabled
            else { return nil }
            return
                "Automatic clipboard passthrough rides on clipboard sharing, which is off. "
                + "Set clipboard.sharing=true as well."
        },
        classesGranted: clipboardPassthroughGrant)

    /// What the consent to automatic clipboard passthrough grants a write of
    /// either clipboard flag: the class that starts it
    /// (``VMEditClasses/clipboardPassthroughGrant``).
    private static let clipboardPassthroughGrant: @Sendable (Consent) -> VMEditClasses = {
        $0.covers(.enableClipboardPassthrough) ? .clipboardPassthroughGrant : []
    }

    package static let dropFiles = VMConfigurationKey(
        name: "dropFiles",
        summary:
            "Drag files onto the display into the guest, and out of a macOS or GNOME Linux guest onto this Mac: true or false.",
        codec: .boolean,
        readHostState: \.dropFilesEnabled,
        changeHostState: { enabled, _ in { $0.dropFilesEnabled = enabled } })

    package static let agentLogForwarding = VMConfigurationKey(
        name: "agent.logForwarding",
        summary: "Forward the guest agent's log records to this Mac: true or false.",
        codec: .boolean,
        readHostState: \.agentLogForwardingEnabled,
        changeHostState: { enabled, _ in { $0.agentLogForwardingEnabled = enabled } })

    package static let agentInstallReminder = VMConfigurationKey(
        name: "agent.installReminder",
        summary: "Remind in the sidebar while the guest agent has not connected: true or false.",
        codec: .boolean,
        readHostState: { !$0.agentInstallNudgeDismissed },
        changeHostState: { reminds, _ in { $0.agentInstallNudgeDismissed = !reminds } },
        refusalOnResult: { _, context in
            context.agentInstallReminder.isOffForAllVMs ? agentInstallReminderOffForAllVMsRefusal : nil
        })

    /// What a write moving ``agentInstallReminder`` answers while the reminder
    /// is off for every VM.
    private static let agentInstallReminderOffForAllVMsRefusal =
        "The guest agent install reminder is turned off for all virtual machines in Settings → Reminders. "
        + "Turn it on there to change agent.installReminder."

    /// The refusal a size key owes while the display is sized to its window:
    /// every cold start recomputes the trio from the window, so a size written
    /// here would be overwritten before the guest ever laid out at it.
    private static func sizedToWindowRefusal(
        _ key: String
    ) -> @Sendable (VMConfiguration, VMConfigurationWriteContext) -> String? {
        { config, _ in
            guard config.displaySizesToWindow else { return nil }
            return
                "\(key) is recomputed from the window at every cold start while "
                + "display.sizeToWindow is on. Set display.sizeToWindow=false to choose the size."
        }
    }
}

/// How one kind of configuration value is spelled: the parser every key of
/// the kind writes through, and the spelling a read answers, which that parser
/// takes back.
///
/// A key takes its ``VMConfigurationKey/kind`` from its codec, so a key's kind
/// and the parser its writes run through are one choice.
struct ConfigurationCodec<Value>: Sendable {
    let kind: ConfigurationValueKind
    /// `text` as a value, refusing with ``CommandError/invalidArgument(_:)``
    /// text that spells none — `key` names the key in the refusal.
    let parse: @Sendable (_ text: String, _ key: String) throws -> Value
    /// `value` in the spelling ``parse`` takes back.
    let text: @Sendable (Value) -> String
}

extension ConfigurationCodec where Value == Bool {
    static var boolean: Self {
        Self(kind: .boolean, parse: ConfigurationValue.boolean, text: { ConfigurationTypedValue.boolean($0).text })
    }
}

extension ConfigurationCodec where Value == Int {
    /// A whole number; the key's write holds it to its bounds
    /// (``ConfigurationValue/require(_:key:in:)``).
    static var integer: Self {
        Self(kind: .integer, parse: ConfigurationValue.wholeNumber, text: { ConfigurationTypedValue.integer($0).text })
    }
}

extension ConfigurationCodec where Value == VMMemorySize {
    /// A number of gigabytes, rounded to the nearest megabyte: 8, or 1.5 for
    /// 1536 MB. The key's write holds it to its bounds.
    static var gigabytes: Self {
        Self(
            kind: .gigabytes, parse: ConfigurationValue.gigabytes, text: { ConfigurationTypedValue.gigabytes($0).text })
    }
}

extension ConfigurationCodec where Value == VMNetworkMode? {
    /// A network mode, or ``VMConfigurationKeyRegistry/noNetworkValue`` for no
    /// network device.
    static var networkMode: Self {
        Self(
            kind: .networkMode, parse: ConfigurationValue.networkMode,
            text: { ConfigurationTypedValue.networkMode($0).text })
    }
}

extension ConfigurationCodec where Value == String {
    /// Text, which the key's write reads as it needs.
    static var text: Self {
        Self(kind: .text, parse: { text, _ in text }, text: { $0 })
    }
}

extension ConfigurationCodec where Value: RawRepresentable & CaseIterable & Sendable, Value.RawValue == String {
    /// One of `Value`'s cases, by its raw value.
    static func choice(of _: Value.Type) -> Self {
        Self(kind: .choice, parse: { try ConfigurationValue.choice($0, key: $1) }, text: \.rawValue)
    }
}

/// A configuration value as its key's kind holds it — what a surface with
/// types of its own reads and writes in place of the text.
package enum ConfigurationTypedValue: Hashable, Sendable {
    case boolean(Bool)
    case integer(Int)
    case gigabytes(VMMemorySize)
    /// `nil` for no network device.
    case networkMode(VMNetworkMode?)
    /// A choice or text.
    case text(String)

    /// The spelling a read answers and a write takes back.
    package var text: String {
        switch self {
        case .boolean(let value): String(value)
        case .integer(let value): String(value)
        case .gigabytes(let size): size.gibibytesText
        case .networkMode(let mode): mode?.rawValue ?? VMConfigurationKeyRegistry.noNetworkValue
        case .text(let text): text
        }
    }
}

extension ConfigurationValueKind {
    /// `text`, spelled as a read answers it, as this kind's value — parsed by
    /// the codec every key of the kind writes through.
    ///
    /// - Throws: ``CommandError/invalidArgument(_:)`` for text the kind's
    ///   parser refuses, naming `key`.
    package func value(_ text: String, key: String) throws -> ConfigurationTypedValue {
        switch self {
        case .boolean: .boolean(try ConfigurationCodec.boolean.parse(text, key))
        case .integer: .integer(try ConfigurationCodec.integer.parse(text, key))
        case .gigabytes: .gigabytes(try ConfigurationCodec.gigabytes.parse(text, key))
        case .networkMode: .networkMode(try ConfigurationCodec.networkMode.parse(text, key))
        case .choice, .text: .text(text)
        }
    }
}

/// Turning a written value into a typed one, refusing rather than clamping —
/// a command line states what it would not do instead of doing something else.
enum ConfigurationValue {
    /// The spellings a written boolean takes, and the two it is read back as.
    private static let trueSpellings: Set<String> = ["true", "yes", "on", "1"]
    private static let falseSpellings: Set<String> = ["false", "no", "off", "0"]

    static func boolean(_ text: String, key: String) throws -> Bool {
        let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trueSpellings.contains(normalized) { return true }
        if falseSpellings.contains(normalized) { return false }
        throw CommandError.invalidArgument(
            "\(key) takes true or false, not \u{201C}\(text)\u{201D}.")
    }

    static func wholeNumber(_ text: String, key: String) throws -> Int {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw CommandError.invalidArgument(
                "\(key) takes a whole number, not \u{201C}\(text)\u{201D}.")
        }
        return value
    }

    /// `text` as a decimal count of gigabytes, rounded to the nearest megabyte.
    static func gigabytes(_ text: String, key: String) throws -> VMMemorySize {
        guard let value = VMMemorySize(gibibytesText: text) else {
            throw CommandError.invalidArgument(
                "\(key) takes a number of gigabytes, not \u{201C}\(text)\u{201D}.")
        }
        return value
    }

    /// `text` as a network mode, `nil` for
    /// ``VMConfigurationKeyRegistry/noNetworkValue``.
    static func networkMode(_ text: String, key: String) throws -> VMNetworkMode? {
        guard text != VMConfigurationKeyRegistry.noNetworkValue else { return nil }
        let mode: VMNetworkMode = try choice(text, key: key, also: [VMConfigurationKeyRegistry.noNetworkValue])
        return mode
    }

    /// `value`, refusing one outside `bounds`.
    static func require(_ value: Int, key: String, in bounds: InclusiveBounds<Int>) throws -> Int {
        guard bounds.contains(value) else {
            throw outOfBounds(key: key, lower: String(bounds.lower), upper: String(bounds.upper), value: String(value))
        }
        return value
    }

    /// `size`, refusing one outside `bounds`.
    static func require(
        _ size: VMMemorySize, key: String, in bounds: InclusiveBounds<VMMemorySize>
    ) throws -> VMMemorySize {
        guard bounds.contains(size) else {
            throw outOfBounds(
                key: key, lower: bounds.lower.gibibytesText, upper: bounds.upper.gibibytesText,
                value: size.gibibytesText)
        }
        return size
    }

    private static func outOfBounds(key: String, lower: String, upper: String, value: String) -> CommandError {
        .invalidArgument("\(key) takes \(lower) to \(upper), and \(value) is outside that.")
    }

    /// `text` as one of `T`'s cases, listing every accepted spelling when it
    /// names none — `also` for a spelling the caller handles outside the type.
    static func choice<T: RawRepresentable & CaseIterable>(
        _ text: String, key: String, also: [String] = []
    ) throws -> T where T.RawValue == String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = T(rawValue: trimmed) else {
            let accepted = (also + T.allCases.map(\.rawValue)).joined(separator: ", ")
            throw CommandError.invalidArgument(
                "\(key) takes one of \(accepted), not \u{201C}\(text)\u{201D}.")
        }
        return value
    }
}
