import Foundation
import KernovaLogging
import Security

/// Why a connecting peer was turned away.
///
/// The states a ``PeerAuthorizing`` tells apart with certainty, kept apart so a
/// refused client is told what the check found rather than whichever refusal is
/// the most common.
package enum PeerRefusal: Equatable, Sendable {
    /// The peer was not resolved to a code identity.
    case unidentified
    /// The peer's signature does not validate against Apple's roots.
    case notValidlySigned
    /// The peer is validly signed, by a team this build does not answer.
    case differentTeam

    /// What the refused peer is told: only what the check established, naming
    /// neither a cause it cannot know nor a step it cannot be sure would help.
    var reason: String {
        switch self {
        case .unidentified:
            "The connecting process could not be identified."
        case .notValidlySigned:
            "The connecting process is not validly signed."
        case .differentTeam:
            "Only Kernova components signed by the same team may drive this app."
        }
    }
}

/// What a ``PeerAuthorizing`` made of a connecting peer.
package enum PeerAuthorization: Equatable, Sendable {
    case authorized
    case refused(PeerRefusal)
}

/// Whether the process on the other end of a connection may drive this app.
package protocol PeerAuthorizing: Sendable {
    /// Whether the peer behind `token` is one this build answers, and when it
    /// is not, which refusal that is.
    func authorization(ofPeer token: audit_token_t) -> PeerAuthorization
}

/// Admits peers code-signed by this build's own team, and nothing else.
///
/// The whole authorization model for the command socket: the socket lives in an
/// app-group container only a same-team signature is granted, and the peer's
/// audit token is resolved to a `SecCode`, validated against Apple's roots, and
/// its team identifier compared with this build's own. No Keychain item, no
/// prompt, no shared secret — the signature is the credential, and it is one an
/// attacker cannot forge without the team's certificate.
///
/// The team comes from the signature's `kSecCodeInfoTeamIdentifier` rather than
/// from a `certificate leaf[subject.OU]` requirement, because a Mac App Store
/// build's leaf has no team OU: Apple re-signs store copies, and their
/// designated requirement takes the `field.1.2.840.113635.100.6.1.9` marker
/// branch instead. A leaf-OU requirement would refuse every peer in exactly the
/// configuration this app ships in.
///
/// `init?` answers `nil` for a build whose signature names no team, so an
/// ad-hoc build has no authorizer, publishes no socket, and degrades by
/// absence.
package struct SameTeamPeerAuthorizer: PeerAuthorizing {
    /// Every peer has to chain to an Apple root before its team is even read —
    /// a self-signed binary can claim any team identifier it likes.
    private static let anchorRequirement = "anchor apple generic"

    /// The team this build was signed by, and the only one it answers.
    private let ownTeam: String

    nonisolated private static let logger = KernovaLogger(
        subsystem: "app.kernova", category: "SameTeamPeerAuthorizer")

    /// Reads this build's own team, or fails when it has none.
    ///
    /// Off the main thread only: the team comes with the signing information,
    /// whose certificate trust evaluation Security reports as a
    /// `com.apple.runtime-issues` fault when it runs on the main thread.
    package init?() {
        // Read from this process's own signature, never written down: a
        // hardcoded team would admit the wrong peers in any build signed with
        // another one.
        guard let team = Self.ownTeamIdentifier() else {
            Self.logger.log(
                .warning,
                "This build's signature names no team — no peer can be authorized, so the command socket stays closed"
            )
            return nil
        }
        ownTeam = team
    }

    package func authorization(ofPeer token: audit_token_t) -> PeerAuthorization {
        let attributes =
            [kSecGuestAttributeAudit: Data(Self.bytes(of: token))] as CFDictionary
        var peer: SecCode?
        let lookup = SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer)
        guard lookup == errSecSuccess, let peer else {
            Self.logger.log(
                .warning,
                "A connecting peer could not be resolved to a code identity: OSStatus \(lookup, privacy: .public)"
            )
            return .refused(.unidentified)
        }

        var requirement: SecRequirement?
        let built = SecRequirementCreateWithString(
            Self.anchorRequirement as CFString, [], &requirement)
        guard built == errSecSuccess, let requirement else {
            Self.logger.log(
                .fault,
                "Could not build the anchor requirement: OSStatus \(built, privacy: .public)")
            assertionFailure("Could not build the anchor requirement: OSStatus \(built)")
            // No check ran, so the signature and the team are both unread: the
            // refusal claiming the least is the one this peer gets.
            return .refused(.unidentified)
        }
        let validity = SecCodeCheckValidity(peer, [], requirement)
        guard validity == errSecSuccess else {
            Self.logger.log(
                .notice,
                "Refused a connecting peer that does not chain to an Apple root: OSStatus \(validity, privacy: .public)"
            )
            return .refused(.notValidlySigned)
        }

        guard Self.isSameTeam(peer: Self.teamIdentifier(of: peer), own: ownTeam) else {
            Self.logger.log(.notice, "Refused a connecting peer signed by a different team")
            return .refused(.differentTeam)
        }
        return .authorized
    }

    /// Whether `peer` is the team this build answers.
    ///
    /// Pure, so the rule that decides it is testable without a second signed
    /// process: an absent team is an ad-hoc peer and is never a match, however
    /// this build was signed.
    static func isSameTeam(peer: String?, own: String) -> Bool {
        guard let peer, !peer.isEmpty, !own.isEmpty else { return false }
        return peer == own
    }

    /// This build's own team identifier, `nil` for an ad-hoc signature.
    private static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        return teamIdentifier(of: code)
    }

    /// `code`'s team identifier, `nil` when its signature names none.
    private static func teamIdentifier(of code: SecCode) -> String? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode
        else { return nil }
        var information: CFDictionary?
        guard
            SecCodeCopySigningInformation(
                staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
            let signing = information as? [String: Any]
        else { return nil }
        return signing[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// The audit token's raw bytes, which is the form
    /// `kSecGuestAttributeAudit` takes.
    private static func bytes(of token: audit_token_t) -> [UInt8] {
        withUnsafeBytes(of: token) { Array($0) }
    }
}
