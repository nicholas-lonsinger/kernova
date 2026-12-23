#if os(Linux)
import KernovaDBus

/// Mutter's display configuration, as `org.gnome.Mutter.DisplayConfig` reaches it on a session bus. The interface is
/// described only in Mutter's source (`data/dbus-interfaces/org.gnome.Mutter.DisplayConfig.xml`).
package struct MutterDisplayConfig: Sendable {
    /// `org.gnome.Mutter.DisplayConfig`, the bus name and the interface.
    static let name = "org.gnome.Mutter.DisplayConfig"
    /// `/org/gnome/Mutter/DisplayConfig`.
    static let path: DBusObjectPath = "/org/gnome/Mutter/DisplayConfig"

    /// `ApplyMonitorsConfig`'s method 1. Method 2, persistent, puts up GNOME's keep-these-settings dialog and
    /// reverts unless the user answers.
    private static let temporary: UInt32 = 1
    private static let stateSignature: DBusSignature =
        "ua((ssss)a(siiddada{sv})a{sv})a(iiduba(ssss)a{sv})a{sv}"
    private static let logicalMonitorType = DBusSignature(stringLiteral: "(iiduba(ssa{sv}))").types[0]
    private static let monitorType = DBusSignature(stringLiteral: "(ssa{sv})").types[0]

    private let connection: DBusBusConnection

    /// Mutter as reached over `connection`.
    package init(connection: DBusBusConnection) {
        self.connection = connection
    }

    /// The configuration in effect (`GetCurrentState`).
    package func currentState() throws(DBusServiceError) -> MutterDisplayState {
        let body = try connection.callMethod(
            destination: Self.name, path: Self.path, interface: Self.name, member: "GetCurrentState",
            expecting: Self.stateSignature)
        return try MutterDisplayState(body)
    }

    /// Applies `state` with every logical monitor at `scale`, for as long as Mutter keeps the configuration
    /// (`ApplyMonitorsConfig`).
    package func apply(_ state: MutterDisplayState, scaledBy scale: UInt32) throws(DBusServiceError) {
        let logicalMonitors = state.layout.logicalMonitors.map { logical in
            DBusValue.struct([
                .int32(logical.x), .int32(logical.y), .double(Double(scale)), .uint32(logical.transform),
                .boolean(logical.isPrimary),
                .array(
                    elementType: Self.monitorType,
                    logical.monitors.map {
                        .struct([.string($0.connector), .string($0.modeID), Self.properties($0.properties)])
                    }),
            ])
        }
        var properties: [String: DBusValue] = [:]
        if let layoutMode = state.layout.mode { properties["layout-mode"] = .variant(.uint32(layoutMode)) }
        _ = try connection.callMethod(
            destination: Self.name, path: Self.path, interface: Self.name, member: "ApplyMonitorsConfig",
            body: [
                .uint32(state.serial), .uint32(Self.temporary),
                .array(elementType: Self.logicalMonitorType, logicalMonitors), Self.properties(properties),
            ],
            expecting: "")
    }

    /// Calls `onChange`, on the connection's reader thread, when Mutter's configuration changes, and when its bus
    /// name changes owner, as GNOME Shell starting or restarting does. The subscriptions last as long as the
    /// connection.
    package func observeChanges(_ onChange: @escaping @Sendable () -> Void) throws(DBusServiceError) {
        let rules = [
            DBusMatchRule(sender: Self.name, path: Self.path, interface: Self.name, member: "MonitorsChanged"),
            DBusMatchRule(
                sender: DBusBus.name, path: DBusBus.path, interface: DBusBus.interface, member: "NameOwnerChanged",
                arg0: Self.name),
        ]
        for rule in rules {
            do throws(DBusCallError) {
                _ = try connection.subscribe(rule) { _ in onChange() }
            } catch {
                throw .call(error)
            }
        }
    }

    /// An `a{sv}` of `entries`, whose values are variants.
    private static func properties(_ entries: [String: DBusValue]) -> DBusValue {
        .array(
            elementType: .dictEntry(key: .string, value: .variant),
            entries.sorted { $0.key < $1.key }.map { .dictEntry(key: .string($0.key), value: $0.value) })
    }
}

/// What `GetCurrentState` answers, as far as restating it at another scale takes.
package struct MutterDisplayState: Sendable {
    /// What Mutter knows this state by: it refuses a request naming another.
    package var serial: UInt32
    package var layout: Layout

    package init(serial: UInt32, layout: Layout) {
        self.serial = serial
        self.layout = layout
    }

    /// What is on the display.
    package struct Layout: Sendable, Hashable {
        /// The `layout-mode` to send back; nil where the mode cannot be changed, as Mutter refuses a request naming it
        /// there.
        package var mode: UInt32?
        package var logicalMonitors: [LogicalMonitor]

        package init(mode: UInt32? = nil, logicalMonitors: [LogicalMonitor]) {
            self.mode = mode
            self.logicalMonitors = logicalMonitors
        }

        /// Whether every logical monitor is at `scale`.
        package func isScaled(by scale: UInt32) -> Bool {
            logicalMonitors.allSatisfy { $0.scale == Double(scale) }
        }
    }

    package struct LogicalMonitor: Sendable, Hashable {
        package var x: Int32
        package var y: Int32
        package var scale: Double
        package var transform: UInt32
        package var isPrimary: Bool
        package var monitors: [Monitor]

        package init(x: Int32, y: Int32, scale: Double, transform: UInt32, isPrimary: Bool, monitors: [Monitor]) {
            self.x = x
            self.y = y
            self.scale = scale
            self.transform = transform
            self.isPrimary = isPrimary
            self.monitors = monitors
        }
    }

    package struct Monitor: Sendable, Hashable {
        package var connector: String
        /// The current mode's ID.
        package var modeID: String
        /// The variants to restate, under the names `ApplyMonitorsConfig` takes: Mutter takes an absent one as its
        /// default.
        package var properties: [String: DBusValue]

        package init(connector: String, modeID: String, properties: [String: DBusValue] = [:]) {
            self.connector = connector
            self.modeID = modeID
            self.properties = properties
        }
    }

    /// Reads `GetCurrentState`'s body, whose signature was checked.
    fileprivate init(_ body: [DBusValue]) throws(DBusServiceError) {
        /// The property names the state has, and the names `ApplyMonitorsConfig` takes them under.
        let restated = [
            ("is-underscanning", "underscanning"), ("color-mode", "color-mode"), ("rgb-range", "rgb-range"),
        ]
        var monitors: [String: (modeID: String?, properties: [String: DBusValue])] = [:]
        for value in try DBusServiceError.read({ () throws(DBusValueMismatch) in try body[1].arrayElements() }) {
            let (connector, modeID, properties) = try DBusServiceError.read { () throws(DBusValueMismatch) in
                let fields = try value.structFields()
                var modeID: String?
                for mode in try fields[1].arrayElements() {
                    let mode = try mode.structFields()
                    if try mode[6].stringKeyedEntries()["is-current"]?.variantContent().boolean() == true {
                        modeID = try mode[0].string()
                    }
                }
                let has = try fields[2].stringKeyedEntries()
                var properties: [String: DBusValue] = [:]
                for (read, sent) in restated { properties[sent] = has[read] }
                return (try fields[0].structFields()[0].string(), modeID, properties)
            }
            monitors[connector] = (modeID, properties)
        }

        var logicalMonitors: [LogicalMonitor] = []
        for value in try DBusServiceError.read({ () throws(DBusValueMismatch) in try body[2].arrayElements() }) {
            var (logical, connectors) = try DBusServiceError.read { () throws(DBusValueMismatch) in
                let fields = try value.structFields()
                let logical = LogicalMonitor(
                    x: try fields[0].int32(), y: try fields[1].int32(), scale: try fields[2].double(),
                    transform: try fields[3].uint32(), isPrimary: try fields[4].boolean(), monitors: [])
                let connectors = try fields[5].arrayElements().map { spec throws(DBusValueMismatch) in
                    try spec.structFields()[0].string()
                }
                return (logical, connectors)
            }
            for connector in connectors {
                guard let monitor = monitors[connector] else { throw .missingProperty("monitor \(connector)") }
                guard let modeID = monitor.modeID else { throw .missingProperty("current mode of \(connector)") }
                logical.monitors.append(Monitor(connector: connector, modeID: modeID, properties: monitor.properties))
            }
            logicalMonitors.append(logical)
        }

        let (serial, layoutMode) = try DBusServiceError.read { () throws(DBusValueMismatch) in
            let properties = try body[3].stringKeyedEntries()
            let changeable =
                try properties["supports-changing-layout-mode"]?.variantContent().boolean() == true
            return (
                try body[0].uint32(),
                changeable ? try properties["layout-mode"]?.variantContent().uint32() : nil
            )
        }
        self.init(serial: serial, layout: Layout(mode: layoutMode, logicalMonitors: logicalMonitors))
    }
}

/// The layouts Mutter has been asked to scale and has not. Each is asked about once until the display has the scale, so
/// the asking ends whatever Mutter answers, though each apply is itself a change that is read again.
package struct MutterScaleAttempts: Sendable {
    private let scale: UInt32
    private var asked: Set<MutterDisplayState.Layout> = []

    /// None yet for `scale`.
    package init(scale: UInt32) {
        self.scale = scale
    }

    /// Whether to ask for the scale of a Mutter whose display is laid out as `layout`: not where it has the scale, which
    /// forgets every asking, nor where Mutter was asked about this layout since it last had it.
    package mutating func shouldApply(to layout: MutterDisplayState.Layout) -> Bool {
        guard !layout.isScaled(by: scale) else {
            asked.removeAll()
            return false
        }
        return asked.insert(layout).inserted
    }
}
#endif
