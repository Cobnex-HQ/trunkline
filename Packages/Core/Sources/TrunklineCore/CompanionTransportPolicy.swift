import Foundation

/// Portable media is opt-in on an authenticated host channel only.
public enum CompanionTransportPolicy {
    public static func allows(_ message: WireMessage, portable: Bool = false) -> Bool {
        switch message {
        case .pointer, .scroll, .text, .key: return portable && message.isValidInput
        case .stopStream, .requestKeyframe, .video, .audio: return portable
        case .startStream, .setAudioEnabled: return false
        default: return true
        }
    }
}
