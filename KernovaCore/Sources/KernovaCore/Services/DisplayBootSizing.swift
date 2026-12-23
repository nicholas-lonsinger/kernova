import Foundation

/// The on-screen area a VM's display is about to occupy.
package struct DisplayBootSurface: Equatable, Sendable {
    /// Size of the area in points.
    var pointSize: CGSize
    /// Backing scale of the screen hosting it.
    var backingScaleFactor: CGFloat

    package init(pointSize: CGSize, backingScaleFactor: CGFloat) {
        self.pointSize = pointSize
        self.backingScaleFactor = backingScaleFactor
    }
}

/// Pixel math for a VM's boot resolution: fitting a display to an on-screen
/// surface, and the HiDPI ⇄ standard rewrite the settings switch performs.
///
/// Pure and stateless; the values it returns are exactly what
/// `ConfigurationBuilder` hands to VZ.
struct DisplayBootSizing: Sendable {
    /// A boot resolution in pixels, at one of the two densities.
    struct Resolution: Equatable, Sendable {
        var width: Int
        var height: Int
        var density: DisplayDensity
    }

    /// Smallest size in either axis — 1×1 validates for both VZ display types
    /// (`docs/research/2026-08-01-vz-display-dimension-limits.md`).
    ///
    /// There is no largest: `validate()` refuses an oversized display when the
    /// VM starts.
    static let minimumDimension = 1

    /// The "looks like" sizes a display at `density` takes in either axis: from
    /// ``minimumDimension`` up to the largest whose pixel count an `Int` holds.
    static func baseBounds(density: DisplayDensity) -> InclusiveBounds<Int> {
        InclusiveBounds(lower: minimumDimension, upper: Int.max / density.pixelsPerPoint)
    }

    /// The boot resolution filling `points` on a screen of `scale`.
    ///
    /// Pass `scale` 1 for a display that is not HiDPI, so points and pixels
    /// stay 1:1.
    static func resolution(
        fittingPoints points: CGSize, backingScaleFactor scale: CGFloat
    ) -> Resolution {
        let density = DisplayDensity(hiDPI: scale >= 2)
        return resolution(
            base: pixelCount(points.width, scale: scale) / density.pixelsPerPoint,
            height: pixelCount(points.height, scale: scale) / density.pixelsPerPoint,
            density: density)
    }

    /// The boot resolution a "looks like" size of `width` × `height` produces
    /// at `density`.
    ///
    /// The one place a chosen size becomes a stored trio: it holds each axis
    /// within ``baseBounds(density:)`` and multiplies a base from there, so a
    /// HiDPI trio's pixels are always even and halving them gives the base back
    /// exactly.
    static func resolution(base width: Int, height: Int, density: DisplayDensity) -> Resolution {
        let bounds = baseBounds(density: density)
        return Resolution(
            width: bounds.clamp(width) * density.pixelsPerPoint,
            height: bounds.clamp(height) * density.pixelsPerPoint,
            density: density)
    }

    /// `resolution` rewritten at `density`, keeping the size it "looks like"
    /// unchanged.
    static func rescaled(_ resolution: Resolution, to density: DisplayDensity) -> Resolution {
        self.resolution(
            base: resolution.width / resolution.density.pixelsPerPoint,
            height: resolution.height / resolution.density.pixelsPerPoint,
            density: density)
    }

    // MARK: - Private

    private static func pixelCount(_ points: CGFloat, scale: CGFloat) -> Int {
        let pixels = (points * scale).rounded(.down)
        guard pixels.isFinite, pixels > 0 else { return 0 }
        // Bounded only where the conversion would trap.
        return Int(min(pixels, CGFloat(Int32.max)))
    }
}
