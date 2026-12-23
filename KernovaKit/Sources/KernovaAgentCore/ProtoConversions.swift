#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire
import SwiftProtobuf

// Generated messages stay inside the core: these convert at its edge, applying
// the receiver's normalization on the way in.

extension SwiftProtobuf.Message {
    /// The message's encoding; the generated messages hold no maps and no
    /// required fields, so encoding cannot fail.
    var encoded: Data {
        (try? serializedBytes()) ?? Data()
    }
}

extension WireError {
    var proto: Kernova_V2_Error {
        var error = Kernova_V2_Error()
        error.code = code
        if let item {
            var failure = Kernova_V2_ItemFailure()
            failure.path = item.path
            failure.posixErrno = item.posixErrno
            failure.endedEarly = item.endedEarly
            error.item = failure
        }
        error.posixErrno = posixErrno
        error.limit = limit
        error.absence = absence
        if let retryAfter, retryAfter.nanoseconds > 0 {
            error.retryAfterMs = UInt64(retryAfter.milliseconds)
        }
        error.debugDetail = Normalize.clip(debugDetail, maxBytes: Normalize.debugDetailBytes)
        return error
    }

    /// The received form: strings clipped, the code kept as sent.
    package init(received error: Kernova_V2_Error) {
        self.init(
            error.code,
            item: error.hasItem
                ? ItemFailureValue(
                    path: error.item.path, posixErrno: error.item.posixErrno, endedEarly: error.item.endedEarly)
                : nil,
            posixErrno: error.posixErrno, limit: error.limit, absence: Self.absenceReceived(error.absence),
            retryAfter: error.retryAfterMs > 0
                ? .milliseconds(Int64(clamping: error.retryAfterMs)) : nil,
            debugDetail: Normalize.display(error.debugDetail, maxBytes: Normalize.debugDetailBytes))
    }

    /// Decodes a RESET or outcome payload; an undecodable one reads as UNSPECIFIED.
    init(receivedPayload payload: Data) {
        if let error = try? Kernova_V2_Error(serializedBytes: payload) {
            self.init(received: error)
        } else {
            self.init(.unspecified, debugDetail: "undecodable Error payload")
        }
    }

    static func absenceReceived(_ reason: AbsenceReason) -> AbsenceReason {
        switch reason {
        case .UNRECOGNIZED: .unspecified
        default: reason
        }
    }
}

extension ErrorCode {
    /// Whether this build's schema assigns the code: the generated
    /// `init(rawValue:)` never fails, mapping every other value to `.UNRECOGNIZED`.
    var isAssigned: Bool {
        if case .UNRECOGNIZED = self { return false }
        return true
    }
}

extension PeerRole {
    var proto: Kernova_V2_PeerIdentity.Role {
        switch self {
        case .host: .host
        case .sessionPeer: .sessionPeer
        case .systemPeer: .systemPeer
        }
    }
}

extension PeerClaim {
    var proto: Kernova_V2_PeerIdentity {
        var identity = Kernova_V2_PeerIdentity()
        identity.role = role.proto
        identity.installScope = Kernova_V2_PeerIdentity.InstallScope(rawValue: scope.rawValue) ?? .unspecified
        identity.os = Kernova_V2_PeerIdentity.OsFamily(rawValue: os.rawValue) ?? .unspecified
        identity.osVersion = osVersion
        identity.osBuild = osBuild
        identity.osDistribution = osDistribution
        identity.architecture = Kernova_V2_PeerIdentity.Architecture(rawValue: architecture.rawValue) ?? .unspecified
        identity.payloadHash = payloadHash
        identity.versionLabel = versionLabel
        identity.instanceID = instanceID
        return identity
    }

    /// The normalized claim, or nil when the role is not one any side accepts.
    init?(received identity: Kernova_V2_PeerIdentity) {
        let role: PeerRole
        switch identity.role {
        case .host: role = .host
        case .sessionPeer: role = .sessionPeer
        case .systemPeer: role = .systemPeer
        case .unspecified, .UNRECOGNIZED: return nil
        }
        let bytes = Normalize.identityStringBytes
        self.init(
            role: role,
            scope: InstallScope(rawValue: identity.installScope.rawValue) ?? .unspecified,
            os: OSFamily(rawValue: identity.os.rawValue) ?? .unspecified,
            osVersion: Normalize.display(identity.osVersion, maxBytes: bytes),
            osBuild: Normalize.display(identity.osBuild, maxBytes: bytes),
            osDistribution: Normalize.display(identity.osDistribution, maxBytes: bytes),
            architecture: Architecture(rawValue: identity.architecture.rawValue) ?? .unspecified,
            payloadHash: Normalize.clip(identity.payloadHash, maxBytes: Normalize.hashBytes),
            versionLabel: Normalize.display(identity.versionLabel, maxBytes: bytes),
            instanceID: identity.instanceID.count == Normalize.instanceIDBytes ? Data(identity.instanceID) : Data())
    }
}

extension PeerSessionState {
    var proto: Kernova_V2_PeerState {
        var state = Kernova_V2_PeerState()
        state.console = Kernova_V2_PeerState.Console(rawValue: console.rawValue) ?? .unknown
        state.sessionID = sessionID
        state.userName = userName
        state.consoleSessionID = consoleSessionID
        return state
    }

    init(received state: Kernova_V2_PeerState) {
        let bytes = Normalize.identityStringBytes
        self.init(
            console: ConsoleState(rawValue: state.console.rawValue) ?? .unknown,
            sessionID: Normalize.display(state.sessionID, maxBytes: bytes),
            userName: Normalize.display(state.userName, maxBytes: bytes),
            consoleSessionID: Normalize.display(state.consoleSessionID, maxBytes: bytes))
    }
}

extension UpdateManifestValue {
    var proto: Kernova_V2_UpdateManifest {
        var manifest = Kernova_V2_UpdateManifest()
        manifest.payloadHash = payloadHash
        manifest.payloadSize = payloadSize
        manifest.format = format
        manifest.versionLabel = versionLabel
        return manifest
    }

    init(received manifest: Kernova_V2_UpdateManifest) {
        self.init(
            payloadHash: Normalize.clip(manifest.payloadHash, maxBytes: Normalize.hashBytes),
            payloadSize: manifest.payloadSize, format: manifest.format,
            versionLabel: Normalize.display(manifest.versionLabel, maxBytes: Normalize.identityStringBytes))
    }
}

extension AppValue {
    static let maxCount = 32
    static let displayNameBytes = 128
    static let identifierBytes = 256

    /// The app within the wire's bounds, as the receiver normalizes it; the
    /// sender applies it too, so `maxCount` apps always fit one message.
    var normalized: AppValue {
        AppValue(
            displayName: Normalize.display(displayName, maxBytes: Self.displayNameBytes),
            identifier: Normalize.display(identifier, maxBytes: Self.identifierBytes), processID: processID)
    }

    var proto: Kernova_V2_BlockingApp {
        let normalized = normalized
        var app = Kernova_V2_BlockingApp()
        app.displayName = normalized.displayName
        app.identifier = normalized.identifier
        app.processID = normalized.processID
        return app
    }

    init(received app: Kernova_V2_BlockingApp) {
        self = AppValue(displayName: app.displayName, identifier: app.identifier, processID: app.processID).normalized
    }

    /// An apps list as sent: at most `maxCount`, each normalized.
    static func wire(_ apps: [AppValue]) -> [Kernova_V2_BlockingApp] {
        apps.prefix(maxCount).map(\.proto)
    }

    static func received(_ apps: [Kernova_V2_BlockingApp]) -> [AppValue] {
        apps.prefix(maxCount).map(AppValue.init(received:))
    }
}

extension PowerOffer {
    /// The `PowerCapability` params it advertises.
    public var encoded: Data {
        var capability = Kernova_V2_PowerCapability()
        capability.actions = actions
        capability.asksAppsToQuit = asksAppsToQuit
        capability.ignoreAppsActions = ignoringApps
        return capability.encoded
    }

    /// Decodes a far side's `PowerCapability` params; nil when they do not decode.
    public init?(params: Data) {
        guard let capability = try? Kernova_V2_PowerCapability(serializedBytes: params) else { return nil }
        self.init(
            actions: capability.actions, asksAppsToQuit: capability.asksAppsToQuit,
            ignoringApps: capability.ignoreAppsActions)
    }
}

/// CLIPBOARD's policy params, as the host's `ClipboardPolicy` carries them.
public struct ClipboardPolicyValue: Sendable, Equatable {
    /// The most bytes one paste on the peer may land; 0 leaves the peer on its own default.
    public var maxPasteBytes: UInt64
    /// Whether the peer offers each copy made on its clipboard; off, it answers only the host's asks.
    public var passthrough: Bool

    /// Creates the params.
    public init(maxPasteBytes: UInt64, passthrough: Bool) {
        self.maxPasteBytes = maxPasteBytes
        self.passthrough = passthrough
    }

    /// The params of `policy`'s CLIPBOARD entry; nil when it has none, or one encoded for another version of the
    /// feature, or params that do not decode.
    public init?(_ policy: PolicySnapshot) {
        guard let entry = policy.entries.first(where: { $0.feature == .clipboard }),
            entry.version == FeatureDescriptor.clipboard.version,
            let decoded = try? Kernova_V2_ClipboardPolicy(serializedBytes: entry.params)
        else { return nil }
        self.init(maxPasteBytes: decoded.maxPasteBytes, passthrough: decoded.passthrough)
    }

    /// CLIPBOARD's entry in a policy, carrying these params.
    public func policy(enabled: Bool) -> FeaturePolicyValue {
        var params = Kernova_V2_ClipboardPolicy()
        params.maxPasteBytes = maxPasteBytes
        params.passthrough = passthrough
        return FeaturePolicyValue(feature: .clipboard, enabled: enabled, params: params.encoded)
    }
}

/// DISPLAY_SCALE's policy params, as the host's `DisplayScalePolicy` carries them.
public struct DisplayScalePolicyValue: Sendable, Equatable {
    /// How many display pixels the guest draws per point of its UI, 1 or more.
    public var scale: UInt32

    /// Creates the params.
    public init(scale: UInt32) {
        self.scale = scale
    }

    /// The params of `policy`'s DISPLAY_SCALE entry; nil when it has none, or one encoded for another version of the
    /// feature, or params that do not decode or state no scale.
    public init?(_ policy: PolicySnapshot) {
        guard let entry = policy.entries.first(where: { $0.feature == .displayScale }),
            entry.version == FeatureDescriptor.displayScale.version,
            let decoded = try? Kernova_V2_DisplayScalePolicy(serializedBytes: entry.params), decoded.scale >= 1
        else { return nil }
        self.init(scale: decoded.scale)
    }

    /// DISPLAY_SCALE's entry in a policy: enabled, carrying `scale`.
    public var policy: FeaturePolicyValue {
        var params = Kernova_V2_DisplayScalePolicy()
        params.scale = scale
        return FeaturePolicyValue(feature: .displayScale, enabled: true, params: params.encoded)
    }
}

/// Something a side's clipboard did not do that no pull's ending carries — what a peer tells the host on
/// `CLIPBOARD_REFUSAL`, and what the host's own clipboard end raises. Each is told from the raising side: "its offer"
/// is the clipboard it read, "the far side's offer" the one it published.
public enum ClipboardRefusalValue: Sendable, Equatable {
    /// Its offer left out `count` items, each naming a file that is gone or that it could not read.
    case copyItemsSkipped(count: Int)
    /// Its clipboard held nothing it could read — only files, none of which it could read, or a holder that did not
    /// answer: it offered nothing.
    case copyUnreadable
    /// It published the far side's offer without its `count` files: with them it is over `limitBytes`, its paste
    /// ceiling.
    case offerFilesLeftOut(count: Int, limitBytes: Int)
    /// It published nothing of the far side's offer, whose files are over `limitBytes`, its paste ceiling.
    case offerTooLarge(limitBytes: Int)
    /// Its clipboard did not take the far side's offer.
    case offerNotPublished
    /// Something on its side asked its clipboard for the far side's published offer, and the clipboard did not take
    /// the bytes: the asker got nothing.
    case offerAskRefused
    /// It published the far side's offer without its `count` files, or, of files alone, nothing: its clipboard
    /// publishes no files, for `absence`.
    case offerFilesNotPublished(count: Int, absence: ClipboardFilesAbsence)

    /// A peer's `ClipboardRefusal`; nil for one the schema has reset `MALFORMED_MESSAGE`.
    init?(_ wire: Kernova_V2_ClipboardRefusal) {
        let count = Int(wire.count)
        let limit = Int(clamping: wire.limit)
        switch wire.kind {
        case .copyItemsSkipped where count > 0: self = .copyItemsSkipped(count: count)
        case .copyUnreadable: self = .copyUnreadable
        case .offerFilesLeftOut where count > 0: self = .offerFilesLeftOut(count: count, limitBytes: limit)
        case .offerTooLarge: self = .offerTooLarge(limitBytes: limit)
        case .offerNotPublished: self = .offerNotPublished
        case .offerAskRefused: self = .offerAskRefused
        case .offerFilesNotPublished where count > 0:
            guard let absence = ClipboardFilesAbsence(wire.filesAbsence) else { return nil }
            self = .offerFilesNotPublished(count: count, absence: absence)
        case .copyItemsSkipped, .offerFilesLeftOut, .offerFilesNotPublished, .unspecified, .UNRECOGNIZED: return nil
        }
    }

    /// The `ClipboardRefusal` that tells it.
    var wire: Kernova_V2_ClipboardRefusal {
        var wire = Kernova_V2_ClipboardRefusal()
        switch self {
        case .copyItemsSkipped(let count):
            wire.kind = .copyItemsSkipped
            wire.count = UInt32(clamping: count)
        case .copyUnreadable:
            wire.kind = .copyUnreadable
        case .offerFilesLeftOut(let count, let limitBytes):
            wire.kind = .offerFilesLeftOut
            wire.count = UInt32(clamping: count)
            wire.limit = UInt64(clamping: limitBytes)
        case .offerTooLarge(let limitBytes):
            wire.kind = .offerTooLarge
            wire.limit = UInt64(clamping: limitBytes)
        case .offerNotPublished:
            wire.kind = .offerNotPublished
        case .offerAskRefused:
            wire.kind = .offerAskRefused
        case .offerFilesNotPublished(let count, let absence):
            wire.kind = .offerFilesNotPublished
            wire.count = UInt32(clamping: count)
            wire.filesAbsence = absence.wire
        }
        return wire
    }
}

extension ClipboardFilesAbsence {
    /// The absence `wire` names; nil for `FILES_ABSENCE_UNSPECIFIED`, files published, and a value of a later schema.
    init?(_ wire: Kernova_V2_ClipboardCapability.FilesAbsence) {
        switch wire {
        case .fuseMissing: self = .fuseMissing
        case .mountFailed: self = .mountFailed
        case .unspecified, .UNRECOGNIZED: return nil
        }
    }

    var wire: Kernova_V2_ClipboardCapability.FilesAbsence {
        switch self {
        case .fuseMissing: .fuseMissing
        case .mountFailed: .mountFailed
        }
    }
}

extension ClipboardOffer {
    /// The advertised `ClipboardCapability`.
    var params: Data {
        var capability = Kernova_V2_ClipboardCapability()
        capability.filesAbsence = filesAbsence?.wire ?? .unspecified
        return capability.encoded
    }

    /// Decodes a side's `ClipboardCapability` params; nil when they do not decode.
    public init?(params: Data) {
        guard let capability = try? Kernova_V2_ClipboardCapability(serializedBytes: params) else { return nil }
        self.init(filesAbsence: ClipboardFilesAbsence(capability.filesAbsence))
    }
}

extension UpdateOffer {
    /// The advertised `UpdateCapability`.
    var encodedCapability: Data {
        var capability = Kernova_V2_UpdateCapability()
        capability.formats = formats
        capability.rejectedHash = rejected?.hash ?? Data()
        capability.rejectedCode = rejected?.code ?? .unspecified
        return capability.encoded
    }

    /// Decodes a peer's `UpdateCapability` params; nil when they do not decode.
    public init?(params: Data) {
        guard let capability = try? Kernova_V2_UpdateCapability(serializedBytes: params) else { return nil }
        let code = capability.rejectedCode == .unspecified ? nil : capability.rejectedCode
        self.init(
            formats: capability.formats,
            rejected: capability.rejectedHash.isEmpty ? nil : RejectedPayload(hash: capability.rejectedHash, code: code)
        )
    }
}
