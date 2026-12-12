#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

/// Which item an operation failed on: the domain form of `ItemFailure`.
public struct ItemFailureValue: Sendable, Equatable {
    /// The item's path as byte components, its own name first.
    public var path: [Data]
    /// The errno the OS call failed with; 0 when none.
    var posixErrno: Int32
    /// The item ended before the size its header declared.
    var endedEarly: Bool

    /// Creates an item failure.
    public init(path: [Data], posixErrno: Int32 = 0, endedEarly: Bool = false) {
        self.path = path
        self.posixErrno = posixErrno
        self.endedEarly = endedEarly
    }
}

/// The domain form of the wire's `Error`: a RESET's payload, or an outcome's error.
public struct WireError: Error, Sendable, Equatable {
    /// What went wrong.
    public var code: ErrorCode
    /// The item, for READ_FAILED and WRITE_FAILED.
    public var item: ItemFailureValue?
    /// The errno an OS call failed with; 0 when none.
    public var posixErrno: Int32
    /// TOO_LARGE: the limit, in bytes.
    public var limit: UInt64
    /// FEATURE_UNAVAILABLE: why.
    public var absence: AbsenceReason
    /// On a connection close only: how long the receiver waits before dialing again.
    public var retryAfter: CoreDuration?
    /// Text for the receiver's log; never shown in UI.
    public var debugDetail: String

    /// Creates an error carrying `code` and whichever details apply.
    public init(
        _ code: ErrorCode, item: ItemFailureValue? = nil, posixErrno: Int32 = 0, limit: UInt64 = 0,
        absence: AbsenceReason = .unspecified, retryAfter: CoreDuration? = nil, debugDetail: String = ""
    ) {
        self.code = code
        self.item = item
        self.posixErrno = posixErrno
        self.limit = limit
        self.absence = absence
        self.retryAfter = retryAfter
        self.debugDetail = debugDetail
    }
}

/// Whether a feature is offered, with its parameters, or why not.
public enum Availability<Params: Sendable & Equatable>: Sendable, Equatable {
    /// Offered, with the feature's parameters.
    case available(Params)
    /// Not offered, and why.
    case absent(AbsenceReason, debugDetail: String)

    /// Whether the feature is offered.
    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    /// The parameters, when offered.
    var params: Params? {
        if case .available(let params) = self { return params }
        return nil
    }
}

/// A feature with no parameters of its own.
public struct NoParams: Sendable, Equatable {
    /// The one value.
    public init() {}
}

/// One feature as this side advertises it: its version and availability, with
/// the capability message encoded.
package struct LocalAdvert: Sendable, Equatable {
    /// The feature's exact-match version.
    package var version: UInt32
    /// Offered with the encoded capability message, or absent.
    package var availability: Availability<Data>

    /// Creates an advert.
    package init(version: UInt32, availability: Availability<Data>) {
        self.version = version
        self.availability = availability
    }
}

/// One status per feature, ordered by the feature's raw value.
public struct FeatureStatusTable: Sendable, Equatable {
    /// The table's rows, in feature order.
    private(set) var entries: [(feature: FeatureID, status: Availability<Data>)]

    /// Creates a table from rows in any order; a repeated feature keeps its first row.
    public init(_ rows: [(feature: FeatureID, status: Availability<Data>)] = []) {
        var sorted: [(feature: FeatureID, status: Availability<Data>)] = []
        for row in rows where !sorted.contains(where: { $0.feature == row.feature }) {
            sorted.append(row)
        }
        sorted.sort { $0.feature.rawValue < $1.feature.rawValue }
        entries = sorted
    }

    /// The feature's status; an unlisted feature is absent, `NOT_IMPLEMENTED`.
    public subscript(_ feature: FeatureID) -> Availability<Data> {
        entries.first { $0.feature == feature }?.status ?? .absent(.notImplemented, debugDetail: "")
    }

    /// Tables are equal when their rows are.
    public static func == (lhs: FeatureStatusTable, rhs: FeatureStatusTable) -> Bool {
        lhs.entries.count == rhs.entries.count
            && zip(lhs.entries, rhs.entries).allSatisfy { $0.feature == $1.feature && $0.status == $1.status }
    }
}

/// One side's role on a connection.
public enum PeerRole: Sendable, Equatable {
    /// Kernova's side.
    case host
    /// The agent of one GUI session.
    case sessionPeer
    /// The agent of the guest as a whole.
    case systemPeer
}

/// Where an agent is installed.
public enum InstallScope: Int, Sendable, Equatable {
    /// The host, or a development build run in place.
    case unspecified = 0
    /// One user's install.
    case user = 1
    /// The guest's system-wide install.
    case system = 2
}

/// The guest operating system's family.
public enum OSFamily: Int, Sendable, Equatable {
    /// Not stated.
    case unspecified = 0
    /// macOS.
    case macOS = 1
    /// Linux.
    case linux = 2
    /// Windows.
    case windows = 3
}

/// A CPU architecture.
public enum Architecture: Int, Sendable, Equatable {
    /// Not stated.
    case unspecified = 0
    /// 64-bit ARM.
    case arm64 = 1
    /// x86-64.
    case x86_64 = 2
}

/// Who a side claims to be: a normalized `PeerIdentity`.
public struct PeerClaim: Sendable, Equatable {
    /// The claimed role.
    public var role: PeerRole
    /// The claimed install scope.
    public var scope: InstallScope
    /// The guest OS family.
    public var os: OSFamily
    /// The OS version, as the OS spells it.
    public var osVersion: String
    /// The OS build.
    public var osBuild: String
    /// Linux only: the os-release ID.
    public var osDistribution: String
    /// The CPU architecture.
    public var architecture: Architecture
    /// SHA-256 of the update payload this install came from; empty when none.
    public var payloadHash: Data
    /// The display version.
    public var versionLabel: String
    /// 16 random bytes drawn once per process start; empty matches nothing.
    public var instanceID: Data

    /// Creates a claim.
    public init(
        role: PeerRole, scope: InstallScope = .unspecified, os: OSFamily = .unspecified, osVersion: String = "",
        osBuild: String = "", osDistribution: String = "", architecture: Architecture = .unspecified,
        payloadHash: Data = Data(), versionLabel: String = "", instanceID: Data = Data()
    ) {
        self.role = role
        self.scope = scope
        self.os = os
        self.osVersion = osVersion
        self.osBuild = osBuild
        self.osDistribution = osDistribution
        self.architecture = architecture
        self.payloadHash = payloadHash
        self.versionLabel = versionLabel
        self.instanceID = instanceID
    }
}

/// Whether a peer's session owns the guest's console.
public enum ConsoleState: Int, Sendable, Equatable {
    /// Not known.
    case unknown = 0
    /// Session peer: its session owns the console. System peer: a user session does.
    case on = 1
    /// Session peer: switched out, remote or locked out. System peer: no user session owns it.
    case off = 2
}

/// A peer's place in the guest's sessions: a normalized `PeerState`.
public struct PeerSessionState: Sendable, Equatable {
    /// Console ownership as the peer reports it.
    public var console: ConsoleState
    /// Session peer: its own session's identifier; fixed for the connection.
    public var sessionID: String
    /// Session peer: the session user's login name.
    public var userName: String
    /// System peer: the session that owns the console when `console` is `.on`; empty when the peer knows a user
    /// session owns it but not which.
    public var consoleSessionID: String

    /// Creates a state.
    public init(
        console: ConsoleState = .unknown, sessionID: String = "", userName: String = "", consoleSessionID: String = ""
    ) {
        self.console = console
        self.sessionID = sessionID
        self.userName = userName
        self.consoleSessionID = consoleSessionID
    }

    /// The console's owner as a system peer's report names it.
    enum ConsoleOwner: Sendable, Equatable {
        /// The session with this id.
        case session(String)
        /// No user session.
        case noUserSession
        /// No session named: the console unknown, or held by a user session the report does not identify.
        case unnamed
    }

    /// The console's owner this state names, read as a system peer's report.
    var consoleOwner: ConsoleOwner {
        switch console {
        case .on: consoleSessionID.isEmpty ? .unnamed : .session(consoleSessionID)
        case .off: .noUserSession
        case .unknown: .unnamed
        }
    }
}

/// Which connection of a process an id belongs to.
public struct ConnectionGeneration: Hashable, Comparable, Sendable {
    /// The generation's number.
    public var rawValue: UInt64

    /// Creates the generation `rawValue` names.
    public init(rawValue: UInt64) {
        self.rawValue = rawValue
    }

    /// Orders generations by number.
    public static func < (lhs: ConnectionGeneration, rhs: ConnectionGeneration) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// One power request: the hub's id on the host, the stream's on the peer.
public struct PowerRequestID: Hashable, Sendable {
    /// The connection the request belongs to.
    public var generation: ConnectionGeneration
    /// The request's number within it.
    public var rawValue: UInt64

    /// Creates a request id.
    public init(generation: ConnectionGeneration, rawValue: UInt64) {
        self.generation = generation
        self.rawValue = rawValue
    }
}

/// One update pull: the connection and the stream carrying it.
public struct UpdatePullID: Hashable, Sendable {
    /// The connection the pull belongs to.
    var generation: ConnectionGeneration
    /// The pull's stream.
    public var stream: StreamID

    /// Creates a pull id.
    public init(generation: ConnectionGeneration, stream: StreamID) {
        self.generation = generation
        self.stream = stream
    }
}

/// One policy-governed feature's setting.
public struct FeaturePolicyValue: Sendable, Equatable {
    /// The feature.
    public var feature: FeatureID
    /// The version `params` is encoded for.
    var version: UInt32
    /// Whether the VM's settings turn it on.
    var enabled: Bool
    /// The feature's policy message, encoded.
    var params: Data

    /// A setting of this build's version of `feature`, `params` encoded for it.
    public init(feature: FeatureID, enabled: Bool, params: Data = Data()) {
        self.init(
            feature: feature, version: FeatureDescriptor.lookup(feature)?.version ?? 0, enabled: enabled,
            params: params)
    }

    /// A setting as a far side sent it, `params` encoded for its `version` of the feature.
    package init(feature: FeatureID, version: UInt32, enabled: Bool, params: Data) {
        self.feature = feature
        self.version = version
        self.enabled = enabled
        self.params = params
    }
}

/// A full snapshot of the policy-governed features' settings, in feature order.
public struct PolicySnapshot: Sendable, Equatable {
    /// One entry per listed feature; a governed feature not listed is disabled.
    public private(set) var entries: [FeaturePolicyValue]

    /// Creates a snapshot; a repeated feature keeps its first entry.
    public init(_ entries: [FeaturePolicyValue] = []) {
        var kept: [FeaturePolicyValue] = []
        for entry in entries where !kept.contains(where: { $0.feature == entry.feature }) {
            kept.append(entry)
        }
        kept.sort { $0.feature.rawValue < $1.feature.rawValue }
        self.entries = kept
    }

    /// Whether the snapshot enables `feature`.
    func isEnabled(_ feature: FeatureID) -> Bool {
        entries.first { $0.feature == feature }?.enabled ?? false
    }
}

/// What one bundled update payload is.
public struct UpdateManifestValue: Sendable, Equatable {
    /// SHA-256 of the payload.
    public var payloadHash: Data
    /// The payload's size in bytes.
    public var payloadSize: UInt64
    /// How the payload is packaged.
    public var format: PayloadFormat
    /// The display version it installs.
    public var versionLabel: String

    /// Creates a manifest.
    public init(payloadHash: Data, payloadSize: UInt64, format: PayloadFormat, versionLabel: String = "") {
        self.payloadHash = payloadHash
        self.payloadSize = payloadSize
        self.format = format
        self.versionLabel = versionLabel
    }
}

/// One payload the host bundles, keyed by what it installs onto.
public struct BundledPayload: Sendable, Equatable {
    /// The OS family it installs on.
    var os: OSFamily
    /// The architecture it installs on.
    var architecture: Architecture
    /// The install scope it updates.
    var scope: InstallScope
    /// What the payload is.
    public var manifest: UpdateManifestValue
    /// Whether the host offers it as an update; when false it only names the payload a peer is measured against.
    var updatesInBand: Bool

    /// Creates a bundled payload.
    public init(
        os: OSFamily, architecture: Architecture, scope: InstallScope, manifest: UpdateManifestValue,
        updatesInBand: Bool
    ) {
        self.os = os
        self.architecture = architecture
        self.scope = scope
        self.manifest = manifest
        self.updatesInBand = updatesInBand
    }

    /// The bundle the host offers a peer claiming `claim`: its ``installBundle(from:for:)`` when it is the peer
    /// that updates its install — a USER install's session peer, a SYSTEM install's system peer — and none for
    /// any other.
    public static func bundle(from bundles: [BundledPayload], for claim: PeerClaim) -> BundledPayload? {
        switch (claim.role, claim.scope) {
        case (.sessionPeer, .user), (.systemPeer, .system): installBundle(from: bundles, for: claim)
        default: nil
        }
    }

    /// The bundle of the install a peer claiming `claim` runs from, whichever of its peers it is: its os and
    /// architecture's USER bundle for a USER install's session peer, the SYSTEM bundle for either peer of a
    /// SYSTEM install, none for a peer of no install. The first matching bundle wins.
    public static func installBundle(from bundles: [BundledPayload], for claim: PeerClaim) -> BundledPayload? {
        switch (claim.role, claim.scope) {
        case (.sessionPeer, .user), (.sessionPeer, .system), (.systemPeer, .system):
            bundles.first { $0.scope == claim.scope && $0.os == claim.os && $0.architecture == claim.architecture }
        default: nil
        }
    }

    /// What the host offers a peer claiming `claim`: its ``bundle(from:for:)``'s ``offered`` manifest.
    static func offer(from bundles: [BundledPayload], for claim: PeerClaim) -> UpdateManifestValue? {
        bundle(from: bundles, for: claim)?.offered
    }

    /// What the host offers as an update from this bundle: its manifest, when it updates in band.
    public var offered: UpdateManifestValue? { updatesInBand ? manifest : nil }
}

/// An app the guest reports as holding a power request.
public struct AppValue: Sendable, Equatable {
    /// The app's display name.
    public var displayName: String
    /// Its bundle identifier, desktop-file id or executable name.
    public var identifier: String
    /// Its process id.
    var processID: Int32

    /// Creates an app.
    public init(displayName: String, identifier: String = "", processID: Int32 = 0) {
        self.displayName = displayName
        self.identifier = identifier
        self.processID = processID
    }
}

/// What a peer's power adapter can do now: the `PowerCapability` it advertises.
public struct PowerOffer: Sendable, Equatable {
    /// The actions it can perform now.
    public var actions: [PowerAction]
    /// Whether it asks running apps to quit.
    var asksAppsToQuit: Bool
    /// The actions it can perform now without waiting for apps, independent of `actions`.
    var ignoringApps: [PowerAction]

    /// Creates an offer.
    public init(actions: [PowerAction], asksAppsToQuit: Bool = false, ignoringApps: [PowerAction] = []) {
        self.actions = actions
        self.asksAppsToQuit = asksAppsToQuit
        self.ignoringApps = ignoringApps
    }

    /// The actions offered with apps waited for, or, `ignoringApps`, without.
    func actions(ignoringApps ignoring: Bool) -> [PowerAction] {
        ignoring ? ignoringApps : actions
    }
}

/// What a side's clipboard takes of the far side's offers: the `ClipboardCapability` it advertises.
public struct ClipboardOffer: Sendable, Equatable {
    /// Why the far side's files are not published on this side's clipboard; nil where they are.
    public var filesAbsence: ClipboardFilesAbsence?

    /// Creates an offer.
    public init(filesAbsence: ClipboardFilesAbsence? = nil) {
        self.filesAbsence = filesAbsence
    }
}

/// What a peer's installer accepts, and the payload its install rejected.
public struct UpdateOffer: Sendable, Equatable {
    /// The formats it installs.
    public var formats: [PayloadFormat]
    /// The payload the install's slot metadata records as rejected, if any.
    public var rejected: RejectedPayload?

    /// Creates an offer.
    public init(formats: [PayloadFormat], rejected: RejectedPayload? = nil) {
        self.formats = formats
        self.rejected = rejected
    }
}

/// A payload an install will not update itself to, and why.
public struct RejectedPayload: Sendable, Equatable {
    /// The payload's SHA-256.
    public var hash: Data
    /// The code the install's refusal of it reported; nil when it recorded none, as for a rollback.
    public var code: ErrorCode?

    /// The rejection of the payload hashing to `hash`, refused with `code`.
    public init(hash: Data, code: ErrorCode? = nil) {
        self.hash = hash
        self.code = code
    }
}

/// How a stream ended.
public enum StreamClosure: Sendable, Equatable {
    /// Both sides sent END; the far side's END body.
    case completed(remoteEndBody: Data)
    /// The far side reset it.
    case resetByPeer(WireError)
    /// This side reset it.
    case resetLocally(WireError)
    /// This side closed the connection.
    case connectionClosedLocally(WireError)
    /// The far side closed the connection.
    case connectionClosedByPeer(WireError)
    /// The transport ended.
    case connectionLost
}

/// How a connection ended.
public enum ConnectionClosure: Sendable, Equatable {
    /// This side closed it, by command or on a fatal error, with this RESET(0).
    case closedLocally(WireError)
    /// The far side's RESET(0).
    case closedByPeer(WireError)
    /// The transport ended without a RESET(0).
    case transportLost
    /// The far side's first bytes were not the preamble; closed with no RESET.
    case notThisProtocol
}

extension ConnectionClosure {
    /// The RESET(0)'s error, or what ended the connection without one.
    var error: WireError {
        switch self {
        case .closedLocally(let error), .closedByPeer(let error): error
        case .transportLost: WireError(.unspecified, debugDetail: "the transport ended")
        case .notThisProtocol: WireError(.unspecified, debugDetail: "the far side does not speak this protocol")
        }
    }
}

/// A connection's phase.
public enum ConnectionState: Sendable, Equatable {
    /// The far side's Hello has not been read.
    case handshaking
    /// Both Hellos exchanged.
    case established
    /// A RESET(0) is queued; waiting for it to be handed out.
    case closing
    /// Nothing more happens; the driver releases the transport.
    case finished
}

/// How loud a diagnostic is.
public enum DiagnosticLevel: Sendable, Equatable {
    /// Something the far side did that the core tolerated.
    case notice
    /// A local component misbehaved.
    case error
}

/// A rate-limited note for the runtime's log; never behavior.
public enum Diagnostic: Sendable, Equatable {
    /// The far side broke a rule the core answered without closing the connection.
    case remoteViolation(String)
    /// A local component (an adapter, the hub) reported out of order or misused the core.
    case localFault(String)
    /// This many diagnostics were dropped in the last minute.
    case suppressed(Int)

    /// The level the runtime logs it at.
    public var level: DiagnosticLevel {
        switch self {
        case .remoteViolation, .suppressed: .notice
        case .localFault: .error
        }
    }
}
