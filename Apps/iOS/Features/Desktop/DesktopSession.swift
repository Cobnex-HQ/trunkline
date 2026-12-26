#if canImport(TrunklineCore)
import TrunklineCore
#endif
import SwiftUI
import CryptoKit

@MainActor
final class DesktopSession: ObservableObject {
    struct Application: Identifiable { let id: String; let name: String }
    @Published var apps: [Application] = []
    @Published var busy = false
    @Published var paired = false
    @Published private(set) var needsRepair = false
    @Published var hostReady = false
    @Published var pin: String?
    @Published var error: String?
    @Published var stream: StreamConfiguration?
    @Published var presenting = false
    @Published var profile: StreamProfile = .responsive { didSet { persist(\.profile, profile) } }
    @Published var inputMode: DesktopInputMode = .directTouch { didSet { persist(\.inputMode, inputMode) } }
    @Published var pacing: StreamPacingMode = .lowLatency { didSet { persist(\.pacing, pacing) } }
    @Published var highRefresh = false { didSet { persist(\.highRefresh, highRefresh) } }
    @Published var preferHEVC = false { didSet { persist(\.preferHEVC, preferHEVC) } }
    @Published var stats = false { didSet { persist(\.statistics, stats) } }
    @Published var adaptiveQuality = true { didSet { persist(\.adaptiveQuality, adaptiveQuality) } }
    private(set) var engine: TrunklineStream
    private let engineFactory: () -> TrunklineStream
    private let readCertificate: (String) -> Data?
    private var preferenceID: String?
    private var preferences = MacPreferencesStore()
    private let discoveryTimeout: Duration
    private let pairingTimeout: Duration
    private let discoveryRetryDelays: [Duration] = [.milliseconds(250), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
    private var discoveryRetryCount = 0
    private var streamRetryCount = 0
    private var streamRetryDelay: Duration?
    private var streamVisibleSince: TimeInterval?
    private var recoveryBitrateKbps: Int?
    private var discovering = false
    private var deadline: Task<Void, Never>?
    private var operationID: UUID?
    private var address = ""
    private var certificateKey = ""
    private var replacingPairing = false
    private var closed = false
    private var openRequested = false
    private var prefetchedPairing: PairingDetails?
    private var restoringDesktop = false
    private var pendingLaunch: Application?
    private static let occupiedMessage = "A desktop is open in another window. Close that desktop before opening this one."
    var canOpenDesktop: Bool { !needsRepair && (!busy || discovering) }
    var awaitingOpen: Bool { address.isEmpty || busy }
    var recoveringStream: Bool { streamRetryCount > 0 && busy && !presenting }
    private var approvePairing: ((DesktopPairRequest) -> Void)?
    var display = DesktopDisplay.fallback
    var usesTabletDisplay = false
    init(discoveryTimeout: Duration = .seconds(15), pairingTimeout: Duration = .seconds(30),
         readCertificate: @escaping (String) -> Data? = { SecretStore.read($0) },
         engineFactory: @escaping () -> TrunklineStream = { TrunklineStream() }) {
        self.discoveryTimeout = discoveryTimeout; self.pairingTimeout = pairingTimeout
        self.readCertificate = readCertificate
        self.engineFactory = engineFactory; self.engine = engineFactory()
    }
    func configurePreferences(macID: String, store: MacPreferencesStore) {
        preferenceID = nil
        preferences = store
        let saved = store.load(macID)
        profile = saved.profile; inputMode = saved.inputMode; pacing = saved.pacing
        highRefresh = saved.highRefresh; preferHEVC = saved.preferHEVC
        stats = saved.statistics; adaptiveQuality = saved.adaptiveQuality
        preferenceID = macID
    }
    private func persist<Value>(_ key: WritableKeyPath<MacPreferences, Value>, _ value: Value) {
        guard let preferenceID else { return }
        preferences.update(preferenceID) { $0[keyPath: key] = value }
    }
    @discardableResult
    func prepareWhileAuthenticating(_ pairing: PairingDetails) -> Bool {
        guard address.isEmpty, readCertificate(DesktopTrustKey.current(pairing)) != nil else { return false }
        prefetchedPairing = pairing
        configureEndpoint(pairing)
        refresh()
        return true
    }
    private func configureEndpoint(_ pairing: PairingDetails) {
        address = pairing.host.contains(":") ? "[\(pairing.host)]:47989" : "\(pairing.host):47989"
        certificateKey = DesktopTrustKey.current(pairing)
    }
    func open(pairingLink: String, savedPairingLink: String? = nil, automaticallyOpen: Bool = false,
              approvePairing: @escaping (DesktopPairRequest) -> Void) {
        if let prefetchedPairing, (try? PairingDetails.parse(pairingLink)) == prefetchedPairing {
            self.prefetchedPairing = nil
            self.approvePairing = approvePairing
            bindEngineCallbacks()
            restoringDesktop = automaticallyOpen
            if automaticallyOpen { openDesktop() }
            else if !hostReady { refresh() }
            return
        }
        guard address.isEmpty else { return }
        openRequested = automaticallyOpen
        restoringDesktop = automaticallyOpen
        do {
            let pairing = try PairingDetails.parse(pairingLink)
            configureEndpoint(pairing)
            if readCertificate(certificateKey) == nil {
                let legacy = readCertificate(DesktopTrustKey.legacy(pairing))
                let saved = savedPairingLink.flatMap { try? PairingDetails.parse($0) }
                let savedCertificate = saved.flatMap { original in
                    original.fingerprint == pairing.fingerprint && original.host != pairing.host
                        ? readCertificate(DesktopTrustKey.legacy(original)) : nil
                }
                if let certificate = legacy ?? savedCertificate {
                    try SecretStore.write(certificate, key: certificateKey)
                }
            }
            self.approvePairing = approvePairing
            bindEngineCallbacks()
            refresh()
        } catch { self.error = error.localizedDescription }
    }
    private func bindEngineCallbacks() {
        let engine = self.engine
        engine.pairingCode = { [weak self, weak engine] code in
            guard let self, let engine, self.engine === engine, !self.closed else { return }
            self.pin = code
            do { self.approvePairing?(try DesktopPairRequest(pin: code, token: engine.pairingToken)) }
            catch { self.receivePairingFailure(error.localizedDescription, token: engine.pairingToken) }
        }
        engine.paired = { [weak self, weak engine] certificate in
            guard let self, let engine, self.engine === engine, !self.closed else { return }
            self.stopDeadline()
            self.pin = nil; self.busy = false
            do {
                try SecretStore.write(certificate, key: self.certificateKey)
                self.replacingPairing = false
                self.refresh()
            }
            catch { self.openRequested = false; self.error = error.localizedDescription }
        }
        engine.failed = { [weak self, weak engine] message in
            guard let self, let engine, self.engine === engine, !self.closed else { return }
            self.resetPreparation(error: message)
        }
        engine.launchFailure = { [weak self, weak engine] message, pairingRejected in
            guard let self, let engine, self.engine === engine, !self.closed, self.presenting else { return }
            self.presenting = false
            self.hostReady = false
            self.apps = []
            if pairingRejected { self.needsRepair = true; self.paired = false }
            self.error = message
        }
    }
    func refresh() {
        guard !busy, !closed, !presenting, !needsRepair, !address.isEmpty else { return }
        discovering = true; busy = true; error = nil
        let id = armDeadline(discoveryTimeout, message: "Desktop didn’t respond. Check that Desktop is running on your Mac, then retry.")
        let engine = self.engine
        let certificate = replacingPairing ? nil : readCertificate(certificateKey)
        paired = certificate != nil
        engine.loadHost(address, certificate: certificate) { [weak self, weak engine] applications, error, failure in
            Task { @MainActor in
                guard let self, let engine, !self.closed, self.engine === engine, self.operationID == id else { return }
                if let error {
                    if failure == .pairingRejected { self.needsRepair = true; self.paired = false }
                    self.discoveryFailed(error, retryable: failure == .retryable)
                    return
                }
                self.stopDeadline(); self.discovering = false; self.busy = false
                self.discoveryRetryCount = 0
                #if DEBUG
                if self.address.hasPrefix("127.0.0.1:") { print("TRUNKLINE_REMOTE desktop_host_ready"); fflush(stdout) }
                #endif
                self.hostReady = true
                self.apps = (applications ?? []).compactMap { item in
                    guard let id = item["id"], let name = item["name"] else { return nil }
                    return Application(id: id, name: name)
                }
                if self.openRequested { self.openDesktop() }
            }
        }
    }

    func openDesktop(resetRecovery: Bool = false) {
        guard canOpenDesktop, !closed else { return }
        if resetRecovery { streamRetryCount = 0; recoveryBitrateKbps = nil }
        openRequested = true
        if busy { return }
        if !hostReady { refresh() }
        else if !paired { pair() }
        else if let desktop = apps.first(where: { $0.name == "Desktop" }) {
            openRequested = false; launch(desktop)
        } else { openRequested = false; error = "No Desktop is available. Restart desktop in the Mac app, then retry." }
    }
    func repairPairing() {
        guard needsRepair, !busy, !closed else { return }
        resetPreparation(error: nil)
        needsRepair = false
        replacingPairing = true
        openDesktop(resetRecovery: true)
    }
    func pair() {
        guard !busy, !closed, hostReady else { return }; busy = true; error = nil
        _ = armDeadline(pairingTimeout, message: "Desktop pairing timed out. Check the Mac connection, then retry.")
        engine.pair()
    }
    func receivePairingFailure(_ message: String, token: String?) {
        guard !closed, pin != nil, token == engine.pairingToken else { return }
        resetPreparation(error: message)
    }
    func cancelPreparation() { guard busy, !presenting else { return }; resetPreparation(error: nil) }
    private func resetPreparation(error: String?) {
        stopDeadline(); replaceEngine()
        discovering = false; discoveryRetryCount = 0
        restoringDesktop = false; pendingLaunch = nil
        streamRetryDelay = nil; streamRetryCount = 0; streamVisibleSince = nil
        recoveryBitrateKbps = nil
        busy = false; pin = nil; hostReady = false; openRequested = false; apps = []
        self.error = error
    }
    private func replaceEngine() {
        engine.cancel(); engine = engineFactory(); bindEngineCallbacks()
    }
    private func discoveryFailed(_ message: String, retryable: Bool) {
        stopDeadline()
        hostReady = false
        guard retryable, discoveryRetryCount < discoveryRetryDelays.count else {
            discovering = false; busy = false; openRequested = false
            restoringDesktop = false
            discoveryRetryCount = 0
            error = message
            return
        }
        let delay = discoveryRetryDelays[discoveryRetryCount]
        discoveryRetryCount += 1
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !self.closed else { return }
            self.busy = false
            self.refresh()
        }
    }
    @discardableResult private func armDeadline(_ duration: Duration, message: String) -> UUID {
        stopDeadline()
        let id = UUID(); operationID = id
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, self.operationID == id, !self.closed else { return }
            if self.discovering && self.openRequested {
                self.replaceEngine()
                self.discoveryFailed(message, retryable: true)
            } else {
                self.resetPreparation(error: message)
            }
        }
        return id
    }
    private func stopDeadline() { deadline?.cancel(); deadline = nil; operationID = nil }
    func forget() { guard !busy else { return }; SecretStore.delete(certificateKey); paired = false; apps = []; refresh() }
    func launch(_ application: Application) {
        guard paired, !busy else { return }
        guard TrunklineDesktopStreamAvailable() else {
            if restoringDesktop {
                pendingLaunch = application; busy = true
                armDeadline(.seconds(5), message: Self.occupiedMessage)
            } else { error = Self.occupiedMessage }
            return
        }
        restoringDesktop = false
        let geometry = DesktopStreamGeometry.streamSize(for: display, profile: profile, tablet: usesTabletDisplay)
        let recoveringVideo = adaptiveQuality && recoveryBitrateKbps != nil
        let profileKbps = profile.bitrate / 1000
        let bitrate = recoveringVideo ? min(recoveryBitrateKbps ?? profileKbps, profileKbps) : profileKbps
        let device = ProcessInfo.processInfo
        let constrained = device.isLowPowerModeEnabled || device.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let frameRate = StreamFrameRatePolicy.targetFramesPerSecond(for: profile,
            preStreamDisplayMaximum: UIScreen.main.maximumFramesPerSecond,
            highRefresh: highRefresh && streamRetryCount == 0, constrained: constrained,
            recovering: recoveringVideo && (bitrate < 4000 || streamRetryCount > 1))
        guard let config = engine.configuration(forApp: application.id, title: application.name,
            width: Int32(geometry.width), height: Int32(geometry.height), fps: Int32(frameRate), bitrate: Int32(bitrate),
            directTouch: inputMode.usesAbsolutePointer, framePacing: pacing.usesFramePacing, stats: stats) else {
            error = "Refresh your desktop connection before starting the desktop."; return
        }
        streamVisibleSince = nil
        // Offer HEVC only on the initial attempt. Every retry retains H.264 interoperability.
        if preferHEVC && streamRetryCount == 0 { TrunklineOfferHEVC(config) }
        stream = config; presenting = true
    }
    func streamBecameAvailable() {
        guard !closed, let application = pendingLaunch, TrunklineDesktopStreamAvailable() else { return }
        pendingLaunch = nil; stopDeadline(); busy = false
        launch(application)
    }
    func streamEnded() {
        guard presenting else { return }
        presenting = false
        error = "The desktop stream ended."
    }
    func streamDidShowFirstFrame() {
        if presenting, streamVisibleSince == nil { streamVisibleSince = ProcessInfo.processInfo.systemUptime }
    }
    func streamFailed(_ message: String, videoStalled: Bool = false, appliedKbps: Int? = nil) {
        guard presenting, !closed else { return }
        presenting = false
        if let streamVisibleSince, ProcessInfo.processInfo.systemUptime - streamVisibleSince >= 10 {
            streamRetryCount = 0
        }
        guard streamRetryCount < discoveryRetryDelays.count else {
            error = message
            return
        }
        if videoStalled, adaptiveQuality {
            let profileKbps = profile.bitrate / 1000
            let configured = min(recoveryBitrateKbps ?? profileKbps, profileKbps)
            let current = appliedKbps.flatMap { $0 > 0 ? min($0, configured) : nil } ?? configured
            recoveryBitrateKbps = max(1000, current / 2)
        }
        streamRetryDelay = discoveryRetryDelays[streamRetryCount]
        streamRetryCount += 1
        error = nil
        busy = true
    }
    func streamDismissed() {
        stream = nil
        guard let delay = streamRetryDelay, !closed else { return }
        streamRetryDelay = nil
        stopDeadline()
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !self.closed else { return }
            self.busy = false
            self.openRequested = true
            self.restoringDesktop = true
            self.refresh()
        }
    }
    func close() {
        closed = true; stopDeadline(); presenting = false; stream = nil; approvePairing = nil; engine.cancel()
        pendingLaunch = nil
        streamRetryDelay = nil; streamRetryCount = 0; streamVisibleSince = nil
        recoveryBitrateKbps = nil
        discovering = false; busy = false; pin = nil; hostReady = false; apps = []; openRequested = false
    }
}

struct ConnectionLoadingView: View {
    let message: String
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            ProgressView(message)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("connection-loading-progress")
            Button("Cancel", role: .cancel, action: cancel).trunklineActionStyle()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.workspaceBackground.ignoresSafeArea())
    }
}

struct DesktopView: View {
    @ObservedObject var model: ConnectionModel
    @StateObject private var desktop: DesktopSession
    @ObservedObject private var controls: ClientControls
    let windowSize: CGSize
    init(model: ConnectionModel, windowSize: CGSize = .zero) {
        self.windowSize = windowSize
        self.model = model; self.controls = model.controls
        _desktop = StateObject(wrappedValue: model.preparedDesktop ?? DesktopSession())
    }
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings = false
    @State private var diagnostics = false
    @State private var disconnect = false
    @Environment(\.displayScale) private var displayScale

    private func applyDisplay(_ snapshot: MacControlSnapshot?) {
        let selected = snapshot?.desktopDisplays?.selectedDisplay
        desktop.usesTabletDisplay = selected != nil && selected?.id == snapshot?.tabletDisplayID
        desktop.display = selected?.geometry ?? model.desktopDisplay
    }

    @ViewBuilder private var tabletDisplayControls: some View {
        if UIDevice.current.userInterfaceIdiom == .pad, controls.snapshot?.supportsTabletDesktop == true {
            if let size = TabletDesktop.fitting(points: windowSize, scale: displayScale) {
                let selection = controls.snapshot?.desktopDisplays
                let current = selection?.selectedDisplay
                let matches = current?.id == controls.snapshot?.tabletDisplayID && current.map(size.matches) == true
                if !matches {
                    Button {
                        controls.perform(.tabletDesktop(size))
                    } label: {
                        Label(controls.snapshot?.tabletDisplayID == nil ? "Create iPad display" : "Resize to this window",
                              systemImage: "ipad")
                    }
                    .disabled(controls.pending != nil || controls.isRefreshing || desktop.busy || selection?.activeID != nil || controls.awaitingTabletRefresh)
                }
                Text(matches
                     ? "iPad display · \(size.width) × \(size.height). Choose Local high for native resolution. Select a Mac display or disconnect to remove it."
                     : "Adds a separate \(size.width) × \(size.height) desktop for this session. Mac windows stay on their original screen until you move them.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("Enlarge this window to create an iPad display.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var showingOpening: Bool {
        model.wantsDesktopOpen && desktop.awaitingOpen && !desktop.presenting && desktop.error == nil && desktop.pin == nil
    }
    var body: some View {
        NavigationStack {
            List {
                TrunklineSection {
                    HStack(spacing: 12) {
                        Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(.secondary)
                            .frame(width: 36).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.name).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 5) {
                                Circle().fill(desktop.hostReady ? Color.green : Color.orange).frame(width: 5, height: 5)
                                Text(desktop.hostReady ? "Ready" : desktop.busy ? "Preparing" : desktop.error == nil ? "Not connected" : "Unavailable")
                                Text("·").foregroundStyle(.tertiary)
                                Text(model.isUsingAwayAccess ? "Away" : "Local Wi-Fi")
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        ZStack(alignment: .trailing) {
                            Text(model.roundTripMS.map { "\($0) ms" } ?? "")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                .opacity(desktop.busy ? 0 : 1)
                                .accessibilityHidden(desktop.busy)
                            Button("Cancel", role: .cancel, action: cancelOpening)
                                .buttonStyle(.borderless)
                                .opacity(desktop.busy ? 1 : 0)
                                .allowsHitTesting(desktop.busy)
                                .accessibilityHidden(!desktop.busy)
                        }.frame(width: 64, height: 44)
                    }.padding(.vertical, 4)
                    Button {
                        applyDisplay(controls.snapshot)
                        requestOpening()
                    } label: {
                        Label("Open desktop", systemImage: "arrow.up.right.square")
                            .trunklineActionLabel()
                            .padding(.trailing, 28)
                            .overlay(alignment: .trailing) {
                                ProgressView().controlSize(.small).tint(.white)
                                    .frame(width: 20)
                                    .opacity(desktop.busy ? 1 : 0)
                                    .accessibilityHidden(true)
                            }
                    }.trunklineActionStyle(prominent: true).disabled(!desktop.canOpenDesktop || controls.pending != nil || controls.awaitingTabletRefresh || controls.snapshot?.desktopDisplays?.switching == true)
                }
                if model.portable.enabled, let pin = desktop.pin {
                    TrunklineSection {
                        Text("Enter this PIN on the host in Sunshine. Pairing grants separate desktop and input access.")
                        Text(pin).font(.title.monospacedDigit())
                    }
                }
                if let error = desktop.error {
                    TrunklineSection {
                        Text(error).foregroundStyle(.orange)
                        if desktop.needsRepair {
                            Button("Pair again") { model.requestDesktop(); desktop.repairPairing() }
                        } else {
                            Button("Retry", action: requestOpening).disabled(desktop.busy)
                        }
                    }
                }
                if controls.snapshot?.desktopDisplays?.isAvailable == true {
                    TrunklineSection("Display") {
                        DesktopDisplayMenu(controls: controls)
                        tabletDisplayControls
                    }
                }
                TrunklineSection {
                    Picker("Input", selection: $desktop.inputMode) { ForEach(DesktopInputMode.allCases) { Text($0.title).tag($0) } }
                    if UIScreen.main.maximumFramesPerSecond > 60 {
                        Toggle("High refresh rate", isOn: $desktop.highRefresh)
                            .disabled(desktop.profile == .dataSaver)
                    }
                    Toggle("Prefer HEVC when supported", isOn: $desktop.preferHEVC)
                    Toggle("Adapt to network", isOn: $desktop.adaptiveQuality)
                    Picker("Quality limit", selection: $desktop.profile) { ForEach(StreamProfile.allCases) { Text($0.title).tag($0) } }
                    LabeledContent("Connection", value: model.isUsingAwayAccess ? "Direct · Away" : "Local Wi-Fi")
                } header: { Text("Stream") } footer: {
                    Text("Pinch to zoom. Use two fingers to pan when zoomed. Adaptive quality adjusts bandwidth up to your quality limit when the Mac supports it.")
                }
                TrunklineSection("Appearance") { AppearancePicker() }
            }
            .nativeWorkspaceStyle()
            .frame(maxWidth: 780).frame(maxWidth: .infinity)
            .background(Color.workspaceBackground)
            .navigationTitle("Desktop")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { MacSwitchMenu(model: model) }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Stream settings", systemImage: "slider.horizontal.3") { settings = true }
                        Button("Connection details", systemImage: "network") { diagnostics = true }
                        Button("Refresh", systemImage: "arrow.clockwise") { desktop.refresh() }
                        Button("Disconnect", systemImage: "power", role: .destructive) { disconnect = true }
                    } label: { Image(systemName: "ellipsis.circle") }.accessibilityLabel("Desktop options")
                }
            }
            .task {
                if let id = model.selectedMacID { desktop.configurePreferences(macID: id, store: model.preferences) }
                model.onDesktopError = { [weak desktop] message, token in desktop?.receivePairingFailure(message, token: token) }
                applyDisplay(controls.snapshot)
                desktop.open(pairingLink: model.sessionPairingLink.isEmpty ? model.pairingText : model.sessionPairingLink,
                             savedPairingLink: model.pairingText,
                             automaticallyOpen: model.wantsDesktopOpen) {
                    if !model.portable.enabled { model.send(.pairDesktop($0)) }
                }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    if !desktop.presenting && !model.portable.enabled { controls.refresh(automatically: true) }
                    do { try await Task.sleep(for: .seconds(5)) } catch { break }
                }
            }
            .onChange(of: controls.snapshot?.desktopDisplays) { _, _ in applyDisplay(controls.snapshot) }
            .onChange(of: controls.snapshot?.tabletDisplayID) { _, _ in applyDisplay(controls.snapshot) }
            .onChange(of: scenePhase) { _, phase in if phase == .active && !desktop.presenting && desktop.pin == nil { desktop.refresh() } }
            .onChange(of: model.phase) { _, phase in if phase != .connected { desktop.close() } }
            .onChange(of: model.wantsDesktopOpen) { _, wanted in
                if !wanted { desktop.cancelPreparation() }
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("TrunklineDesktopStopped"))) { _ in
                desktop.streamBecameAvailable()
            }
            .onChange(of: model.desktopDisplay) { _, _ in applyDisplay(controls.snapshot) }
            .confirmationDialog("Disconnect from your Mac?", isPresented: $disconnect, titleVisibility: .visible) {
                Button("Disconnect", role: .destructive) { model.disconnect() }
            }
            .sheet(isPresented: $diagnostics) {
                ConnectionDiagnosticsView(diagnostic: model.diagnostic, snapshot: controls.snapshot, timing: model.startupTiming,
                                          refresh: { controls.refresh() })
            }
            .sheet(isPresented: $settings) {
                NavigationStack {
                    Form {
                        TrunklineSection {
                            Picker("Motion", selection: $desktop.pacing) { ForEach(StreamPacingMode.allCases) { Text($0.title).tag($0) } }
                            Toggle("Statistics", isOn: $desktop.stats)
                        } header: { Text("Playback") } footer: { Text(desktop.inputMode.detail) }
                    }
                    .nativeWorkspaceStyle()
                    .navigationTitle("Stream settings")
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { settings = false } } }
                }.presentationDetents([.medium, .large])
            }
            .fullScreenCover(isPresented: $desktop.presenting, onDismiss: desktop.streamDismissed) {
                if let config = desktop.stream {
                    DesktopScreen(engine: desktop.engine, config: config, model: model, adaptive: desktop.adaptiveQuality, tablet: desktop.usesTabletDisplay,
                                  onStreamEnded: { desktop.streamEnded() },
                                  onRetryableFailure: { message, videoStalled in
                                      if model.phase == .connected, model.wantsDesktopOpen {
                                          let quality = controls.snapshot?.desktopQuality
                                          let applied = quality?.isAvailable == true ? quality?.applied : nil
                                          desktop.streamFailed(message, videoStalled: videoStalled, appliedKbps: applied)
                                      } else { desktop.streamEnded() }
                                  }, onFirstFrame: { desktop.streamDidShowFirstFrame() }) {
                        model.cancelDesktop()
                        desktop.presenting = false
                    }
                }
            }
        }
        .accessibilityHidden(showingOpening)
        .overlay {
            if showingOpening {
                ConnectionLoadingView(message: desktop.recoveringStream ? "Reconnecting desktop…" : "Opening your Mac desktop…",
                                      cancel: cancelOpening)
            }
        }
    }

    private func requestOpening() {
        model.requestDesktop()
        desktop.openDesktop(resetRecovery: true)
    }
    private func cancelOpening() {
        model.cancelDesktop()
        desktop.cancelPreparation()
    }
}

private struct DesktopSurface: UIViewControllerRepresentable {
    let engine: TrunklineStream
    let config: StreamConfiguration
    let close: () -> Void
    let firstFrame: () -> Void
    let retryableFailure: (String, Bool) -> Void
    @Binding var controller: UIViewController?
    func makeUIViewController(context: Context) -> UIViewController {
        engine.firstFrame = firstFrame
        engine.retryableFailure = retryableFailure
        let view = engine.streamController(withConfig: config, close: close) { [weak engine] name in
            guard let engine, let action = DesktopWorkspaceAction(rawValue: name) else { return }
            action.perform(on: engine)
        }
        DispatchQueue.main.async { controller = view }
        return view
    }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
    static func dismantleUIViewController(_ uiViewController: UIViewController, coordinator: ()) {
        uiViewController.willMove(toParent: nil)
    }
}

private struct DesktopScreen: View {
    let engine: TrunklineStream
    let config: StreamConfiguration
    @ObservedObject var model: ConnectionModel
    var adaptive = true
    var tablet = false
    var onStreamEnded: () -> Void = {}
    var onRetryableFailure: (String, Bool) -> Void = { _, _ in }
    var onFirstFrame: () -> Void = {}
    let close: () -> Void
    @StateObject private var quality = AdaptiveDesktopQuality()
    @SwiftUI.State private var healthVisible = false
    @SwiftUI.State private var showControls = false
    @SwiftUI.State private var showGestures = false
    @Environment(\.scenePhase) private var scenePhase
    @SwiftUI.State private var toolbarVisible = true
    @SwiftUI.State private var controller: UIViewController?
    @SwiftUI.State private var paste = false
    @SwiftUI.State private var text = ""
    @SwiftUI.State private var pendingMonitorID: String?
    @SwiftUI.State private var monitorSwitching = false
    @SwiftUI.State private var externalDisplay = false
    var body: some View {
        VStack(spacing: 0) {
            desktopSurface
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black)
                .allowsHitTesting(pendingMonitorID == nil && !monitorSwitching)
                .overlay(alignment: .topTrailing) {
                    if healthVisible {
                        TimelineView(.periodic(from: .now, by: 2)) { _ in
                            ConnectionHealthOverlay(health: connectionHealth).padding(12)
                        }.allowsHitTesting(false)
                    }
                }
                .overlay {
                    if pendingMonitorID != nil || monitorSwitching {
                        ProgressView("Switching display…").padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                }
            if toolbarVisible {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        leadingTools
                        tool("Mission Control", "rectangle.3.group") { DesktopWorkspaceAction.missionControl.perform(on: engine) }
                        workspaceMenu
                        Divider().frame(height: 24)
                        zoomTools
                        Divider().frame(height: 24)
                        trailingTools
                    }.fixedSize(horizontal: true, vertical: false)
                    HStack(spacing: 4) {
                        leadingTools
                        workspaceMenu
                        DesktopDisplayMenu(controls: model.controls, compact: true) { pendingMonitorID = $0 }
                        Menu {
                            zoomCommands
                            Divider()
                            shortcutCommands
                            Divider()
                            Button("Mac controls", systemImage: "slider.horizontal.3") { showControls = true }
                            Button("Hide toolbar", systemImage: "chevron.down") { toolbarVisible = false }
                        } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                            .accessibilityLabel("More desktop controls")
                    }
                }
                .frame(maxWidth: .infinity).padding(.horizontal, 8).padding(.vertical, 4)
                .background(.regularMaterial)
            } else if !tablet {
                Button { toolbarVisible = true } label: { Label("Controls", systemImage: "chevron.up").frame(minHeight: 44) }
                    .frame(maxWidth: .infinity).background(.regularMaterial)
            }
        }
        .background(.black)
        .ignoresSafeArea(.container, edges: tablet && !toolbarVisible ? .all : [])
        .overlay(alignment: .bottomTrailing) {
            if tablet && !toolbarVisible {
                Button { toolbarVisible = true } label: {
                    Image(systemName: "chevron.up").frame(width: 44, height: 44)
                        .background(.regularMaterial, in: Circle())
                }.padding(8).accessibilityLabel("Show desktop controls")
            }
        }
        .onAppear { if tablet { toolbarVisible = false } }
        #if DEBUG && targetEnvironment(simulator)
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("--ui-review"),
               ProcessInfo.processInfo.environment["TRUNKLINE_REVIEW_EXTERNAL"] == "1" { externalDisplay = true }
        }
        #endif
        .background {
            if #available(iOS 27.0, *) {
                ExternalDisplayPresentation(source: controller, enabled: externalDisplay && scenePhase == .active)
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $showControls) {
            ControlsView(controls: model.controls, files: model.files, dismissible: true)
                .presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                model.controls.refresh(automatically: true)
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
            }
        }
        .task(id: scenePhase) {
            guard adaptive, scenePhase == .active else { return }
            while !Task.isCancelled {
                if let sample = TrunklineDesktopNetworkSample(), let time = sample["time"], let loss = sample["loss"] {
                    quality.observe(controls: model.controls, ceiling: Int(config.bitRate),
                                    loss: loss.doubleValue, sampleTime: time.doubleValue, now: CACurrentMediaTime())
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onReceive(model.controls.$lastResult) { quality.receive($0) }
        .sheet(isPresented: $showGestures) { gestureHelp }
        .onChange(of: controller) { _, _ in updateDisplayGeometry(model.controls.snapshot) }
        .onReceive(model.controls.$snapshot) { snapshot in updateDisplayGeometry(snapshot) }
        .onReceive(model.controls.$error) { error in
            if error != nil { pendingMonitorID = nil }
        }
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $paste) {
            DesktopTextSheet(text: $text) {
                text = ""
                paste = false
            } send: {
                engine.sendText(text)
                text = ""
                paste = false
            }
        }
    }
    @ViewBuilder private var desktopSurface: some View {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--ui-review") {
            ExternalDisplayReviewSurface(controller: $controller)
        } else {
            measuredDesktopSurface
        }
        #else
        measuredDesktopSurface
        #endif
    }
    private var measuredDesktopSurface: some View {
        let record = model.firstDesktopFrameHandler()
        return DesktopSurface(engine: engine, config: config, close: onStreamEnded,
                              firstFrame: { record(); onFirstFrame() }, retryableFailure: onRetryableFailure,
                              controller: $controller)
    }
    private func updateDisplayGeometry(_ snapshot: MacControlSnapshot?) {
        let selection = snapshot?.desktopDisplays
        monitorSwitching = selection?.switching == true
        guard !monitorSwitching, let controller else { return }
        if let pending = pendingMonitorID {
            guard selection?.activeID == pending || selection?.error != nil else { return }
            pendingMonitorID = nil
        }
        let display = selection?.displays.first(where: { $0.id == selection?.activeID })?.geometry
            ?? selection?.selectedDisplay?.geometry ?? model.desktopDisplay
        engine.updateDisplay(in: controller, width: Int32(display.width), height: Int32(display.height))
    }
    private var connectionHealth: ConnectionHealth {
        let sample = TrunklineDesktopNetworkSample()
        return ConnectionHealth(now: ProcessInfo.processInfo.systemUptime,
            roundTripMS: model.roundTripMS, roundTripTime: model.roundTripTime,
            frameLoss: sample?["loss"]?.doubleValue, videoTime: sample?["time"]?.doubleValue,
            videoKbps: model.controls.snapshot?.desktopQuality?.applied ?? Int(config.bitRate), route: model.diagnostic.route)
    }
    private var leadingTools: some View {
        Group {
            tool("Close", "xmark", action: close)
            tool("Keyboard", "keyboard") { if let controller { engine.showKeyboard(in: controller) } }
        }
    }
    private var zoomTools: some View {
        Group {
            tool("Zoom out", "minus.magnifyingglass") { zoom(1 / 1.4) }
            tool("Fit", "arrow.down.right.and.arrow.up.left") { zoom(0) }
            tool("Zoom in", "plus.magnifyingglass") { zoom(1.4) }
        }
    }
    private var zoomCommands: some View {
        Group {
            Button("Zoom in", systemImage: "plus.magnifyingglass") { zoom(1.4) }
            Button("Zoom out", systemImage: "minus.magnifyingglass") { zoom(1 / 1.4) }
            Button("Fit desktop", systemImage: "arrow.down.right.and.arrow.up.left") { zoom(0) }
        }
    }
    private func zoom(_ factor: CGFloat) {
        guard let controller else { return }
        if factor == 0 { engine.resetZoom(in: controller) }
        else { engine.changeZoom(in: controller, factor: factor) }
    }
    private var workspaceMenu: some View {
        Menu {
            ForEach(DesktopWorkspaceAction.allCases) { action in
                Button(action.title, systemImage: action.symbol) { action.perform(on: engine) }
            }
            Divider()
            Toggle("Connection health", systemImage: "waveform.path.ecg", isOn: $healthVisible)
            Button("Gestures & displays", systemImage: "hand.draw") { showGestures = true }
            if #available(iOS 27.0, *), UIDevice.current.userInterfaceIdiom == .pad {
                Toggle("Use external display", systemImage: "display.2", isOn: $externalDisplay)
            }
        } label: { Image(systemName: "rectangle.stack").frame(width: 44, height: 44) }
            .accessibilityLabel("Spaces and windows")
    }
    private var gestureHelp: some View {
        NavigationStack {
            List {
                TrunklineSection("Touch the Mac") {
                    Label("In direct-touch mode, tap to click. Move one finger to drag.", systemImage: "hand.tap")
                    Label("Use Keyboard in the toolbar to type on your Mac.", systemImage: "keyboard")
                }
                TrunklineSection("Zoom and move the view") {
                    Label("Pinch to zoom. When zoomed in, pan with two fingers.", systemImage: "arrow.up.left.and.arrow.down.right")
                }
                TrunklineSection("Mac Spaces and windows") {
                    Label("Swipe left or right with three fingers to change Spaces.", systemImage: "arrow.left.arrow.right")
                    Label("Swipe up with three fingers for Mission Control. Swipe down for App windows.", systemImage: "rectangle.3.group")
                    Text("These actions use the Mac’s Control–Arrow keyboard shortcuts. You can also use the Spaces and windows menu.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                TrunklineSection("Hardware keyboards") {
                    Text("Type using your iPhone or iPad keyboard layout. Open Keyboard for dead-key or input-method composition.")
                    Text("Command-C, V, X, A, Z, S and F go to the Mac. Shift-Command-Z sends Redo. Globe and system shortcuts remain with iPadOS. Use the Shortcuts menu for combinations iPadOS reserves.")
                }
                TrunklineSection("Connection health") {
                    Text("Turn on Connection health in Spaces and windows. Mac RTT measures the round trip to your Mac, including Away access. Frame loss shows recent missing video frames. Video target is the encoder bitrate setting, not measured data usage. A dash means no recent measurement.")
                }
                TrunklineSection("Physical monitors") {
                    Label("Use Displays in the toolbar to switch between connected Mac monitors. Each display keeps its own proportions.", systemImage: "display.2")
                    Text("Spaces are virtual desktops on a monitor. Create or rearrange them in Mission Control.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if #available(iOS 27.0, *), UIDevice.current.userInterfaceIdiom == .pad {
                    TrunklineSection("iPad external display") {
                        Text("Connect a display, then turn on Use external display in Spaces and windows. The full Mac desktop appears there while your iPad keeps its preview and controls. Close the desktop or turn the option off to stop output.")
                    }
                }
            }.nativeWorkspaceStyle().font(.body)
                .navigationTitle("Desktop gestures")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showGestures = false } } }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
    }
    @ViewBuilder private var shortcutCommands: some View {
            if adaptive, let state = model.controls.snapshot?.desktopQuality {
                if state.failed { Text("Adaptive quality paused") }
                else if state.applied > 0 { Text("Video: \(state.applied / 1000) Mbps") }
            }
            Button("Send text…") { paste = true }
            Menu("Editing") {
                key("Copy", 0x43, 0x08); key("Paste", 0x56, 0x08); key("Cut", 0x58, 0x08)
                key("Undo", 0x5A, 0x08); key("Select all", 0x41, 0x08); key("Save", 0x53, 0x08)
            }
            Menu("Navigation") {
                key("Escape", 0x1B); key("Tab", 0x09)
                key("Home", 0x24); key("End", 0x23); key("Page up", 0x21); key("Page down", 0x22)
                key("Left", 0x25); key("Up", 0x26); key("Right", 0x27); key("Down", 0x28)
            }
            Menu("Function keys") { ForEach(1...12, id: \.self) { number in key("F\(number)", UInt16(0x6F + number)) } }
            Menu("System") {
                key("Switch app", 0x09, 0x08); key("Spotlight", 0x20, 0x08)
                key("Interrupt", 0x43, 0x02)
            }
    }
    private var trailingTools: some View {
        Group {
            Menu { shortcutCommands } label: { Image(systemName: "command").frame(width: 44, height: 44) }
                .accessibilityLabel("Shortcuts")
            DesktopDisplayMenu(controls: model.controls, compact: true) { pendingMonitorID = $0 }
            tool("Mac controls", "slider.horizontal.3") { showControls = true }
            tool("Hide toolbar", "chevron.down") { toolbarVisible = false }
        }
    }
    private func tool(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).frame(width: 44, height: 44) }.accessibilityLabel(title)
    }
    private func key(_ title: String, _ code: UInt16, _ modifiers: UInt8 = 0) -> some View {
        Button(title) { engine.sendKey(code, modifiers: modifiers) }
    }

}

/// Keep focus inside the presented hierarchy. The editor follows the remaining
/// container height when the keyboard, rotation or an iPad window resizes it.
private struct DesktopTextSheet: View {
    @Binding var text: String
    let cancel: () -> Void
    let send: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                Form {
                    TrunklineSection {
                        TextEditor(text: $text)
                            .focused($focused)
                            .font(.system(.body, design: .monospaced))
                            .frame(height: max(44, min(180, geometry.size.height - 120)))
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Text to send")
                        PasteButton(payloadType: String.self) { text = $0.joined(separator: "\n") }
                    } footer: {
                        Text("Review commands before sending. Newlines may execute them on your Mac.")
                    }
                }
                .nativeWorkspaceStyle()
            }
            .navigationTitle("Send text")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send", action: send).disabled(text.isEmpty || text.utf8.count > 65536)
                }
            }
            .defaultFocus($focused, true)
            .task { focused = true }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Exercises the production viewer chrome without creating a streaming controller.
struct DesktopExperienceReview: View {
    @ObservedObject var model: ConnectionModel
    private let engine = TrunklineStream()
    private let configuration = StreamConfiguration()
    var body: some View {
        DesktopScreen(engine: engine, config: configuration, model: model, close: {})
    }
}
#endif
