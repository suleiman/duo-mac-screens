import UIKit

/// iPhone Duo display geometry, from Apple's Tech Specs (support.apple.com/148588):
///
/// | Screen         | Diagonal              | Pixels       | Density | Points (@3×) |
/// |----------------|-----------------------|--------------|---------|--------------|
/// | Inner (open)   | 7.6″ (7.58″ as rect)  | 1878 × 2670  | 430 ppi | 626 × 890    |
/// | Cover (closed) | 5.4″ (5.36″ as rect)  | 1398 × 2034  | 460 ppi | 466 × 678    |
///
/// Each half of the inner panel (1878 × 1335 px) is roughly cover-sized, so the hinge crosses
/// the midpoint of the inner screen's *long* side. Held open like a book (landscape,
/// 890 × 626 pt) the fold is a vertical line down the middle; rotated to portrait
/// (626 × 890 pt) and half-closed, the fold is a horizontal line at mid-height — laptop posture.
/// (Hinge position is inferred from the published geometry; Apple doesn't document it.)
enum DuoSpec {
    static let innerPixels = CGSize(width: 1878, height: 2670)
    static let innerPPI: CGFloat = 430
    static let coverPixels = CGSize(width: 1398, height: 2034)
    static let coverPPI: CGFloat = 460

    /// Short side of the cover screen is ~466 pt and of the inner screen ~626 pt; split the difference.
    static let unfoldedMinSidePoints: CGFloat = 560

    /// Whether a screen's native pixel size is this panel, in either orientation.
    static func matches(_ pixels: CGSize, _ panel: CGSize) -> Bool {
        let a = (min(pixels.width, pixels.height), max(pixels.width, pixels.height))
        return abs(a.0 - panel.width) <= 8 && abs(a.1 - panel.height) <= 8
    }

    /// Inner screen in points at the given scale (3× on shipping hardware).
    static func innerPoints(scale: CGFloat = 3) -> CGSize {
        CGSize(width: innerPixels.width / scale, height: innerPixels.height / scale)
    }

    static func coverPoints(scale: CGFloat = 3) -> CGSize {
        CGSize(width: coverPixels.width / scale, height: coverPixels.height / scale)
    }

    /// Where the fold runs across a full-screen view of `size`, when unfolded.
    /// Portrait → horizontal line at mid-height; landscape → vertical line at mid-width.
    static func hinge(in size: CGSize) -> (axis: NSLayoutConstraint.Axis, position: CGFloat) {
        size.height >= size.width ? (.horizontal, size.height / 2) : (.vertical, size.width / 2)
    }
}
