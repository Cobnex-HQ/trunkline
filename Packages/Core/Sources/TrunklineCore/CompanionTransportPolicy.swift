import Foundation

/// Single-use authorization issued over the already authenticated control channel.
public struct MediaTicket {
    private let owner: UUID
    private let token: UUID
    private let issued: TimeInterval
    public init(owner: UUID, token: UUID, now: TimeInterval) {
        self.owner = owner
        self.token = token
        self.issued = now
    }
    public func matches(owner: UUID?, token: UUID, now: TimeInterval) -> Bool {
        owner == self.owner && token == self.token && now >= issued && now - issued < 10
    }
}


/// Portable media is opt-in on an authenticated host channel only.
public enum CompanionTransportPolicy {
    public static func allows(_ message: WireMessage, portable: Bool = false) -> Bool {
        switch message {
        case .pointer, .scroll, .text, .key: return portable && message.isValidInput
        case .stopStream, .requestKeyframe, .video, .audio, .opusAudio: return portable
        case .startStream, .setAudioEnabled: return false
        default: return true
        }
    }
}
