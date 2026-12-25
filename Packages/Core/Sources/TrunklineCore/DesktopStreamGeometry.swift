import Foundation

public struct DesktopDisplay: Codable, Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public static let fallback = DesktopDisplay(width: 16, height: 9)
}

public enum DesktopStreamGeometry {
    public struct Size: Equatable, Sendable {
        public let width: Int
        public let height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    public static func streamSize(for display: DesktopDisplay, profile: StreamProfile, tablet: Bool) -> Size {
        guard tablet, TabletDesktop(width: display.width, height: display.height).isValid else {
            return size(maximumWidth: profile.maximumWidth, displayWidth: display.width, displayHeight: display.height)
        }
        // Never upscale the virtual desktop. Bound portrait streams by their long edge.
        let long = max(display.width, display.height)
        let limit = profile == .localHigh ? long : min(long, profile.maximumWidth)
        let scaled = size(maximumWidth: limit, displayWidth: long, displayHeight: min(display.width, display.height))
        return display.width >= display.height ? scaled : Size(width: scaled.height, height: scaled.width)
    }

    public static func size(maximumWidth: Int, displayWidth: Int, displayHeight: Int) -> Size {
        guard maximumWidth > 1, displayWidth > 0, displayHeight > 0 else {
            return Size(width: maximumWidth, height: maximumWidth * 9 / 16)
        }
        let width = maximumWidth - maximumWidth % 2
        let scaledHeight = Int((Double(width) * Double(displayHeight) / Double(displayWidth)).rounded())
        let height = max(2, scaledHeight - scaledHeight % 2)
        return Size(width: width, height: height)
    }
}
