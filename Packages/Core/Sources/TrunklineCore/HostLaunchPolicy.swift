import Foundation

public enum HostLaunchPolicy {
    public static func shouldStartAccess(hasPasscode: Bool, sharingEnabled: Bool? = nil) -> Bool {
        hasPasscode && sharingEnabled != false
    }
}
