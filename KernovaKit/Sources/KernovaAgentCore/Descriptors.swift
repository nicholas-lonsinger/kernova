#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import KernovaWire

/// Which role opens a stream kind.
package enum OpenerRole: Sendable, Equatable {
    /// Only the host opens it.
    case host
    /// Only a peer opens it.
    case peer
}

/// What one direction of a stream kind carries.
package enum StreamDirection: Sendable, Equatable {
    /// Nothing but END and RESET.
    case nothing
    /// MESSAGE DATA only.
    case messages
    /// Raw DATA only; such a direction is raised to the bulk target.
    case rawData
}

/// Which machine of an endpoint serves a kind. Every item-set offer kind, whichever feature's, belongs to
/// the offer registry the item-transfer machine keeps.
package enum KindOwner: Sendable, Equatable {
    case power, update, logs, itemTransfer, itemOffer, dragTake, clipboardRefusal
    #if DEBUG
    /// The simulation's bulk kinds, served by an endpoint's test sink.
    case testBulk
    #endif

    /// `body` as the OPEN body of the kinds this owner serves, or nil when it is not one: the acceptor refuses
    /// such an OPEN `MALFORMED_MESSAGE`, and its machine never hears of it.
    func openBody(_ body: Data) -> OpenBody? {
        switch self {
        case .power:
            return (try? Kernova_V2_PowerRequest(serializedBytes: body)).map(OpenBody.powerRequest)
        case .update:
            return (try? Kernova_V2_UpdatePull(serializedBytes: body)).map(OpenBody.updatePull)
        case .logs:
            return (try? Kernova_V2_LogOpen(serializedBytes: body)).map { _ in .logOpen }
        case .itemTransfer:
            return (try? PullRequest(serializedBytes: body)).map(OpenBody.pullRequest)
        case .itemOffer:
            guard let header = try? Kernova_V2_ItemSetHeader(serializedBytes: body), header.token.count == 16 else {
                return nil
            }
            return .itemSet(header)
        case .dragTake:
            guard let take = try? Kernova_V2_DragTake(serializedBytes: body), take.token.count == 16 else { return nil }
            return .dragTake(token: take.token)
        case .clipboardRefusal:
            return (try? Kernova_V2_ClipboardRefusal(serializedBytes: body)).flatMap(ClipboardRefusalValue.init)
                .map(OpenBody.clipboardRefusal)
        #if DEBUG
        case .testBulk:
            return .testBulk
        #endif
        }
    }
}

/// An accepted stream's OPEN body, as its owner's kinds carry it.
package enum OpenBody: Sendable, Equatable {
    case powerRequest(Kernova_V2_PowerRequest)
    case updatePull(Kernova_V2_UpdatePull)
    case logOpen
    case pullRequest(PullRequest)
    /// An item-set offer's header, whose token is 16 bytes.
    case itemSet(Kernova_V2_ItemSetHeader)
    /// The 16-byte token of the drag offer a take names.
    case dragTake(token: Data)
    case clipboardRefusal(ClipboardRefusalValue)
    #if DEBUG
    case testBulk
    #endif
}

/// One row of the static kind table.
package struct StreamKindDescriptor: Sendable {
    /// The kind the row describes.
    package var kind: StreamKind
    /// The feature whose usability gates new streams of the kind; nil for a
    /// test kind, which is always usable.
    package var feature: FeatureID?
    /// The role that opens it.
    package var openerRole: OpenerRole
    /// What the opener sends.
    package var openerToAcceptor: StreamDirection
    /// What the acceptor sends.
    package var acceptorToOpener: StreamDirection
    /// At most this many open at once per connection; nil for any number.
    package var maxPerConnection: Int?
    /// The RESET code for an OPEN past `maxPerConnection`.
    package var duplicateCode: ErrorCode
    /// The opener's END answers the acceptor's: one the acceptor receives before its own END was handed out
    /// is a violation, which the connection resets `STREAM_PROTOCOL_ERROR`.
    package var acceptorEndsFirst: Bool
    /// The OPEN is all the kind says: each side ENDs it, empty, as it opens — the opener with its OPEN, the acceptor
    /// as it accepts — and the connection queues both ENDs itself, so no machine ends a stream of the kind. Such a
    /// kind carries nothing either way.
    package var endsAtOpen: Bool
    /// An OPEN of the kind takes a token from the acceptor's OPEN bucket. An item pull's does not: its opener
    /// cannot see when that bucket refills, and the 64-stream limit and credit already bound what a pull asks.
    package var spendsOpenBucket: Bool
    /// The machine serving accepted streams of the kind, which decides what their OPEN body is; nil only for the
    /// placeholder row a refused OPEN of an unknown kind carries.
    package var owner: KindOwner?

    package init(
        kind: StreamKind, feature: FeatureID?, owner: KindOwner?, openerRole: OpenerRole,
        openerToAcceptor: StreamDirection, acceptorToOpener: StreamDirection, maxPerConnection: Int?,
        duplicateCode: ErrorCode = .streamProtocolError, acceptorEndsFirst: Bool = false, endsAtOpen: Bool = false,
        spendsOpenBucket: Bool = true
    ) {
        precondition(
            !endsAtOpen || (openerToAcceptor == .nothing && acceptorToOpener == .nothing && !acceptorEndsFirst),
            "a kind that ends at its OPEN carries nothing and has no END order")
        self.kind = kind
        self.feature = feature
        self.owner = owner
        self.openerRole = openerRole
        self.openerToAcceptor = openerToAcceptor
        self.acceptorToOpener = acceptorToOpener
        self.maxPerConnection = maxPerConnection
        self.duplicateCode = duplicateCode
        self.acceptorEndsFirst = acceptorEndsFirst
        self.endsAtOpen = endsAtOpen
        self.spendsOpenBucket = spendsOpenBucket
    }

    /// The kinds every production endpoint serves.
    package static let production: [StreamKindDescriptor] = [
        StreamKindDescriptor(
            kind: .powerRequest, feature: .power, owner: .power, openerRole: .host, openerToAcceptor: .nothing,
            acceptorToOpener: .messages, maxPerConnection: nil),
        StreamKindDescriptor(
            kind: .updatePull, feature: .update, owner: .update, openerRole: .peer, openerToAcceptor: .nothing,
            acceptorToOpener: .rawData, maxPerConnection: 1, duplicateCode: .updateInProgress, acceptorEndsFirst: true),
        StreamKindDescriptor(
            kind: .logForward, feature: .logs, owner: .logs, openerRole: .peer, openerToAcceptor: .messages,
            acceptorToOpener: .nothing, maxPerConnection: 1),
        StreamKindDescriptor(
            kind: .itemPullByHost, feature: .itemTransfer, owner: .itemTransfer, openerRole: .host,
            openerToAcceptor: .nothing, acceptorToOpener: .rawData, maxPerConnection: nil, acceptorEndsFirst: true,
            spendsOpenBucket: false),
        StreamKindDescriptor(
            kind: .itemPullByPeer, feature: .itemTransfer, owner: .itemTransfer, openerRole: .peer,
            openerToAcceptor: .nothing, acceptorToOpener: .rawData, maxPerConnection: nil, acceptorEndsFirst: true,
            spendsOpenBucket: false),
        itemOffer(.clipboardOfferByHost, feature: .clipboard, openerRole: .host),
        itemOffer(.clipboardOfferByPeer, feature: .clipboard, openerRole: .peer),
        itemOffer(.clipboardOfferRequest, feature: .clipboard, openerRole: .host, openerToAcceptor: .nothing),
        itemOffer(.dropOffer, feature: .drop, openerRole: .host),
        itemOffer(.dragOffer, feature: .drag, openerRole: .peer),
        StreamKindDescriptor(
            kind: .dragTake, feature: .drag, owner: .dragTake, openerRole: .host, openerToAcceptor: .messages,
            acceptorToOpener: .messages, maxPerConnection: nil, acceptorEndsFirst: true),
        StreamKindDescriptor(
            kind: .clipboardRefusal, feature: .clipboard, owner: .clipboardRefusal, openerRole: .peer,
            openerToAcceptor: .nothing, acceptorToOpener: .nothing, maxPerConnection: nil, endsAtOpen: true),
    ]

    /// An item-set kind: an `ItemSetHeader` OPEN followed by `Item` messages — none on a kind whose opener sends
    /// `.nothing` — any number at once.
    private static func itemOffer(
        _ kind: StreamKind, feature: FeatureID, openerRole: OpenerRole, openerToAcceptor: StreamDirection = .messages
    ) -> StreamKindDescriptor {
        StreamKindDescriptor(
            kind: kind, feature: feature, owner: .itemOffer, openerRole: openerRole, openerToAcceptor: openerToAcceptor,
            acceptorToOpener: .nothing, maxPerConnection: nil)
    }

    /// What this side sends on a stream of the kind, given whether it opened it.
    func sending(asOpener: Bool) -> StreamDirection {
        asOpener ? openerToAcceptor : acceptorToOpener
    }

    /// What this side receives on a stream of the kind.
    func receiving(asOpener: Bool) -> StreamDirection {
        asOpener ? acceptorToOpener : openerToAcceptor
    }

    /// The ErrorCode range a received RESET of this kind keeps as sent, past 50–99.
    var featureCodeRange: ClosedRange<Int>? {
        switch feature {
        case .power: 100...119
        case .update: 120...139
        case .logs: 140...199
        case .itemTransfer, .clipboard, .drop, .drag: 1000...1199
        default: nil
        }
    }
}

/// The fixed facts about each feature the core implements.
package struct FeatureDescriptor: Sendable {
    package let feature: FeatureID
    let frozen: Bool
    let policyGoverned: Bool
    /// The feature's `FeatureAdvert.version`: what this side advertises, and the version its policy params are
    /// encoded for.
    package let version: UInt32
    /// Whether a far side's `params` decode as the feature's capability message.
    let paramsDecode: @Sendable (Data) -> Bool

    package static let power = FeatureDescriptor(
        feature: .power, frozen: true, policyGoverned: false, version: 1,
        paramsDecode: { PowerOffer(params: $0) != nil })
    package static let update = FeatureDescriptor(
        feature: .update, frozen: true, policyGoverned: false, version: 1,
        paramsDecode: { UpdateOffer(params: $0) != nil })
    package static let logs = FeatureDescriptor(
        feature: .logs, frozen: false, policyGoverned: true, version: 1,
        paramsDecode: { (try? Kernova_V2_LogCapability(serializedBytes: $0)) != nil })
    package static let itemTransfer = FeatureDescriptor(
        feature: .itemTransfer, frozen: false, policyGoverned: false, version: 1,
        paramsDecode: { (try? Kernova_V2_ItemTransferCapability(serializedBytes: $0)) != nil })
    package static let clipboard = FeatureDescriptor(
        feature: .clipboard, frozen: false, policyGoverned: true, version: 1,
        paramsDecode: { (try? Kernova_V2_ClipboardCapability(serializedBytes: $0)) != nil })
    package static let drop = FeatureDescriptor(
        feature: .drop, frozen: false, policyGoverned: true, version: 2,
        paramsDecode: { (try? Kernova_V2_DropCapability(serializedBytes: $0)) != nil })
    package static let drag = FeatureDescriptor(
        feature: .drag, frozen: false, policyGoverned: true, version: 1,
        paramsDecode: { (try? Kernova_V2_DragCapability(serializedBytes: $0)) != nil })
    package static let displayScale = FeatureDescriptor(
        feature: .displayScale, frozen: false, policyGoverned: true, version: 1,
        paramsDecode: { (try? Kernova_V2_DisplayScaleCapability(serializedBytes: $0)) != nil })

    package static let all: [FeatureDescriptor] = [
        power, update, logs, itemTransfer, clipboard, drop, drag, displayScale,
    ]

    package static func lookup(_ feature: FeatureID) -> FeatureDescriptor? {
        all.first { $0.feature == feature }
    }

    /// This side's advert of the feature, at its version.
    func advert(_ availability: Availability<Data>) -> LocalAdvert {
        LocalAdvert(version: version, availability: availability)
    }
}

/// The receiver policy a connection judges the far side by.
/// Nothing here is frozen; tests shorten it.
public struct ReceiverPolicy: Sendable, Equatable {
    /// Silence after which the connection closes `LIVENESS_EXPIRED`.
    var closeAfter: CoreDuration
    /// How long the far side's Hello may take.
    var helloTimeout: CoreDuration
    /// How often this side sends a PING, each due one interval after the last was
    /// due; below the frozen 5 s maximum so timer and write latency stay inside it.
    var pingInterval: CoreDuration
    /// A judged deadline found passed fires only this much raw time later.
    var expiryConfirmation: CoreDuration
    /// A step longer than this charges nothing to the far side.
    var suspendedStep: CoreDuration
    /// The receive window a raw-DATA direction is raised to.
    var bulkReceiveTarget: Int
    /// Unreturned connection credit is sent once it reaches this.
    var connectionReplenishThreshold: Int
    /// Raw DATA a sender may hold queued.
    var senderRawBudget: Int
    /// The OPEN bucket's capacity.
    var openBucketCapacity: Int
    /// OPENs the bucket refills per second of raw time.
    var openBucketRefillPerSecond: Int
    /// How long a closing connection waits for its RESET(0) to be handed out.
    var closingDeadline: CoreDuration
    /// Diagnostics emitted per minute before the rest are counted.
    var diagnosticsPerMinute: Int
    /// The most the far side's open item offers may hold at once: their reserved overhead and their items' bytes.
    public var remoteItemByteLimit: Int

    /// The values a shipping endpoint runs with.
    public static let production = ReceiverPolicy(
        closeAfter: .seconds(30), helloTimeout: .seconds(10), pingInterval: .seconds(4),
        expiryConfirmation: .seconds(1), suspendedStep: .seconds(10), bulkReceiveTarget: 8_388_608,
        connectionReplenishThreshold: 4_194_304, senderRawBudget: 2_097_152, openBucketCapacity: 64,
        openBucketRefillPerSecond: 32, closingDeadline: .seconds(1), diagnosticsPerMinute: 20,
        remoteItemByteLimit: 16_777_216)

    /// Creates a policy.
    public init(
        closeAfter: CoreDuration, helloTimeout: CoreDuration, pingInterval: CoreDuration,
        expiryConfirmation: CoreDuration, suspendedStep: CoreDuration, bulkReceiveTarget: Int,
        connectionReplenishThreshold: Int, senderRawBudget: Int, openBucketCapacity: Int,
        openBucketRefillPerSecond: Int, closingDeadline: CoreDuration, diagnosticsPerMinute: Int,
        remoteItemByteLimit: Int
    ) {
        self.closeAfter = closeAfter
        self.helloTimeout = helloTimeout
        self.pingInterval = pingInterval
        self.expiryConfirmation = expiryConfirmation
        self.suspendedStep = suspendedStep
        self.bulkReceiveTarget = bulkReceiveTarget
        self.connectionReplenishThreshold = connectionReplenishThreshold
        self.senderRawBudget = senderRawBudget
        self.openBucketCapacity = openBucketCapacity
        self.openBucketRefillPerSecond = openBucketRefillPerSecond
        self.closingDeadline = closingDeadline
        self.diagnosticsPerMinute = diagnosticsPerMinute
        self.remoteItemByteLimit = remoteItemByteLimit
    }
}

/// The protocol's numbers no configuration changes; all but the low-water mark are frozen.
enum Limits {
    static let initialStreamWindow = 262_144
    static let initialConnectionWindow = 16_777_216
    static let maxWindow = Int(WireConstants.maxWindow)
    static let maxConcurrentStreams = 64
    static let writableLowWater = 65_536
}

/// The session layer's version, `Hello.protocol_version`, as this build sends it.
package enum SessionProtocol {
    /// The digest of this build's schema, so two builds whose schemas differ share the frozen subset alone.
    package static let version = kernova_v2SchemaDigest
}
