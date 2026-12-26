import Foundation

public enum StreamFrameRatePolicy {
    /// The dashboard can report a temporarily reduced refresh rate before the stream becomes full screen.
    /// Keep the selected stream rate so interactive sessions are not negotiated down to 30 FPS.
    public static func targetFramesPerSecond(for profile: StreamProfile, preStreamDisplayMaximum: Int,
                                             highRefresh: Bool = false, constrained: Bool = false,
                                             recovering: Bool = false) -> Int {
        if recovering || profile == .dataSaver { return 30 }
        guard highRefresh, !constrained else { return 60 }
        if preStreamDisplayMaximum >= 120 { return 120 }
        return preStreamDisplayMaximum >= 90 ? 90 : 60
    }
}
