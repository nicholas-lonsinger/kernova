import Foundation

/// The scale factor a guest's desktop is drawn at.
enum GuestDisplayScale {
    /// The whole scale, at least 1, the agents of `configuration`'s guest are
    /// told: 1 while HiDPI is off, so the guest draws at 1x on whatever pixels
    /// the display has.
    ///
    /// `backingScale` is the backing scale factor of the view the display was
    /// last sized to, `nil` while the display is at the resolution it booted
    /// at.
    static func scale(for configuration: VMConfiguration, followingViewAt backingScale: CGFloat?) -> UInt32 {
        guard let backingScale else { return configuration.displayResolutionIsHiDPI ? 2 : 1 }
        guard configuration.displayIsHiDPI else { return 1 }
        let rounded = backingScale.rounded()
        guard rounded.isFinite, rounded >= 1 else { return 1 }
        return UInt32(exactly: rounded) ?? .max
    }
}
