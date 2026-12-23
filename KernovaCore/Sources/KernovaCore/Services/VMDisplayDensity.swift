import Foundation
import KernovaCommandModel
import KernovaKit

/// The two densities a VM's display comes in.
///
/// Codes as the pixels-per-inch number a macOS guest's display is built with.
/// A stored number is read only as the density it falls in.
package enum DisplayDensity: Codable, Equatable, Sendable {
    case standard
    case hiDPI

    /// A stored number at or above this is ``hiDPI``.
    private static let hiDPIThreshold = 200

    init(hiDPI: Bool) {
        self = hiDPI ? .hiDPI : .standard
    }

    package init(from decoder: Decoder) throws {
        let pixelsPerInch = try decoder.singleValueContainer().decode(Int.self)
        self.init(hiDPI: pixelsPerInch >= Self.hiDPIThreshold)
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(pixelsPerInch)
    }

    /// The density Virtualization is told for a macOS guest's display.
    ///
    /// Which scale a guest picks at a given number is measured in
    /// `docs/research/2026-12-23-macos-guest-display-density.md`.
    package var pixelsPerInch: Int {
        switch self {
        case .standard: 80
        case .hiDPI: 220
        }
    }

    /// How many pixels, in either axis, one point of the "looks like" size takes.
    var pixelsPerPoint: Int {
        switch self {
        case .standard: 1
        case .hiDPI: 2
        }
    }
}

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
        case .storedResolution: CGFloat(displayDensity.pixelsPerPoint)
        case .followedView(let backingScale): backingScale
        }
    }
}
