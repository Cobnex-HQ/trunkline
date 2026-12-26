import Foundation
import TrunklineCore

/// Routes open pinned TLS in parallel, then authenticate one at a time.
@MainActor
final class ConnectionAttempt {
    struct Ready {
        let pairing: PairingDetails
        let channel: SecureChannel
        let route: ConnectionDiagnostic.Route
        let remote: RemoteConnection?
    }

    struct Failure: Error {
        let message: String
        let cause: ConnectionFailureCause
        let route: ConnectionDiagnostic.Route
    }

    private struct Candidate {
        let pairing: PairingDetails
        let channel: SecureChannel
        let route: ConnectionDiagnostic.Route
    }

    private let makeChannel: (PairingDetails) -> SecureChannel
    private var completion: ((Result<Ready, Failure>) -> Void)?
    private var channels: [UUID: Candidate] = [:]
    private var ready: [UUID] = []
    private var authenticating: UUID?
    private var discovery: Task<Void, Never>?
    private var awaySetup: Task<Void, Never>?
    private var away: RemoteConnection?
    private var failure: Failure?

    init(makeChannel: @escaping (PairingDetails) -> SecureChannel,
         completion: @escaping (Result<Ready, Failure>) -> Void) {
        self.makeChannel = makeChannel
        self.completion = completion
    }

    func start(_ saved: PairingDetails, ticket: RemoteAccessTicket?,
               discover: @escaping @MainActor (PairingDetails) async -> PairingDetails?,
               startAway: @escaping @MainActor (RemoteConnection, RemoteAccessTicket) async throws -> Void) {
        discovery = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await discover(saved)
            guard let self, !Task.isCancelled else { return }
            self.discovery = nil
            if let result, result != saved, result.fingerprint == saved.fingerprint, result.port == saved.port {
                self.connect(result, route: .local)
            }
            self.finishIfExhausted()
        }
        if let ticket {
            let remote = RemoteConnection()
            away = remote
            remote.onLost = { [weak self] message in self?.awayFailed(message, cause: .directRouteUnavailable) }
            awaySetup = Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    try await startAway(remote, ticket)
                    guard let self, !Task.isCancelled else { return }
                    self.awaySetup = nil
                    let pairing = try PairingDetails(host: "127.0.0.1", port: saved.port, fingerprint: saved.fingerprint)
                    self.connect(pairing, route: .away)
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    let cause: ConnectionFailureCause
                    switch error as? RemoteConnection.StartFailure {
                    case .inUse: cause = .clientBusy
                    case .closing: cause = .interrupted
                    default: cause = .directRouteUnavailable
                    }
                    self.awayFailed(error.localizedDescription, cause: cause)
                }
            }
        }
        connect(saved, route: .local)
    }

    func cancel() {
        completion = nil
        discovery?.cancel(); discovery = nil
        stopAway()
        for candidate in channels.values { close(candidate.channel) }
        channels.removeAll()
        ready.removeAll()
        authenticating = nil
    }

    func acceptCurrent() {
        guard let id = authenticating, let candidate = channels.removeValue(forKey: id) else { return }
        if candidate.route == .away { away = nil }
        cancel()
    }

    func rejectCurrent(_ message: String, cause: ConnectionFailureCause, resuming: Bool = false) {
        guard let id = authenticating, let candidate = channels.removeValue(forKey: id) else { return }
        authenticating = nil
        if candidate.route == .away { stopAway() }
        close(candidate.channel)
        // A pinned local socket already reached the saved Mac. On resume, retry
        // that address promptly if only Bonjour is outstanding. The next attempt
        // restarts discovery. Keep ready alternatives and Away setup intact.
        if resuming, candidate.route == .local, channels.isEmpty, awaySetup == nil {
            discovery?.cancel()
            discovery = nil
        }
        recordFailure(Failure(message: message, cause: cause, route: candidate.route))
        authenticateNext()
    }

    private func connect(_ pairing: PairingDetails, route: ConnectionDiagnostic.Route) {
        let id = UUID()
        let channel = makeChannel(pairing)
        channels[id] = Candidate(pairing: pairing, channel: channel, route: route)
        channel.onReady = { [weak self] in
            guard let self, self.channels[id] != nil else { return }
            self.ready.append(id)
            self.authenticateNext()
        }
        channel.onClose = { [weak self] message in
            guard let self, let candidate = self.channels.removeValue(forKey: id) else { return }
            self.ready.removeAll { $0 == id }
            let cause = candidate.channel.failureCause ?? .interrupted
            if route == .away { self.stopAway() }
            self.recordFailure(Failure(message: message, cause: cause, route: route))
        }
        channel.start()
    }

    private func authenticateNext() {
        guard authenticating == nil, let id = ready.first, let candidate = channels[id] else { return }
        ready.removeFirst()
        authenticating = id
        completion?(.success(Ready(pairing: candidate.pairing, channel: candidate.channel, route: candidate.route,
                                   remote: candidate.route == .away ? away : nil)))
    }

    private func awayFailed(_ message: String, cause: ConnectionFailureCause) {
        stopAway()
        for id in channels.keys.filter({ channels[$0]?.route == .away }) {
            ready.removeAll { $0 == id }
            if let candidate = channels.removeValue(forKey: id) { close(candidate.channel) }
        }
        recordFailure(Failure(message: message, cause: cause, route: .away))
    }

    private func stopAway() {
        awaySetup?.cancel(); awaySetup = nil
        away?.onLost = nil
        away?.stop(); away = nil
    }

    private func close(_ channel: SecureChannel) {
        channel.onClose = nil
        channel.close()
    }

    private func recordFailure(_ newFailure: Failure) {
        switch (failure?.cause, newFailure.cause) {
        case (.identityUnverified, _), (.some, .clientBusy):
            break
        case (nil, _), (_, .identityUnverified), (.clientBusy, _):
            failure = newFailure
        default:
            if newFailure.route == .away { failure = newFailure }
        }
        finishIfExhausted()
    }

    private func finishIfExhausted() {
        if channels.isEmpty, discovery == nil, awaySetup == nil, let failure { finish(.failure(failure)) }
    }

    private func finish(_ outcome: Result<Ready, Failure>) {
        let callback = completion
        cancel()
        callback?(outcome)
    }
}
