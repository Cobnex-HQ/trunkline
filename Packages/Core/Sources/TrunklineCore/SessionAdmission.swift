import Foundation

/// Owned by the host's serial actor. Only the connection holding the lease may release it.
public struct SessionAdmission {
    public enum Result: Equatable { case accepted, busy, invalidCredentials, notAuthorized }
    public private(set) var owner: UUID?
    private struct Identity: Equatable {
        let deviceID: UUID
        let tokenHash: String
        let session: UUID
    }
    private var identity: Identity?
    public init() {}
    public mutating func admit(_ id: UUID, device: DeviceClaim? = nil, session: UUID? = nil,
                               verify: () -> Bool, authorize: () -> Bool = { true }) -> Result {
        let claimant: Identity?
        if let device, let session {
            claimant = Identity(deviceID: device.id, tokenHash: device.tokenHash, session: session)
        } else {
            claimant = nil
        }
        guard owner == nil || (claimant != nil && claimant == identity) else { return .busy }
        guard verify() else { return .invalidCredentials }
        guard authorize() else { return .notAuthorized }
        owner = id
        identity = claimant
        return .accepted
    }
    public mutating func preventHandoff() { identity = nil }
    public mutating func release(_ id: UUID) {
        guard owner == id else { return }
        owner = nil
        identity = nil
    }
}
