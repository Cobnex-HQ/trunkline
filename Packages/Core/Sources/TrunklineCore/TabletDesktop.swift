import Foundation

/// Backing pixels for a 2× desktop. Validate again on the host after decoding.
public struct TabletDesktop: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var isValid: Bool {
        (1024...3072).contains(width) && (1024...3072).contains(height)
            && width.isMultiple(of: 2) && height.isMultiple(of: 2)
            && max(width, height) <= 2 * min(width, height)
            && width * height <= 6_000_000
    }

    public static func fitting(points: CGSize, scale: CGFloat) -> Self? {
        let w = points.width * scale, h = points.height * scale
        guard w.isFinite, h.isFinite, w > 0, h > 0, w <= 3072, h <= 3072 else { return nil }
        let size = Self(width: Int(w) & ~1, height: Int(h) & ~1)
        return size.isValid ? size : nil
    }

    public func matches(_ display: DesktopCaptureDisplay) -> Bool {
        width == display.width && height == display.height
    }
}
