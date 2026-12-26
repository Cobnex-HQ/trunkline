import Foundation
import Combine
import Network
import LocalAuthentication
import UIKit
#if canImport(TrunklineCore)
import TrunklineCore
#endif

@MainActor
final class ConnectionModel: ObservableObject {
    enum Phase { case setup, connecting, authenticating, connected }
    @Published var phase: Phase = .setup
    @Published private(set) var savedMacs: [SavedMac] = []
    private var macStore: SavedMacStore
    private var savedMacRefreshPending = false
    var preferences: MacPreferencesStore { MacPreferencesStore(defaults: defaults) }
    var selectedMacID: String? { (try? PairingDetails.parse(pairingText))?.fingerprint }
    @Published var connectionStatus = ""
    private var remote: RemoteConnection?
    private var retryTask: Task<Void, Never>?
    private var recoveryDeadlineTask: Task<Void, Never>?
    private var lastRecoveryFailure: (message: String, diagnostic: ConnectionDiagnostic)?
    @Published private(set) var isReconnectPaused = false
    private let retryDelays: [Duration] = [.milliseconds(400), .seconds(1), .seconds(2), .seconds(8), .seconds(15), .seconds(30)]
    private var retryCount = 0
    private(set) var sessionPairingLink = ""
    var isUsingAwayAccess: Bool { diagnostic.route == .away }
    @Published var pairingRequestID = UUID()
    var openPairingScanner = false
    @Published var pairingText: String
    @Published var passcode = ""
    @Published var rememberPasscode = false
    @Published var name = "Your Mac"
    @Published var diagnostic = ConnectionDiagnostic()
    @Published private(set) var startupTiming = ConnectionStartupTiming()
    private(set) var preparedDesktop: DesktopSession?
    @Published var error: String?
    @Published var roundTripMS: Int?
    private(set) var roundTripTime: TimeInterval?
    let portable = PortableViewer()
    @Published var desktopDisplay = DesktopDisplay.fallback
    @Published var sessions: [TerminalSessionInfo] = []
    @Published var selectedTerminalID: UUID?
    @Published var workspaceSection: WorkspaceSection = .desktop {
        didSet { if workspaceSection != .desktop { cancelDesktop() } }
    }
    @Published private var desktopResumeMacID: String?
    var wantsDesktopOpen: Bool {
        guard let desktopResumeMacID else { return false }
        return desktopResumeMacID == selectedMacID
    }
    var shouldShowReconnect: Bool {
        guard phase != .connected, !isReconnectPaused else { return false }
        if let resume = resumeConnection, resume.pairingLink == pairingText,
           resume.authenticated || resume.usedSavedPasscode { return true }
        return isUnlockingSaved || canResumeSavedLaunch ||
            (wantsDesktopOpen && phase != .setup)
    }
    // Keep the connection credential only for this app process. Persistent
    // credentials remain in the user-presence-protected Keychain.
    private struct ResumeConnection {
        let sessionID = UUID()
        let pairingLink: String
        let passcode: String
        var rememberPasscode: Bool
        let usedSavedPasscode: Bool
        var authenticated = false
        var localPairing: PairingDetails?
        var terminalID: UUID?
    }
    private var resumeConnection: ResumeConnection?
    var canRetryConnection: Bool { resumeConnection?.pairingLink == pairingText }
    private var pendingTerminalRestore: UUID?
    @Published private var handledLaunchResume = false
    private var isForeground = true
    private var windowFocused = true
    private let awakeID = UUID()
    private static var awakeWindows: Set<UUID> = []
    private let resumeStorageKey: String
    @Published private var isUnlockingSaved = false
    @Published private(set) var hasLoadedTerminals = false
    @Published private(set) var isCreatingTerminal = false
    @Published private(set) var closingTerminalIDs: Set<UUID> = []
    private var terminalCloseDeadlines: [UUID: Task<Void, Never>] = [:]
    private var terminalIDsBeforeCreation: Set<UUID>?
    private var terminalCreationDeadline: Task<Void, Never>?
    #if DEBUG
    private var loggedTerminalOutput = false
    #endif
    var onTerminalData: ((UUID, Data, Bool) -> Void)?
    var onDesktopError: ((String, String?) -> Void)?
    func createTerminal(_ kind: TerminalKind) {
        guard phase == .connected, hasLoadedTerminals, !isCreatingTerminal else { return }
        terminalIDsBeforeCreation = Set(sessions.map(\.id))
        isCreatingTerminal = true
        error = nil
        terminalCreationDeadline = Task { [weak self, terminalCreationTimeout] in
            do { try await Task.sleep(for: .seconds(terminalCreationTimeout)) } catch { return }
            guard let self, self.isCreatingTerminal else { return }
            self.finishTerminalCreation()
            self.error = "The Mac hasn’t confirmed the new session. Check the session list before trying again."
            self.send(.listTerminals)
        }
        send(.createTerminal(kind: kind, title: ""))
    }
    private func finishTerminalCreation() {
        terminalCreationDeadline?.cancel(); terminalCreationDeadline = nil
        terminalIDsBeforeCreation = nil
        isCreatingTerminal = false
    }
    func isEndingTerminal(_ id: UUID) -> Bool {
        closingTerminalIDs.contains(id) || sessions.first(where: { $0.id == id })?.isStopping == true
    }
    func closeTerminal(_ id: UUID) {
        guard phase == .connected, sessions.contains(where: { $0.id == id }), !isEndingTerminal(id) else { return }
        closingTerminalIDs.insert(id)
        error = nil
        terminalCloseDeadlines[id] = Task { [weak self, terminalCloseTimeout] in
            do { try await Task.sleep(for: .seconds(terminalCloseTimeout)) } catch { return }
            guard let self, self.closingTerminalIDs.contains(id) else { return }
            self.finishTerminalClose(id)
            self.error = "The Mac hasn’t confirmed that the session stopped. Refresh the list before trying again."
            self.send(.listTerminals)
        }
        send(.closeTerminal(id: id))
    }
    private func finishTerminalClose(_ id: UUID) {
        terminalCloseDeadlines.removeValue(forKey: id)?.cancel()
        closingTerminalIDs.remove(id)
    }
    private func clearTerminalCloses() {
        for id in closingTerminalIDs { finishTerminalClose(id) }
    }
    func receiveTerminalSessions(_ sessions: [TerminalSessionInfo]) {
        let selectedWasRunning = self.sessions.first { $0.id == selectedTerminalID }?.isRunning == true
        if self.sessions != sessions { self.sessions = sessions }
        if let id = pendingTerminalRestore {
            selectedTerminalID = sessions.first(where: { $0.id == id && $0.isRunning })?.id
            pendingTerminalRestore = nil
        }
        for id in closingTerminalIDs where !sessions.contains(where: { $0.id == id }) { finishTerminalClose(id) }
        if !hasLoadedTerminals { hasLoadedTerminals = true }
        if let previousIDs = terminalIDsBeforeCreation,
           let created = sessions.first(where: { !previousIDs.contains($0.id) }) {
            selectedTerminalID = created.id
            finishTerminalCreation()
        }
        if let selected = selectedTerminalID, !sessions.contains(where: { $0.id == selected }) { selectedTerminalID = nil }
        if selectedWasRunning, let selected = selectedTerminalID,
           sessions.first(where: { $0.id == selected })?.isRunning == false { selectedTerminalID = nil }
    }
    func sendTerminalPaste(_ text: String, id: UUID) {
        let bytes = Array(("\u{1b}[200~" + text + "\u{1b}[201~").utf8)
        for offset in stride(from: 0, to: bytes.count, by: 16384) {
            send(.terminalInput(id: id, bytes: Data(bytes[offset..<min(bytes.count, offset+16384)])))
        }
    }
    let controls = ClientControls()
    let files = ClientFiles()
    private let defaults: UserDefaults
    private let heartbeatInterval: TimeInterval
    private let heartbeatTimeout: TimeInterval
    private let backgroundConnectionGrace: Duration
    private let terminalBackgroundConnectionGrace: Duration
    private let recoveryTimeout: Duration
    private let authenticationTimeout: Duration
    private let terminalCreationTimeout: TimeInterval
    private let terminalCloseTimeout: TimeInterval
    private let deviceIdentity: @MainActor (String) throws -> DeviceClaim
    private let makeChannel: @MainActor (PairingDetails) -> SecureChannel
    private let resolveLocalMac: @MainActor (PairingDetails) async -> PairingDetails?
    private let loadAwayTicket: @MainActor (String) throws -> RemoteAccessTicket?
    private let startAwayTunnel: @MainActor (RemoteConnection, RemoteAccessTicket) async throws -> Void
    private let containsSavedSecret: (String) -> Bool
    private let unlockSavedSecret: @MainActor (String) async throws -> Data?
    init(defaults: UserDefaults = .standard, automaticallyResume: Bool = true, resumeStorageKey: String = "resume-mac-id", heartbeatInterval: TimeInterval = 5,
         heartbeatTimeout: TimeInterval = 15, backgroundConnectionGrace: Duration = .seconds(12),
         terminalBackgroundConnectionGrace: Duration = .seconds(30),
         recoveryTimeout: Duration = .seconds(55), authenticationTimeout: Duration = .seconds(12),
         terminalCreationTimeout: TimeInterval = 15, terminalCloseTimeout: TimeInterval = 10,
         deviceIdentity: @escaping @MainActor (String) throws -> DeviceClaim = { try DeviceIdentity.claim(macID: $0, name: UIDevice.current.name) },
         makeChannel: @escaping @MainActor (PairingDetails) -> SecureChannel = { SecureChannel(pairing: $0) },
         resolveLocalMac: @escaping @MainActor (PairingDetails) async -> PairingDetails? = { await LocalPairingService.discover($0) },
         loadAwayTicket: @escaping @MainActor (String) throws -> RemoteAccessTicket? = { fingerprint in
             guard let data = SecretStore.read(RemoteAccessTicket.storageKey(fingerprint)) else { return nil }
             let ticket = try JSONDecoder().decode(RemoteAccessTicket.self, from: data)
             try ticket.validate()
             return ticket
         },
         startAwayTunnel: @escaping @MainActor (RemoteConnection, RemoteAccessTicket) async throws -> Void = { try await $0.start($1) },
         containsSavedSecret: @escaping (String) -> Bool = { SecretStore.contains($0) },
         unlockSavedSecret: @escaping @MainActor (String) async throws -> Data? = { key in
             let context = LAContext()
             guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock your saved Mac connection") else { return nil }
             return SecretStore.read(key, context: context)
         }) {
        precondition(heartbeatInterval > 0 && heartbeatTimeout >= heartbeatInterval)
        precondition(terminalCreationTimeout > 0)
        precondition(terminalCloseTimeout > 0)
        self.defaults = defaults
        self.resumeStorageKey = resumeStorageKey
        desktopResumeMacID = defaults.string(forKey: resumeStorageKey + ".desktop")
        self.handledLaunchResume = !automaticallyResume
        self.macStore = SavedMacStore(defaults: defaults)
        self.heartbeatInterval = heartbeatInterval
        self.heartbeatTimeout = heartbeatTimeout
        self.backgroundConnectionGrace = backgroundConnectionGrace
        self.terminalBackgroundConnectionGrace = terminalBackgroundConnectionGrace
        self.recoveryTimeout = recoveryTimeout
        self.authenticationTimeout = authenticationTimeout
        self.terminalCreationTimeout = terminalCreationTimeout
        self.terminalCloseTimeout = terminalCloseTimeout
        self.makeChannel = makeChannel
        self.resolveLocalMac = resolveLocalMac
        self.loadAwayTicket = loadAwayTicket
        self.startAwayTunnel = startAwayTunnel
        self.deviceIdentity = deviceIdentity
        self.containsSavedSecret = containsSavedSecret
        self.unlockSavedSecret = unlockSavedSecret
        let selectionID = macStore.selectedID
        let selected = macStore.macs.first { $0.id == selectionID }
        pairingText = selected?.link ?? defaults.string(forKey: "pairing-link") ?? ""
        name = selected?.name ?? "Your Mac"
        savedMacs = macStore.macs
        files.send = { [weak self] in self?.send($0) }
        files.clipboard.localRevision = { UIPasteboard.general.changeCount }
        files.clipboard.readLocal = { UIPasteboard.general.string }
        files.clipboard.writeLocal = { UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: $0]], options: [.localOnly: true]) }
        files.onReconnect = { [weak self] in self?.disconnect() }
        controls.send = { [weak self] in self?.send($0) }
        controls.onDisplaySelection = { [weak self] display in
            guard let self, let id = self.selectedMacID else { return }
            self.preferences.update(id) { $0.displayID = display.persistentID ?? display.id }
        }
    }
    private var savedCredentialKey: String? {
        guard let pairing = try? PairingDetails.parse(pairingText) else { return nil }
        let scoped = SavedMac.credentialKey(pairing.fingerprint)
        if containsSavedSecret(scoped) { return scoped }
        if let legacy = defaults.string(forKey: "credential-pairing"),
           (try? PairingDetails.parse(legacy))?.fingerprint == pairing.fingerprint,
           containsSavedSecret("client-passcode") { return "client-passcode" }
        return nil
    }
    var canUnlockSaved: Bool { savedCredentialKey != nil }
    private var canResumeSavedLaunch: Bool {
        guard !handledLaunchResume, let id = selectedMacID,
              defaults.string(forKey: resumeStorageKey) == id else { return false }
        return canUnlockSaved
    }
    func selectMac(_ id: String) {
        guard phase == .setup, let mac = savedMacs.first(where: { $0.id == id }) else { return }
        clearResume()
        passcode = ""; rememberPasscode = false; error = nil
        pairingText = mac.link; name = mac.name
        macStore.select(id); pairingRequestID = UUID()
    }
    func switchMac(_ id: String) {
        guard savedMacs.contains(where: { $0.id == id }), id != selectedMacID else { return }
        disconnect(); selectMac(id)
    }
    private var channel: SecureChannel?
    private var connectionAttempt: ConnectionAttempt?
    private var heartbeat: Timer?
    private var routeProbe: Task<Void, Never>?
    private var backgroundDisconnectTask: Task<Void, Never>?
    private var handshakeTimeout: Task<Void, Never>?
    private var pingSent: TimeInterval?
    private var lastCompanionMessageAt: TimeInterval?
    private var connectionID = UUID()

    func receivePairingLink(_ url: URL) {
        guard phase == .setup else { return }
        do {
            let pairing = try PairingDetails.parse(url.absoluteString)
            clearResume()
            if let saved = defaults.string(forKey: "pairing-link"),
               let previous = try? PairingDetails.parse(saved), previous.fingerprint == pairing.fingerprint,
               SecretStore.read(DesktopTrustKey.current(pairing)) == nil,
               let certificate = SecretStore.read(DesktopTrustKey.legacy(previous)) {
                try SecretStore.write(certificate, key: DesktopTrustKey.current(pairing))
            }
            if pairingText != pairing.link { passcode = "" }
            pairingText = try saveRemoteTicket(pairing).link
            macStore.save(try PairingDetails.parse(pairingText))
            savedMacs = macStore.macs
            if let selected = savedMacs.first(where: { $0.id == pairing.fingerprint }) {
                name = selected.name
            }
            rememberPasscode = false
            error = nil
            pairingRequestID = UUID()
        } catch { self.error = error.localizedDescription }
    }

    private func saveRemoteTicket(_ pairing: PairingDetails) throws -> PairingDetails {
        if let remote = pairing.remote {
            try SecretStore.write(JSONEncoder().encode(remote), key: RemoteAccessTicket.storageKey(pairing.fingerprint))
        }
        return try PairingDetails(host: pairing.host, port: pairing.port, fingerprint: pairing.fingerprint)
    }
    func connect() {
        guard phase == .setup, isForeground else { return }
        isReconnectPaused = false
        resetRecoveryBudget()
        if !isUnlockingSaved { startupTiming.begin(at: ProcessInfo.processInfo.systemUptime) }
        if passcode.isEmpty, canRetryConnection {
            startConnection()
            return
        }
        do {
            let pairing = try saveRemoteTicket(PairingDetails.parse(pairingText))
            guard !passcode.isEmpty else { error = "Enter the connection passcode you set on your Mac."; return }
            pairingText = pairing.link
            resumeConnection = ResumeConnection(pairingLink: pairing.link, passcode: passcode,
                                                rememberPasscode: rememberPasscode, usedSavedPasscode: isUnlockingSaved)
            passcode = ""
            startConnection()
        } catch { self.error = error.localizedDescription }
    }
    private func startConnection() {
        guard let resume = resumeConnection, canRetryConnection else { return }
        let now = ProcessInfo.processInfo.systemUptime
        startupTiming.beginAttempt(at: now)
        if wantsDesktopOpen, workspaceSection == .desktop { startupTiming.requestDesktop(at: now) }
        if networkAvailable == false {
            error = nil; connectionStatus = "Waiting for a network connection…"; phase = .connecting
            return
        }
        startRecoveryDeadline()
        diagnostic.begin(route: .local)
        pendingTerminalRestore = resume.terminalID
        do {
            let saved = try PairingDetails.parse(resume.pairingLink)
            let ticket = try? loadAwayTicket(saved.fingerprint)
            let pairing = resume.localPairing ?? saved
            error = nil
            phase = .connecting
            connectionStatus = "Connecting to your Mac…"
            let id = UUID(); connectionID = id
            let attempt = ConnectionAttempt(makeChannel: makeChannel) { [weak self] outcome in
                guard let self, self.connectionID == id else { return }
                switch outcome {
                case let .success(ready):
                    self.diagnostic.begin(route: ready.route)
                    self.remote = ready.remote
                    self.remote?.onLost = { [weak self] message in
                        self?.channelFailed(message, cause: .interrupted)
                    }
                    self.beginChannel(ready.pairing, passcode: resume.passcode, channel: ready.channel)
                case let .failure(failure):
                    self.connectionAttempt = nil
                    self.diagnostic.begin(route: failure.route)
                    self.channelFailed(failure.message, cause: failure.cause)
                }
            }
            connectionAttempt = attempt
            attempt.start(pairing, ticket: ticket, discover: resolveLocalMac, startAway: startAwayTunnel)
        } catch { connectionFailed(error.localizedDescription, cause: .directRouteUnavailable) }
    }
    private func beginChannel(_ pairing: PairingDetails, passcode: String, channel: SecureChannel) {
            diagnostic.advance(.secureConnection)
            sessionPairingLink = pairing.link
            connectionStatus = isUsingAwayAccess ? "Direct connection established. Authenticating…" : "Connecting to your Mac…"
            let connectionLink = pairingText
            error = nil; phase = .connecting
            let id = connectionID
            self.channel = channel
            handshakeTimeout = Task { [weak self, weak channel, authenticationTimeout] in
                do { try await Task.sleep(for: authenticationTimeout) } catch { return }
                guard let self, let channel, self.channel === channel, self.connectionID == id,
                      self.phase == .authenticating else { return }
                self.channelFailed("The Mac didn’t confirm your passcode. Check its connection and try again.", cause: .authenticationTimeout)
            }
            channel.onMessage = { [weak self, weak channel] message in
                guard let self, let channel, self.channel === channel, self.connectionID == id else { return }
                if self.phase == .connected {
                    if case let .desktopImage(data) = message { self.portable.receive(data); return }
                    self.cancelRouteProbe()
                    self.lastCompanionMessageAt = ProcessInfo.processInfo.systemUptime
                    if self.controls.handle(message) {
                        if case .controls = message, let id = self.selectedMacID {
                            self.controls.restoreDisplay(from: self.preferences.load(id))
                        }
                        return
                    }
                    switch message {
                    case let .awayTicket(ticket):
                        do {
                            try ticket.validate()
                            try SecretStore.write(JSONEncoder().encode(ticket),
                                                  key: RemoteAccessTicket.storageKey(pairing.fingerprint))
                        } catch { self.error = "Couldn’t save outside-network access for this Mac." }
                        return
                    case let .terminals(sessions):
                        self.receiveTerminalSessions(sessions)
                        return
                    case let .terminalOutput(id, bytes, reset):
                        #if DEBUG
                        if self.isUsingAwayAccess && !self.loggedTerminalOutput && !bytes.isEmpty {
                            self.loggedTerminalOutput = true; print("TRUNKLINE_REMOTE terminal_output_received"); fflush(stdout)
                        }
                        #endif
                        self.onTerminalData?(id, bytes, reset); return
                    case let .operationError(error, context):
                        self.handleOperationError(error, context: context)
                        return
                    default: break
                    }
                    if self.files.handle(message) { return }
                }
                switch message {
                case let .accepted(name, display, fileFeatures):
                    guard self.phase == .authenticating else { return }
                    self.handshakeTimeout?.cancel(); self.handshakeTimeout = nil
                    self.connectionAttempt?.acceptCurrent(); self.connectionAttempt = nil
                    #if DEBUG
                    if self.isUsingAwayAccess { print("TRUNKLINE_REMOTE companion_authenticated"); fflush(stdout) }
                    self.loggedTerminalOutput = false
                    #endif
                    self.portable.configure(fileFeatures)
                    self.files.configure(fileFeatures: fileFeatures)
                    self.resumeConnection?.authenticated = true
                    self.resetRecoveryBudget()
                    if !self.isUsingAwayAccess { self.resumeConnection?.localPairing = pairing }
                    self.name = name; self.desktopDisplay = display; self.phase = .connected
                    self.diagnostic.advance(.connected)
                    self.startupTiming.authenticate(at: ProcessInfo.processInfo.systemUptime)
                    #if DEBUG
                    if let secure = self.startupTiming.secureMS, let auth = self.startupTiming.authenticationMS {
                        print("TRUNKLINE_STARTUP route=\(self.isUsingAwayAccess ? "away" : "local") secure_ms=\(secure) authentication_ms=\(auth)")
                        fflush(stdout)
                    }
                    #endif
                    defaults.set(connectionLink, forKey: "pairing-link")
                    if let paired = try? PairingDetails.parse(connectionLink) {
                        if !self.portable.enabled {
                            self.files.configureClipboard(macID: paired.fingerprint, defaults: self.defaults)
                        }
                        if !self.windowFocused { self.files.clipboard.pause() }
                        self.macStore.save(paired, name: name)
                        self.savedMacs = self.macStore.macs
                        self.defaults.set(paired.fingerprint, forKey: self.resumeStorageKey)
                    }
                    if let resume = self.resumeConnection, resume.rememberPasscode {
                        do {
                            let paired = try PairingDetails.parse(connectionLink)
                            try SecretStore.writeProtected(Data(resume.passcode.utf8), key: SavedMac.credentialKey(paired.fingerprint))
                        } catch { self.error = "Connected, but the passcode could not be saved." }
                        self.resumeConnection?.rememberPasscode = false
                    }
                    self.handledLaunchResume = true
                    self.passcode = ""
                    self.setAwake(true)
                    self.startHeartbeat()
                    if !self.portable.enabled { self.channel?.send(.listTerminals) }
                case .pong:
                    if self.phase == .connected, let sent = self.pingSent {
                        let now = ProcessInfo.processInfo.systemUptime
                        let elapsedMS = Int(max(0, now - sent) * 1000)
                        if self.roundTripMS != elapsedMS { self.roundTripMS = elapsedMS }
                        self.roundTripTime = now
                        self.pingSent = nil
                    }
                case let .failure(message, cause):
                    if cause == nil, self.phase == .connected, message == ConnectionFailureCause.sessionExpired.guidance {
                        self.channelFailed(message, cause: .sessionExpired)
                    } else if let cause, cause != .unknown {
                        self.channelFailed(message, cause: cause)
                    } else {
                        // Legacy hosts send explicit disconnects without a cause.
                        self.connectionFailed(message, cause: .unknown)
                    }
                default: break
                }
            }
            channel.onClose = { [weak self, weak channel] reason in
                guard let self, let channel, self.channel === channel, self.connectionID == id else { return }
                let cause = channel.failureCause ?? .interrupted
                self.channelFailed(reason, cause: cause)
            }
            startupTiming.secure(at: ProcessInfo.processInfo.systemUptime)
            phase = .authenticating
            diagnostic.advance(.authentication)
            do {
                var device = try deviceIdentity(pairing.fingerprint)
                device.receivesAwayTicket = true
                device.connectionSession = resumeConnection?.sessionID
                channel.send(.authenticate(passcode: passcode, device: device))
                prepareDesktopDuringAuthentication(pairing)
            } catch { connectionFailed(error.localizedDescription, cause: .unknown) }
    }
    private func channelFailed(_ message: String, cause: ConnectionFailureCause) {
        switch cause {
        case .networkUnavailable, .addressNotFound, .notListening, .unreachable, .authenticationTimeout, .directRouteUnavailable, .interrupted, .unknown:
            if phase == .authenticating, let connectionAttempt {
                handshakeTimeout?.cancel(); handshakeTimeout = nil
                preparedDesktop?.close(); preparedDesktop = nil
                remote?.onLost = nil; remote = nil
                channel = nil
                phase = .connecting; connectionStatus = "Trying another route to your Mac…"
                connectionAttempt.rejectCurrent(message, cause: cause, resuming: resumeConnection?.authenticated == true && retryCount == 0)
                return
            }
            transportFailed(message, cause: cause)
        case .hostBusy where resumeConnection?.authenticated == true || resumeConnection?.usedSavedPasscode == true:
            transportFailed(message, cause: cause)
        case .sessionExpired where resumeConnection?.authenticated == true:
            transportFailed(message, cause: cause)
        default:
            connectionFailed(message, cause: cause)
        }
    }
    func unlockSaved() async {
        guard canUnlockSaved, phase == .setup, isForeground, !isUnlockingSaved else { return }
        isUnlockingSaved = true
        defer { isUnlockingSaved = false }
        let expectedPairing = pairingText
        let expectedConnectionID = connectionID
        guard let key = savedCredentialKey else { return }
        startupTiming.begin(at: ProcessInfo.processInfo.systemUptime)
        do {
            guard let data = try await unlockSavedSecret(key), pairingText == expectedPairing,
                  connectionID == expectedConnectionID, isForeground, !Task.isCancelled,
                  let value = String(data: data, encoding: .utf8) else { return }
            guard phase == .setup else { return }
            if key == "client-passcode", let pairing = try? PairingDetails.parse(expectedPairing) {
                try SecretStore.writeProtected(data, key: SavedMac.credentialKey(pairing.fingerprint))
                SecretStore.delete(key); defaults.removeObject(forKey: "credential-pairing")
            }
            passcode = value; connect()
        } catch {
            if connectionID == expectedConnectionID, isForeground, !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
    func forget() {
        guard let pairing = try? PairingDetails.parse(pairingText) else { return }
        disconnect()
        SecretStore.delete(RemoteAccessTicket.storageKey(pairing.fingerprint))
        SecretStore.delete(SavedMac.credentialKey(pairing.fingerprint))
        if let legacy = defaults.string(forKey: "credential-pairing"),
           (try? PairingDetails.parse(legacy))?.fingerprint == pairing.fingerprint {
            SecretStore.delete("client-passcode"); defaults.removeObject(forKey: "credential-pairing")
        }
        MacPreferencesStore(defaults: defaults).remove(pairing.fingerprint)
        macStore.remove(pairing.fingerprint); savedMacs = macStore.macs
        defaults.removeObject(forKey: "pairing-link")
        pairingText = ""; passcode = ""; rememberPasscode = false
        if let next = macStore.selectedID { selectMac(next) }
    }
    func disconnect() {
        clearResume()
        workspaceSection = .desktop
        passcode = ""
        stopConnection()
    }
    func requestDesktop() {
        guard phase == .connected, let id = selectedMacID else { return }
        startupTiming.requestDesktop(at: ProcessInfo.processInfo.systemUptime)
        guard desktopResumeMacID != id else { return }
        desktopResumeMacID = id
        defaults.set(id, forKey: resumeStorageKey + ".desktop")
    }
    private func prepareDesktopDuringAuthentication(_ pairing: PairingDetails) {
        guard wantsDesktopOpen, workspaceSection == .desktop else { return }
        let desktop = DesktopSession()
        if desktop.prepareWhileAuthenticating(pairing) { preparedDesktop = desktop }
    }
    func firstDesktopFrameHandler() -> () -> Void {
        let id = connectionID
        return { [weak self] in
            guard let self, self.connectionID == id else { return }
            self.recordFirstDesktopFrame()
        }
    }
    private func recordFirstDesktopFrame() {
        guard phase == .connected, wantsDesktopOpen, startupTiming.firstFrameMS == nil else { return }
        startupTiming.showFirstFrame(at: ProcessInfo.processInfo.systemUptime)
        #if DEBUG
        if let elapsed = startupTiming.firstFrameMS {
            print("TRUNKLINE_STARTUP desktop_first_frame_ms=\(elapsed)")
            fflush(stdout)
        }
        #endif
    }
    func cancelDesktop() {
        guard desktopResumeMacID != nil else { return }
        desktopResumeMacID = nil
        defaults.removeObject(forKey: resumeStorageKey + ".desktop")
    }
    private func clearResume() {
        connectionID = UUID()
        resumeConnection = nil
        cancelDesktop()
        pendingTerminalRestore = nil
        isReconnectPaused = false
        resetRecoveryBudget()
        handledLaunchResume = true
        defaults.removeObject(forKey: self.resumeStorageKey)
    }
    private func stopConnection() {
        if phase == .connected && hasLoadedTerminals { resumeConnection?.terminalID = selectedTerminalID }
        connectionID = UUID()
        preparedDesktop?.close(); preparedDesktop = nil
        connectionAttempt?.cancel(); connectionAttempt = nil
        backgroundDisconnectTask?.cancel(); backgroundDisconnectTask = nil
        retryTask?.cancel(); retryTask = nil
        remote?.stop(); remote = nil
        channel?.onClose = nil; channel?.close(); channel = nil
        resetSession()
    }
    private func connectionFailed(_ message: String, cause: ConnectionFailureCause) {
        disconnect()
        error = message
        diagnostic.fail(cause)
    }
    private func startRecoveryDeadline() {
        guard recoveryDeadlineTask == nil else { return }
        recoveryDeadlineTask = Task { [weak self, recoveryTimeout, authenticationTimeout] in
            do { try await Task.sleep(for: recoveryTimeout) } catch { return }
            if self?.phase == .authenticating {
                do { try await Task.sleep(for: authenticationTimeout) } catch { return }
            }
            guard let self else { return }
            self.recoveryDeadlineTask = nil
            guard self.isForeground, self.canRetryConnection, self.networkAvailable != false,
                  self.phase == .connecting || self.phase == .authenticating else { return }
            self.pauseReconnect()
        }
    }
    private func resetRecoveryBudget() {
        recoveryDeadlineTask?.cancel(); recoveryDeadlineTask = nil
        retryCount = 0
        lastRecoveryFailure = nil
    }
    private func pauseReconnect() {
        let failure = lastRecoveryFailure
        stopConnection()
        resetRecoveryBudget()
        isReconnectPaused = true
        if let failure {
            diagnostic = failure.diagnostic
            error = failure.message
        } else {
            diagnostic.fail(.unreachable)
            error = "Couldn’t reach your Mac. Check that it’s awake and sharing."
        }
    }
    private func transportFailed(_ message: String, cause: ConnectionFailureCause) {
        let failedSetup = phase == .connecting
        stopConnection()
        diagnostic.fail(cause)
        guard isForeground, canRetryConnection else {
            error = message
            return
        }
        lastRecoveryFailure = (message, diagnostic)
        guard networkAvailable != false else { startConnection(); return }
        startRecoveryDeadline()
        guard retryCount < retryDelays.count else { pauseReconnect(); return }
        let delay = retryDelays[retryCount]
        retryCount += 1
        error = nil
        switch cause {
        case .hostBusy: connectionStatus = "Your Mac is still in use. Waiting to reconnect…"
        case .sessionExpired: connectionStatus = "Renewing your Mac connection…"
        case .directRouteUnavailable: connectionStatus = "Away access couldn’t find a direct route. Retrying…"
        default:
            connectionStatus = failedSetup
                ? "Couldn’t reach your Mac yet. Retrying…"
                : "Connection interrupted. Retrying…"
        }
        phase = .connecting
        let id = connectionID
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.connectionID == id else { return }
            self.retryTask = nil
            self.startConnection()
        }
    }
    private var hasOpenTerminal: Bool { workspaceSection == .terminal && selectedTerminalID != nil }

    func applicationDidEnterBackground(keepConnectionBriefly: Bool = true) {
        isForeground = false
        cancelRouteProbe()
        resetRecoveryBudget()
        passcode = ""
        if phase == .connected && hasLoadedTerminals { resumeConnection?.terminalID = selectedTerminalID }
        guard keepConnectionBriefly, phase == .connected else { stopConnection(); return }
        files.clipboard.pause()
        setAwake(false)
        heartbeat?.invalidate(); heartbeat = nil
        pingSent = nil
        guard backgroundDisconnectTask == nil else { return }
        let grace = hasOpenTerminal ? terminalBackgroundConnectionGrace : backgroundConnectionGrace
        backgroundDisconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: grace) } catch { return }
            guard let self, !self.isForeground else { return }
            self.backgroundDisconnectTask = nil
            self.stopConnection()
        }
    }
    func applicationDidBecomeActive() async {
        guard !Task.isCancelled else { return }
        backgroundDisconnectTask?.cancel(); backgroundDisconnectTask = nil
        let wasBackgrounded = !isForeground
        isForeground = true
        if lastNetworkPath != nil { updateNetworkPath(pathMonitor.currentPath) }
        guard !isReconnectPaused else { return }
        if phase == .connected {
            if wasBackgrounded && !canRetryConnection { stopConnection() }
            else {
                setAwake(true)
                startHeartbeat()
                if windowFocused { files.clipboard.activate() }
                return
            }
        }
        guard phase == .setup else { return }
        if resumeConnection != nil {
            if canRetryConnection {
                if wasBackgrounded {
                    startConnection()
                }
            } else { clearResume() }
        } else if !handledLaunchResume {
            let shouldUnlock = canResumeSavedLaunch
            handledLaunchResume = true
            if shouldUnlock { await unlockSaved() }
        }
    }
    private var lastNetworkPath: NWPath?
    private var networkAvailable: Bool?
    private var routeMonitoringStarted = false
    private let pathMonitor = NWPathMonitor()
    func startRouteMonitoring() {
        guard !routeMonitoringStarted else { return }
        routeMonitoringStarted = true
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateNetworkPath(self.pathMonitor.currentPath)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.trunkline.route"))
    }
    private func updateNetworkPath(_ path: NWPath) {
        let changed = lastNetworkPath.map { previous in
            let interfaces: [NWInterface.InterfaceType] = [.wifi, .cellular, .wiredEthernet, .other, .loopback]
            return interfaces.contains { previous.usesInterfaceType($0) != path.usesInterfaceType($0) }
                || Set(previous.gateways) != Set(path.gateways)
                || previous.localEndpoint != path.localEndpoint
        } ?? false
        lastNetworkPath = path
        networkChanged(available: path.status != .unsatisfied, pathChanged: changed)
    }
    func networkChanged(available: Bool, pathChanged: Bool = true) {
        let wasAvailable = networkAvailable
        networkAvailable = available
        let routeChanged = available ? wasAvailable == false || (wasAvailable == true && pathChanged) : wasAvailable != false
        guard routeChanged else { return }
        resumeConnection?.localPairing = nil
        guard phase != .setup, canRetryConnection else { return }
        if !isForeground && phase == .connected && hasOpenTerminal { return }
        if available && phase == .connected {
            if isForeground { probeActiveRoute() }
            return
        }
        if isForeground { restartConnection() }
        else { stopConnection() }
    }
    private func restartConnection() {
        stopConnection()
        retryCount = 0
        startConnection()
    }
    private func probeActiveRoute() {
        guard routeProbe == nil else { return }
        let id = connectionID
        routeProbe = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self, self.connectionID == id, self.phase == .connected else { return }
            self.restartConnection()
        }
        if pingSent == nil { pingSent = ProcessInfo.processInfo.systemUptime }
        channel?.send(.ping)
    }
    private func cancelRouteProbe() {
        routeProbe?.cancel()
        routeProbe = nil
    }
    func refreshSavedMacs() {
        // UserDefaults can notify synchronously inside SavedMacStore.save().
        // Wait for its exclusive mutation and all related writes to finish.
        guard !savedMacRefreshPending else { return }
        savedMacRefreshPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.savedMacRefreshPending = false
            self.macStore.refresh()
            if self.savedMacs != self.macStore.macs { self.savedMacs = self.macStore.macs }
        }
    }
    func setWindowFocused(_ focused: Bool) {
        windowFocused = focused
        if focused && isForeground && phase == .connected { files.clipboard.activate() }
        else { files.clipboard.pause() }
    }
    func refreshAwakeState() { UIApplication.shared.isIdleTimerDisabled = !Self.awakeWindows.isEmpty }
    private func setAwake(_ awake: Bool) {
        if awake { Self.awakeWindows.insert(awakeID) }
        else { Self.awakeWindows.remove(awakeID) }
        UIApplication.shared.isIdleTimerDisabled = !Self.awakeWindows.isEmpty
    }
    deinit {
        pathMonitor.cancel()
        let id = awakeID
        Task { @MainActor in
            Self.awakeWindows.remove(id)
            UIApplication.shared.isIdleTimerDisabled = !Self.awakeWindows.isEmpty
        }
    }

    func handleOperationError(_ text: String, context: OperationContext?) {
        switch context?.domain {
        case .files, .clipboard:
            files.handle(.operationError(text, context: context))
        case .terminal:
            finishTerminalCreation(); clearTerminalCloses(); error = text
        case .desktop:
            if let onDesktopError { onDesktopError(text, context?.requestID) }
            else { error = text }
        case .general:
            error = text
        case nil:
            // Older hosts cannot identify the source. Preserve their behavior.
            finishTerminalCreation()
            if files.isBusy { files.handle(.operationError(text)) }
            else { error = text }
        }
    }
    func send(_ message: WireMessage) { if phase == .connected { channel?.send(message) } }
    private func startHeartbeat() {
        guard heartbeat == nil else { return }
        let id = connectionID
        let heartbeat = Timer(timeInterval: heartbeatInterval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.connectionID == id, self.phase == .connected else { timer.invalidate(); return }
                self.checkHeartbeat()
            }
        }
        self.heartbeat = heartbeat
        RunLoop.main.add(heartbeat, forMode: .common)
        if pingSent == nil { checkHeartbeat() }
    }
    private func checkHeartbeat() {
        guard phase == .connected else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let sent = pingSent {
            // Authenticated application traffic proves the connection is live even if its pong is late.
            let lastActivity = max(sent, lastCompanionMessageAt ?? sent)
            guard now - lastActivity >= heartbeatTimeout else { return }
            transportFailed("Connection lost. Check your Mac and network, then reconnect.", cause: .interrupted)
        } else {
            pingSent = now
            channel?.send(.ping)
        }
    }
    private func resetSession() {
        portable.configure(nil)
        cancelRouteProbe()
        controls.reset()
        finishTerminalCreation()
        clearTerminalCloses()
        hasLoadedTerminals = false
        sessions = []; selectedTerminalID = nil; onTerminalData = nil; onDesktopError = nil
        files.reset(preserveResumable: true)
        sessionPairingLink = ""; connectionStatus = ""
        phase = .setup; heartbeat?.invalidate(); heartbeat = nil
        handshakeTimeout?.cancel(); handshakeTimeout = nil
        roundTripMS = nil; roundTripTime = nil; pingSent = nil
        lastCompanionMessageAt = nil
        setAwake(false)
    }
}
