import Foundation
import KernovaCommandModel
import KernovaKit

/// What a VM's display was last sized by, which decides its density.
enum VMDisplaySizing: Equatable, Sendable {
    /// A cold boot fitting it to a surface of this backing scale factor.
    case bootFit(backingScale: CGFloat)
    /// The stored resolution it booted at.
    case storedResolution
    /// The framework, following a view of this backing scale factor.
    case followedView(backingScale: CGFloat)
}

extension VMConfiguration {
    /// Whether the display is reconfigured to match the window showing it,
    /// which leaves HiDPI nothing to decide.
    ///
    /// `false` for a guest known to run macOS 13 or earlier, whose display
    /// keeps its boot resolution whatever ``displayAutoResizes`` says.
    package var displayFollowsWindow: Bool {
        guard displayAutoResizes else { return false }
        guard guestOS == .macOS, let version = effectiveGuestMacOSVersion else { return true }
        return version >= MacOSVersion(major: 14, minor: 0)
    }

    /// The pixels per point of this VM's display as `sizing` left it: what
    /// a cold boot sizes at and what the guest agents are told.
    func displayScale(sizedBy sizing: VMDisplaySizing) -> CGFloat {
        switch sizing {
        case .bootFit(let backingScale): displayFollowsWindow || displayIsHiDPI ? backingScale : 1
        case .storedResolution: displayResolutionIsHiDPI ? 2 : 1
        case .followedView(let backingScale): backingScale
        }
    }
}
