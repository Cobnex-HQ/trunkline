#if canImport(TrunklineCore)
import TrunklineCore
#endif
import XCTest
import Combine
import Network
import SwiftUI
import UIKit
import SwiftTerm
@testable import Trunkline

@MainActor
final class CompanionClientTests: XCTestCase {
    func testWrongDownloadFilenameTriggersCancellation() {
        let files = ClientFiles()
        files.configure(fileFeatures: ["cancellation"])
        files.download(.init(name: "report.txt", path: "folder/report.txt", isDirectory: false, size: 2))
        files.handle(.downloadStarted(id: UUID(), name: "other.txt", size: 2))
        XCTAssertNotNil(files.cancellation)
        files.reset()
    }

    func testInvalidPreviewDoesNotLeaveAClickableStaleScreen() {
        let viewer = PortableViewer()
        viewer.configure(["portableOnly","portableDesktopV1","portableClickV1"])
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 24)).jpegData(withCompressionQuality: 0.6) { _ in }
        viewer.waiting = true
        viewer.receive(jpeg)
        XCTAssertNotNil(viewer.image)
        viewer.waiting = true
        viewer.receive(Data())
        XCTAssertNil(viewer.image)
    }

    func testPortableViewerNegotiatesAndClearsFrames() throws {
        let viewer = PortableViewer()
        viewer.configure(["portableDesktopV1", "portableClickV1"])
        XCTAssertFalse(viewer.enabled, "Mac hosts retain the full workspace")
        viewer.configure(["portableOnly", "portableDesktopV1"])
        XCTAssertTrue(viewer.enabled)
        XCTAssertFalse(viewer.clicks)
        let jpeg = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 24)).jpegData(withCompressionQuality: 0.7) { _ in }
        viewer.receive(jpeg)
        XCTAssertNil(viewer.image)
        viewer.waiting = true
        viewer.receive(Data([1]))
        XCTAssertFalse(viewer.waiting)
        XCTAssertNil(viewer.image)
        viewer.waiting = true
        viewer.receive(jpeg)
        XCTAssertNotNil(viewer.image)
        viewer.configure(nil)
        XCTAssertFalse(viewer.enabled)
        XCTAssertNil(viewer.image)
    }

    func testClipboardSetupDoesNotEnableResumableRequestsOnLegacyHosts() {
        let client = ClientFiles()
        client.configure(fileFeatures: ["mutations", "cancellation"])
        client.configureClipboard(macID: "legacy-fixture", defaults: .standard)
        XCTAssertFalse(client.resumable.connected)
        client.reset()
    }

    func testDesktopPreferencesPersistPerMacWithoutOverwritingClipboard() {
        let suite = "desktop-preferences-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MacPreferencesStore(defaults: defaults)
        let desktop = DesktopSession()
        desktop.configurePreferences(macID: "first", store: store)
        desktop.profile = .detail; desktop.inputMode = .trackpad; desktop.adaptiveQuality = false
        store.update("first") { $0.clipboard = .fromMac }
        desktop.stats = true
        desktop.configurePreferences(macID: "second", store: store)
        XCTAssertEqual(desktop.profile, .responsive)
        XCTAssertEqual(desktop.inputMode, .directTouch)
        desktop.configurePreferences(macID: "first", store: store)
        XCTAssertEqual(desktop.profile, .detail)
        XCTAssertEqual(desktop.inputMode, .trackpad)
        XCTAssertFalse(desktop.adaptiveQuality)
        XCTAssertTrue(desktop.stats)
        XCTAssertEqual(store.load("first").clipboard, .fromMac)
    }
    func testTabletDesktopWaitsForFreshGeometry() throws {
        let controls = ClientControls()
        var messages: [WireMessage] = []
        controls.send = { messages.append($0) }
        let action = MacControlAction.tabletDesktop(.init(width: 2316, height: 1512))
        controls.perform(action)
        XCTAssertTrue(messages.isEmpty, "Older hosts must not receive a new action")
        var state = MacControlSnapshot(apps: [], windows: [], displays: [], volume: nil, muted: nil,
                                       accessibility: true, frontmostApp: "Finder")
        state.supportsTabletDesktop = true
        _ = controls.handle(.controls(state))
        controls.perform(action)
        let id = try XCTUnwrap(controls.pending)
        controls.refresh(automatically: true)
        XCTAssertEqual(messages.count, 1)
        _ = controls.handle(.controlResult(.init(id: id)))
        XCTAssertTrue(controls.awaitingTabletRefresh)
        guard case let .requestControls(_, refreshID, _, _) = messages.last else { return XCTFail("Missing refresh") }
        state.requestID = UUID()
        _ = controls.handle(.controls(state))
        XCTAssertTrue(controls.awaitingTabletRefresh)
        state.requestID = refreshID
        state.tabletDisplayID = "25"
        _ = controls.handle(.controls(state))
        XCTAssertFalse(controls.awaitingTabletRefresh)
        XCTAssertEqual(controls.snapshot?.tabletDisplayID, "25")
        controls.reset()
        XCTAssertNil(controls.snapshot)
    }

    func testDisplayPreferenceRestoresOnceAndOnlySavesAcknowledgedSelection() {
        let controls = ClientControls()
        var requests: [WireMessage] = [], saved: [String] = []
        controls.send = { requests.append($0) }
        controls.onDisplaySelection = { saved.append($0.persistentID ?? $0.id) }
        var preferences = MacPreferences(); preferences.displayID = "physical-monitor"
        var state = MacControlSnapshot(apps: [], windows: [], displays: [], volume: nil,
            muted: nil, accessibility: true, frontmostApp: "Finder")
        state.desktopDisplays = DesktopDisplaySelection(displays: [
            DesktopCaptureDisplay(id: "7", name: "Built-in", width: 3024, height: 1964),
            DesktopCaptureDisplay(id: "42", name: "External", width: 1920, height: 1080, persistentID: "physical-monitor")
        ], activeID: "7")
        _ = controls.handle(.controls(state))
        controls.restoreDisplay(from: preferences)
        XCTAssertTrue(saved.isEmpty)
        guard case let .control(request) = requests.last else { return XCTFail("Expected display restore") }
        XCTAssertEqual(request.action, .desktopDisplay("42"))
        _ = controls.handle(.controlResult(MacControlResult(id: request.id)))
        XCTAssertEqual(saved, ["physical-monitor"])
        let count = requests.count
        controls.restoreDisplay(from: preferences)
        XCTAssertEqual(requests.count, count, "Polling must not undo a later user selection")
        controls.reset()
    }

    func testAdaptiveQualityRequiresHostCapabilityAndStopsAfterRejectedUpdate() throws {
        let controls = ClientControls()
        let adaptive = AdaptiveDesktopQuality()
        var requests: [WireMessage] = []
        controls.send = { requests.append($0) }
        var state = MacControlSnapshot(apps: [], windows: [], displays: [], volume: nil,
            muted: nil, accessibility: true, frontmostApp: "Finder")
        _ = controls.handle(.controls(state))
        adaptive.observe(controls: controls, ceiling: 8000, loss: 0.1, sampleTime: 1, now: 1)
        adaptive.observe(controls: controls, ceiling: 8000, loss: 0.1, sampleTime: 3, now: 3)
        XCTAssertTrue(requests.isEmpty, "Older hosts must never receive the new command")
        state.desktopQuality = try JSONDecoder().decode(DesktopQualityState.self,
            from: Data(#"{"session":42,"maximum":8000,"requested":4000,"applied":4000,"failed":false}"#.utf8))
        _ = controls.handle(.controls(state))
        adaptive.observe(controls: controls, ceiling: 8000, loss: 0.1, sampleTime: 5, now: 5)
        adaptive.observe(controls: controls, ceiling: 8000, loss: 0.1, sampleTime: 7, now: 7)
        guard case let .control(request) = requests.last else { return XCTFail("Expected a quality request") }
        XCTAssertEqual(request.action, .desktopBitrate(session: 42, kbps: 2800))
        let rejected = MacControlResult(id: request.id, error: "Encoder changed")
        _ = controls.handle(.controlResult(rejected))
        adaptive.receive(rejected)
        let count = requests.count
        adaptive.observe(controls: controls, ceiling: 8000, loss: 0.1, sampleTime: 21, now: 21)
        adaptive.observe(controls: controls, ceiling: 8000, loss: 0.1, sampleTime: 23, now: 23)
        XCTAssertEqual(requests.count, count)
        controls.reset()
    }

    func testTwoMacConnectionsKeepIndependentStateWhenOneWindowBackgrounds() async throws {
        let readyA = expectation(description: "First Mac"), readyB = expectation(description: "Second Mac")
        let a = try TerminalCreationServer(ready: readyA, sessions: [])
        let b = try TerminalCreationServer(ready: readyB, sessions: [])
        defer { a.stop(); b.stop() }
        await fulfillment(of: [readyA, readyB], timeout: fixtureStartupTimeout)
        let suite = "multiwindow-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func model(_ server: TerminalCreationServer, fingerprint: String) throws -> ConnectionModel {
            let port = try XCTUnwrap(server.listener.port)
            let result = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
                SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
            })
            result.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: fingerprint).link
            result.passcode = "fixture-passcode"
            result.connect()
            return result
        }
        let first = try model(a, fingerprint: String(repeating: "a", count: 64))
        let second = try model(b, fingerprint: String(repeating: "b", count: 64))
        defer { first.disconnect(); second.disconnect() }
        try await terminalEventually { first.phase == .connected && second.phase == .connected }
        first.workspaceSection = .terminal
        second.workspaceSection = .files
        first.applicationDidEnterBackground()
        XCTAssertEqual(first.phase, .connected)
        XCTAssertEqual(second.phase, .connected)
        XCTAssertEqual(second.workspaceSection, .files)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled, "One window must not clear another connection’s awake request")
        second.disconnect()
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    func testClipboardTransferDoesNotInterruptFileListingAndKeepsMacPreferencesSeparate() {
        let suite = "clipboard-integration-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let files = ClientFiles()
        defer { files.reset() }
        var sent: [WireMessage] = []
        var copied = ""
        files.send = { sent.append($0) }
        files.clipboard.writeLocal = { copied = $0 }
        files.configureClipboard(macID: "first", defaults: defaults)
        files.list()
        files.clipboard.copyFromMac()
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(files.isLoading)
        _ = files.handle(.clipboard("Mac text"))
        XCTAssertEqual(copied, "Mac text")
        XCTAssertNotNil(files.clipboard.feedback)
        XCTAssertTrue(files.isLoading)
        files.setClipboardSyncMode(.fromMac)
        files.configureClipboard(macID: "second", defaults: defaults)
        XCTAssertEqual(files.clipboard.mode, .off)
        files.configureClipboard(macID: "first", defaults: defaults)
        XCTAssertEqual(files.clipboard.mode, .fromMac)
        files.reset()
        _ = files.handle(.clipboard("late text"))
        XCTAssertEqual(copied, "Mac text")
    }

    func testAwayFailureIsDeliveredOnceAndLateEventsAreIgnored() {
        let remote = RemoteConnection()
        var failures: [String] = []
        remote.onLost = { failures.append($0) }
        remote.receive(#"{"event":"native_error","details":{"error":"Mac unreachable"}}"#)
        remote.receive(#"{"event":"native_error","details":{"error":"Late worker exit"}}"#)
        remote.receive(#"{"event":"tunnel_lost"}"#)
        XCTAssertEqual(failures, ["Mac unreachable"], "Worker completion must not replace the useful connection error or fail twice")
    }

    func testCancelledAwayConnectionIgnoresLateFailure() {
        let remote = RemoteConnection()
        var failures: [String] = []
        remote.onLost = { failures.append($0) }
        remote.stop()
        remote.receive(#"{"event":"native_error","details":{"error":"Late worker exit"}}"#)
        XCTAssertTrue(failures.isEmpty)
    }

    func testCancelledAwayStartExitsBeforeOpeningTheWorker() async throws {
        let ticket = RemoteAccessTicket(config: .init(key: [1, 2, 3], expected: "12D3KooWfixture"),
                                        helper: "/ip4/203.0.113.1/udp/4001/quic-v1/p2p/12D3KooWfixture")
        let remote = RemoteConnection()
        let start = Task { try await remote.start(ticket) }
        start.cancel()
        do {
            try await start.value
            XCTFail("Cancelled Away startup must exit before opening a worker")
        } catch is CancellationError {
            // Cancelling before the task runs must take precedence over starting the tunnel.
        }
    }

    func testBackgroundDuringSavedUnlockDiscardsTheResultAndDoesNotPromptTwice() async throws {
        let suite = "resume-unlock-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = try PairingDetails(host: "127.0.0.1", port: 443, fingerprint: String(repeating: "c", count: 64))
        defaults.set(pairing.fingerprint, forKey: "resume-mac-id")
        var completion: CheckedContinuation<Data?, Never>?
        var unlocks = 0
        var connections = 0
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { pairing in
            connections += 1
            return SecureChannel(pairing: pairing)
        }, containsSavedSecret: { $0 == SavedMac.credentialKey(pairing.fingerprint) }, unlockSavedSecret: { _ in
            unlocks += 1
            return await withCheckedContinuation { completion = $0 }
        })
        defer { model.disconnect() }
        model.pairingText = pairing.link
        let activation = Task { await model.applicationDidBecomeActive() }
        try await terminalEventually { completion != nil }
        await model.applicationDidBecomeActive()
        XCTAssertEqual(unlocks, 1)
        model.applicationDidEnterBackground()
        completion?.resume(returning: Data("fixture-passcode".utf8))
        await activation.value
        XCTAssertEqual(connections, 0)
        XCTAssertEqual(model.phase, .setup)
        XCTAssertEqual(model.passcode, "")
        XCTAssertFalse(model.shouldShowReconnect, "A canceled saved unlock must return to the connection form")
        await model.applicationDidBecomeActive()
        XCTAssertEqual(unlocks, 1, "Cancelling an unlock must not create a prompt loop")
    }

    func testRelaunchUnlocksSavedMacOnceAndExplicitDisconnectCancelsRestoration() async throws {
        let ready = expectation(description: "Relaunch fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "relaunch-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "d", count: 64))
        var unlocks = 0
        func makeModel() -> ConnectionModel {
            ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
                SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
            }, containsSavedSecret: { $0 == SavedMac.credentialKey(pairing.fingerprint) }, unlockSavedSecret: { _ in
                unlocks += 1
                return Data("fixture-passcode".utf8)
            })
        }
        let original = makeModel()
        original.pairingText = pairing.link
        original.passcode = "fixture-passcode"
        original.connect()
        try await terminalEventually { original.phase == .connected }
        original.requestDesktop()
        original.applicationDidEnterBackground(keepConnectionBriefly: false)
        XCTAssertTrue(original.shouldShowReconnect)
        let relaunched = makeModel()
        defer { original.disconnect(); relaunched.disconnect() }
        XCTAssertTrue(relaunched.shouldShowReconnect, "Show loading before the saved unlock starts")
        await relaunched.applicationDidBecomeActive()
        try await terminalEventually { relaunched.phase == .connected }
        XCTAssertTrue(relaunched.wantsDesktopOpen)
        await relaunched.applicationDidBecomeActive()
        XCTAssertEqual(unlocks, 1)
        XCTAssertEqual(server.authentications, 2)
        relaunched.disconnect()
        let afterDisconnect = makeModel()
        defer { afterDisconnect.disconnect() }
        await afterDisconnect.applicationDidBecomeActive()
        XCTAssertEqual(afterDisconnect.phase, .setup)
        XCTAssertFalse(afterDisconnect.shouldShowReconnect)
        XCTAssertFalse(afterDisconnect.wantsDesktopOpen)
        XCTAssertEqual(unlocks, 1, "Explicit disconnect must not trigger another biometric prompt")
        XCTAssertFalse(defaults.dictionaryRepresentation().values.contains { ($0 as? String) == "fixture-passcode" })
    }

    func testSavedRelaunchShowsLoadingAfterUnlockWhileTheMacConnects() async throws {
        let suite = "resume-handshake-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "d", count: 64))
        defaults.set(pairing.fingerprint, forKey: "resume-mac-id")
        let model = ConnectionModel(defaults: defaults, containsSavedSecret: { $0 == SavedMac.credentialKey(pairing.fingerprint) },
                                    unlockSavedSecret: { _ in Data("fixture-passcode".utf8) })
        defer { model.disconnect() }
        model.pairingText = pairing.link

        XCTAssertTrue(model.shouldShowReconnect)
        await model.applicationDidBecomeActive()
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertTrue(model.shouldShowReconnect, "The login form must stay hidden after biometrics finish")
    }

    func testBriefAppSwitchReusesTheAuthenticatedTerminalConnection() async throws {
        let ready = expectation(description: "Live connection fixture")
        let terminal = TerminalSessionInfo(id: UUID(), title: "Existing job", kind: .shell, isRunning: true)
        let server = try TerminalCreationServer(ready: ready, sessions: [terminal])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let suite = "short-resume-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let port = try XCTUnwrap(server.listener.port)
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "e", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.sessions.count == 1 }
        model.workspaceSection = .terminal
        model.selectedTerminalID = terminal.id
        model.applicationDidEnterBackground()
        XCTAssertEqual(model.phase, .connected, "Keep the existing session during a brief app switch")
        model.networkChanged(available: false)
        XCTAssertEqual(model.phase, .connected, "Defer a transient offline path while the terminal is in the background")
        model.networkChanged(available: true)
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        await model.applicationDidBecomeActive()
        XCTAssertEqual(model.phase, .connected, "Returning should not show a reconnect screen")
        XCTAssertEqual(model.selectedTerminalID, terminal.id)
        XCTAssertEqual(server.authentications, 1)
        XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
    }

    func testBackgroundReturnRestoresAuthenticatedTerminalWithoutTypingPasscode() async throws {
        let ready = expectation(description: "Resume fixture")
        let session = TerminalSessionInfo(id: UUID(), title: "Existing job", kind: .shell, isRunning: true)
        let server = try TerminalCreationServer(ready: ready, sessions: [session])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "resume-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, backgroundConnectionGrace: .milliseconds(80),
                                    terminalBackgroundConnectionGrace: .milliseconds(80),
                                    deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        }, resolveLocalMac: { _ in
            // A previously authenticated, reachable Mac may drop a resume handshake
            // while Bonjour is still searching. That search must not block the retry.
            try? await Task.sleep(for: .seconds(5))
            return nil
        }, loadAwayTicket: { _ in nil })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "e", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.sessions.count == 1 }
        XCTAssertEqual(model.passcode, "")
        model.selectedTerminalID = session.id
        model.workspaceSection = .terminal
        model.applicationDidEnterBackground()
        try await terminalEventually { model.phase == .setup }
        XCTAssertTrue(model.shouldShowReconnect, "Terminal resume must hide the login form before foreground work runs")
        server.dropAuthentications = 1
        await model.applicationDidBecomeActive()
        try await terminalEventually { model.phase == .connected && model.hasLoadedTerminals }
        XCTAssertEqual(server.authentications, 3)
        XCTAssertEqual(model.selectedTerminalID, session.id)
        XCTAssertEqual(model.workspaceSection, .terminal)
        XCTAssertEqual(server.authenticationPasscodes, ["fixture-passcode", "fixture-passcode", "fixture-passcode"])
        XCTAssertEqual(server.creations, 0, "Resume must not start another terminal")
        model.applicationDidEnterBackground()
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "f", count: 64)).link
        await model.applicationDidBecomeActive()
        XCTAssertEqual(model.phase, .setup, "A previous Mac's session must not authenticate a different pairing")
        XCTAssertEqual(model.passcode, "")
        XCTAssertEqual(server.authentications, 3)
        model.disconnect()
        await model.applicationDidBecomeActive()
        XCTAssertEqual(model.phase, .setup, "An explicit disconnect must stay disconnected")
        XCTAssertEqual(server.authentications, 3)
    }

    func testReturningToATerminalStartsAFreshHeartbeat() async throws {
        let ready = expectation(description: "Heartbeat fixture")
        let terminal = TerminalSessionInfo(id: UUID(), title: "Existing job", kind: .shell, isRunning: true)
        let server = try TerminalCreationServer(ready: ready, sessions: [terminal])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "terminal-heartbeat-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, heartbeatInterval: 0.05, heartbeatTimeout: 0.25,
            backgroundConnectionGrace: .milliseconds(80), terminalBackgroundConnectionGrace: .seconds(1),
            deviceIdentity: { _ in DeviceClaim(name: "Fixture") }, makeChannel: { _ in
                SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
            }, resolveLocalMac: { _ in nil }, loadAwayTicket: { _ in nil })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "a", count: 64)).link
        model.passcode = "fixture"
        model.connect()
        try await terminalEventually { model.sessions.count == 1 && model.roundTripTime != nil }
        model.workspaceSection = .terminal
        model.selectedTerminalID = terminal.id
        server.suppressPongsUntilNextAuthentication = true
        let initialPings = server.pings
        try await terminalEventually { server.pings > initialPings }
        model.applicationDidEnterBackground()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.phase, .connected)
        server.suppressPongsUntilNextAuthentication = false
        let returnedAt = ProcessInfo.processInfo.systemUptime
        await model.applicationDidBecomeActive()
        try await terminalEventually { (model.roundTripTime ?? 0) >= returnedAt }
        XCTAssertEqual(model.phase, .connected)
        XCTAssertEqual(model.selectedTerminalID, terminal.id)
        XCTAssertEqual(server.authentications, 1)
    }

    func testAppSwitchDuringInitialConnectResumesTheAttempt() async throws {
        let ready = expectation(description: "Initial connection fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "resume-initial-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "e", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        model.applicationDidEnterBackground()
        await model.applicationDidBecomeActive()
        try await terminalEventually { model.phase == .connected }
        XCTAssertEqual(server.authenticationPasscodes, ["fixture-passcode"])
        XCTAssertTrue(model.passcode.isEmpty)
    }

    func testInitialConnectionKeepsRetryingAfterTheFastAttempts() async throws {
        let ready = expectation(description: "Retry limit fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        server.dropAuthentications = 4
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "retry-limit-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        }, resolveLocalMac: { _ in nil }, loadAwayTicket: { _ in nil })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "c", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually(timeout: 15) { model.phase == .connected }
        XCTAssertEqual(server.authenticationPasscodes, Array(repeating: "fixture-passcode", count: 5))
    }

    func testReconnectDeadlineSurvivesPathChangesAndLeavesAManualRetry() async throws {
        let ready = expectation(description: "Reconnect fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "bounded-reconnect-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "a", count: 64))
        var reachable = false
        var attempts = 0
        let model = ConnectionModel(defaults: defaults, recoveryTimeout: .milliseconds(300),
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
                attempts += 1
                return SecureChannel(connection: NWConnection(host: "127.0.0.1", port: reachable ? port : 1, using: .tcp))
            }, containsSavedSecret: { $0 == SavedMac.credentialKey(pairing.fingerprint) },
            unlockSavedSecret: { _ in Data("fixture-passcode".utf8) })
        defer { model.disconnect() }
        model.pairingText = pairing.link
        model.networkChanged(available: true)
        await model.unlockSaved()
        for _ in 0..<7 {
            try await Task.sleep(for: .milliseconds(90))
            model.networkChanged(available: true)
        }
        XCTAssertEqual(model.phase, .setup)
        XCTAssertFalse(model.shouldShowReconnect)
        XCTAssertTrue(model.canRetryConnection)
        XCTAssertNotNil(model.error)
        let attemptsAtPause = attempts
        await model.applicationDidBecomeActive()
        XCTAssertEqual(attempts, attemptsAtPause)
        reachable = true
        model.connect()
        try await terminalEventually { model.phase == .connected }
        XCTAssertEqual(server.authenticationPasscodes, ["fixture-passcode"])
    }

    func testNetworkRecoverySkipsTheReconnectBackoff() async throws {
        let ready = expectation(description: "Network recovery fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        server.dropAuthentications = 4
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "network-recovery-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        }, resolveLocalMac: { _ in nil }, loadAwayTicket: { _ in nil })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "a", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually(timeout: 8) { server.authentications == 4 && model.diagnostic.failure != nil }
        model.networkChanged(available: false)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.connectionStatus, "Waiting for a network connection…")
        XCTAssertNil(model.error)
        model.networkChanged(available: true)
        try await terminalEventually { model.phase == .connected }
        XCTAssertEqual(server.authenticationPasscodes, Array(repeating: "fixture-passcode", count: 5))
    }

    func testChangedWiFiRestartsAnAttemptWithoutWaitingForTimeout() async throws {
        let ready = expectation(description: "New network fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "wifi-change-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var channelCount = 0
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            channelCount += 1
            return SecureChannel(connection: NWConnection(host: "127.0.0.1", port: channelCount == 1 ? 1 : port, using: .tcp))
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "192.0.2.1", port: port.rawValue, fingerprint: String(repeating: "b", count: 64)).link
        model.networkChanged(available: true)
        model.passcode = "fixture-passcode"
        model.connect()
        model.networkChanged(available: true)
        try await terminalEventually { model.phase == .connected }
        XCTAssertEqual(channelCount, 2)
        XCTAssertEqual(server.authenticationPasscodes, ["fixture-passcode"])
    }

    func testNetworkHandoffReclaimsTheMacOnTheFirstAuthentication() async throws {
        let ready = expectation(description: "Handoff fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        server.keepAdmissionAfterDisconnect = true
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "handoff-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let device = DeviceClaim(name: "Fixture device")
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in device }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "b", count: 64)).link
        model.networkChanged(available: true)
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected }
        model.networkChanged(available: false)
        model.networkChanged(available: true)
        try await terminalEventually { model.phase == .connected }
        XCTAssertEqual(server.authenticationPasscodes, ["fixture-passcode", "fixture-passcode"])
    }

    func testRouteUpdateKeepsAResponsiveDesktopConnection() async throws {
        let ready = expectation(description: "Healthy route fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "healthy-route-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture") },
            makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "b", count: 64)).link
        model.networkChanged(available: true)
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected && model.roundTripMS != nil }
        model.requestDesktop()
        let previousPings = server.pings
        model.networkChanged(available: true)
        XCTAssertEqual(model.phase, .connected)
        try await terminalEventually { server.pings > previousPings }
        XCTAssertTrue(model.wantsDesktopOpen)
        XCTAssertEqual(server.authentications, 1)
    }

    func testAwayBusyDoesNotDiscardTheLocalReconnect() async throws {
        let ready = expectation(description: "Local recovery fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "away-busy-local-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ticket = RemoteAccessTicket(config: .init(key: [1, 2, 3], expected: "12D3KooWfixture"),
                                        helper: "/ip4/203.0.113.1/udp/4001/quic-v1/p2p/12D3KooWfixture")
        var localAvailable = true
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture") }, makeChannel: { _ in
            let channel = SecureChannel(connection: NWConnection(host: "127.0.0.1", port: localAvailable ? port : 1, using: .tcp))
            if !localAvailable {
                Task { @MainActor in channel.close("Local connection refused", diagnostic: .notListening) }
            }
            return channel
        }, resolveLocalMac: { _ in nil }, loadAwayTicket: { _ in ticket }, startAwayTunnel: { _, _ in
            throw RemoteConnection.StartFailure.inUse
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "b", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected }
        model.requestDesktop()
        localAvailable = false
        server.rejectSession(cause: .interrupted)
        try await terminalEventually { model.diagnostic.failure == .notListening }
        XCTAssertTrue(model.shouldShowReconnect)
        localAvailable = true
        try await terminalEventually { model.phase == .connected }
        XCTAssertTrue(model.wantsDesktopOpen)
        XCTAssertEqual(server.authentications, 2)
    }

    func testHostReportedInterruptionRestoresOpenDesktopWithoutSigningOut() async throws {
        let ready = expectation(description: "Interruption fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "desktop-interruption-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "b", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected }
        model.requestDesktop()
        server.rejectSession(cause: .interrupted)
        try await terminalEventually { model.phase != .connected }
        XCTAssertTrue(model.shouldShowReconnect)
        XCTAssertTrue(model.wantsDesktopOpen)
        try await terminalEventually { model.phase == .connected }
        XCTAssertTrue(model.wantsDesktopOpen)
        XCTAssertEqual(server.authenticationPasscodes, ["fixture-passcode", "fixture-passcode"])

        server.rejectSession(message: "Session expired. Connect again.")
        try await terminalEventually { model.phase != .connected }
        XCTAssertTrue(model.shouldShowReconnect, "A legacy host expiry must still renew the connection")
        try await terminalEventually { model.phase == .connected }
        XCTAssertTrue(model.wantsDesktopOpen)

        server.rejectSession(cause: .sessionExpired)
        try await terminalEventually { model.phase != .connected }
        XCTAssertTrue(model.shouldShowReconnect)
        try await terminalEventually { model.phase == .connected }
        XCTAssertTrue(model.wantsDesktopOpen)

        server.rejectSession(cause: .deviceRevoked)
        try await terminalEventually { model.phase == .setup }
        XCTAssertFalse(model.canRetryConnection)
        XCTAssertFalse(model.wantsDesktopOpen)
    }

    func testBackgroundReturnHonoursAnotherDeviceUsingTheMac() async throws {
        let ready = expectation(description: "Busy resume fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "resume-busy-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "b", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected }
        model.applicationDidEnterBackground(keepConnectionBriefly: false)
        server.rejection = "This Mac is in use on another device."
        await model.applicationDidBecomeActive()
        try await terminalEventually { model.error != nil }
        XCTAssertEqual(model.error, server.rejection)
        XCTAssertEqual(model.phase, .setup)
        await model.applicationDidBecomeActive()
        XCTAssertEqual(server.authentications, 2, "A rejected resume must not keep retrying")
    }

    func testPreviouslyConnectedDeviceWaitsForTheMacToReleaseItsSlot() async throws {
        let ready = expectation(description: "Busy Mac fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "retry-busy-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "b", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected }
        model.applicationDidEnterBackground(keepConnectionBriefly: false)
        server.rejection = "Mac in use"
        server.rejectionCause = .hostBusy
        await model.applicationDidBecomeActive()
        try await terminalEventually { model.diagnostic.failure == .hostBusy }
        XCTAssertNil(model.error)
        server.rejection = nil
        try await terminalEventually { model.phase == .connected }
        XCTAssertEqual(server.authenticationPasscodes, Array(repeating: "fixture-passcode", count: 3))
    }

    func testTerminalTypingKeepsTheLiveViewportStillBeforeTheEchoArrives() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 317),
            font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        let recorder = TerminalInputRecorder()
        terminal.terminalDelegate = recorder
        terminal.layoutIfNeeded()
        terminal.feed(text: String(repeating: "history\r\n", count: 100))
        try await terminalEventually { terminal.contentSize.height > 600 }
        terminal.jumpToLatest()
        let offset = terminal.contentOffset.y
        for character in "fast typing" {
            terminal.insertText(String(character))
            XCTAssertEqual(terminal.contentOffset.y, offset, accuracy: 0.1)
            terminal.feed(text: String(character))
        }
        XCTAssertEqual(recorder.bytes, Array("fast typing".utf8))
    }

    func testEndingSessionWaitsForMacConfirmationAndDeduplicatesRequests() async throws {
        let ready = expectation(description: "Terminal close fixture")
        let session = TerminalSessionInfo(id: UUID(), title: "Running", kind: .shell, isRunning: true)
        let server = try TerminalCreationServer(ready: ready, sessions: [session])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "terminal-close-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "a", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.sessions.count == 1 }
        model.selectedTerminalID = session.id
        model.closeTerminal(session.id)
        model.closeTerminal(session.id)
        try await terminalEventually { server.closures == 1 }
        XCTAssertEqual(model.selectedTerminalID, session.id)
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertTrue(model.isEndingTerminal(session.id))
        server.publish([])
        try await terminalEventually { model.sessions.isEmpty }
        XCTAssertNil(model.selectedTerminalID)
        XCTAssertFalse(model.isEndingTerminal(session.id))
    }

    func testUnconfirmedCloseKeepsSessionVisibleAndAllowsRetry() async throws {
        let model = ConnectionModel(terminalCloseTimeout: 0.1)
        let id = UUID()
        model.phase = .connected
        model.receiveTerminalSessions([TerminalSessionInfo(id: id, title: "No response", kind: .shell, isRunning: true)])
        model.selectedTerminalID = id
        model.closeTerminal(id)
        try await terminalEventually { model.error != nil }
        XCTAssertEqual(model.selectedTerminalID, id)
        XCTAssertEqual(model.sessions.count, 1)
        XCTAssertFalse(model.isEndingTerminal(id))
        model.closeTerminal(id)
        XCTAssertTrue(model.isEndingTerminal(id))
        model.disconnect()
        XCTAssertFalse(model.isEndingTerminal(id))
    }

    func testUIKitSessionListGroupsLiveAndEndedSessionsAndOpensCorrectID() async throws {
        let controller = TerminalSessionsController()
        controller.loadViewIfNeeded()
        let ended = TerminalSessionInfo(id: UUID(), title: "Old log", kind: .shell, isRunning: false)
        let running = TerminalSessionInfo(id: UUID(), title: "Build", kind: .shell, isRunning: true)
        let stopping = TerminalSessionInfo(id: UUID(), title: "Stopping", kind: .claude, isRunning: true, isStopping: true)
        var opened: UUID?
        controller.onOpen = { opened = $0 }
        controller.update(sessions: [ended, running, stopping], pending: [], loaded: true)
        try await terminalEventually { controller.tableView.numberOfSections == 2 && controller.tableView.numberOfRows(inSection: 0) == 2 }
        XCTAssertEqual(controller.tableView.numberOfRows(inSection: 1), 1)
        controller.tableView(controller.tableView, didSelectRowAt: IndexPath(row: 0, section: 0))
        XCTAssertEqual(opened, running.id)
        controller.tableView(controller.tableView, didSelectRowAt: IndexPath(row: 0, section: 1))
        XCTAssertEqual(opened, ended.id)
        XCTAssertNil(controller.tableView(controller.tableView, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 1, section: 0)), "A stopping session must not offer another kill action")
    }

    func testHardwareTerminalFunctionKeysAndModifiedArrows() {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 400), font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        for (usage, flags) in [(UIKeyboardHIDUsage.keyboardF10, UIKeyModifierFlags()), (.keyboardF12, []), (.keyboardUpArrow, [.control, .shift])] {
            let key = TerminalFixtureKey(); key.usage = usage; key.flags = flags
            let press = TerminalFixturePress(); press.fixtureKey = key
            terminal.pressesBegan([press], with: nil)
            terminal.pressesEnded([press], with: nil)
        }
        XCTAssertEqual(Array(output.bytes), Array("\u{1b}[21~\u{1b}[24~\u{1b}[1;6A".utf8))
    }
    func testCancelledHardwareTerminalPressStopsRepeating() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 400), font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        let key = TerminalFixtureKey(); key.usage = .keyboardDownArrow
        let press = TerminalFixturePress(); press.fixtureKey = key
        terminal.pressesBegan([press], with: nil)
        terminal.pressesCancelled([press], with: nil)
        let count = output.bytes.count
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(output.bytes.count, count)
    }

    func testHeldHardwareBackspaceRepeatsUntilRelease() async throws {
        let terminal = SessionTerminalView(frame: .zero, font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        terminal.insertText("abcdef")
        output.bytes.removeAll()
        let key = TerminalFixtureKey(); key.usage = .keyboardDeleteOrBackspace
        let press = TerminalFixturePress(); press.fixtureKey = key
        terminal.pressesBegan([press], with: nil)
        XCTAssertEqual(output.bytes, [127])
        try await terminalEventually { output.bytes.count >= 3 }
        terminal.pressesEnded([press], with: nil)
        let stopped = output.bytes
        XCTAssertTrue(stopped.allSatisfy { $0 == 127 })
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(output.bytes, stopped)
    }

    func testSoftwareBackspaceRemainsAvailableWithAnEmptyLocalBuffer() {
        let terminal = SessionTerminalView(frame: .zero, font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        terminal.feed(text: "mac% editing a remote line")
        XCTAssertTrue(terminal.hasText)
        terminal.deleteBackward()
        XCTAssertTrue(terminal.hasText)
        terminal.deleteBackward()
        XCTAssertEqual(output.bytes, [127, 127])
    }

    func testTerminalShortcutReturnResetsTheKeyboardBuffer() throws {
        let terminal = SessionTerminalView(frame: .zero, font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        terminal.returnByteSequence = [13, 10]
        terminal.insertText("command")
        let input = TerminalShortcutInput()
        input.terminal = terminal
        input.send(.enter)
        let range = try XCTUnwrap(terminal.textRange(from: terminal.beginningOfDocument, to: terminal.endOfDocument))
        XCTAssertEqual(terminal.text(in: range), "")
        XCTAssertEqual(output.bytes, Array("command".utf8) + [13, 10])
    }

    func testHardwarePageKeysScrollTheVisibleHistoryAndReachFullScreenApps() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300), font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        terminal.layoutIfNeeded()
        terminal.feed(text: String(repeating: "history\r\n", count: 140))
        try await terminalEventually { terminal.contentSize.height > 600 }
        terminal.jumpToLatest()
        let bottom = terminal.contentOffset.y
        func press(_ usage: UIKeyboardHIDUsage) {
            let key = TerminalFixtureKey(); key.usage = usage
            let press = TerminalFixturePress(); press.fixtureKey = key
            terminal.pressesBegan([press], with: nil)
            terminal.pressesEnded([press], with: nil)
        }
        press(.keyboardPageUp)
        XCTAssertLessThan(terminal.contentOffset.y, bottom)
        press(.keyboardPageDown)
        XCTAssertEqual(terminal.contentOffset.y, bottom, accuracy: 1)
        XCTAssertTrue(output.bytes.isEmpty)
        terminal.feed(text: "\u{1b}[?1049h")
        press(.keyboardPageUp)
        press(.keyboardPageDown)
        XCTAssertEqual(output.bytes, EscapeSequences.cmdPageUp + EscapeSequences.cmdPageDown)
    }

    func testHardwareTerminalControlUsesLayoutAndUnicodeStaysIntact() {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 400), font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        let key = TerminalFixtureKey(); key.usage = .keyboardQ; key.flags = .control; key.text = "a"
        let press = TerminalFixturePress(); press.fixtureKey = key
        terminal.pressesBegan([press], with: nil)
        terminal.pressesEnded([press], with: nil)
        terminal.insertText("é界")
        XCTAssertEqual(output.bytes, [1] + Array("é界".utf8))
    }
    func testReleasingModifierDoesNotStopRepeatingTerminalArrow() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 400), font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        let arrow = TerminalFixtureKey(); arrow.usage = .keyboardDownArrow
        let held = TerminalFixturePress(); held.fixtureKey = arrow
        terminal.pressesBegan([held], with: nil)
        let modifier = TerminalFixtureKey(); modifier.usage = .keyboardLeftShift
        let released = TerminalFixturePress(); released.fixtureKey = modifier
        terminal.pressesEnded([released], with: nil)
        let count = output.bytes.count
        try await Task.sleep(for: .milliseconds(550))
        terminal.pressesCancelled([held], with: nil)
        XCTAssertGreaterThan(output.bytes.count, count)
    }

    func testTerminalSelectionSurvivesOutputWhenApplicationDoesNotRequestMouse() {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 400), font: nil)
        terminal.feed(text: "Choose an option\r\n1. Continue\r\n2. Cancel\r\n")
        terminal.selectAll()
        XCTAssertTrue(terminal.selectionActive)
        terminal.feed(text: "Status updated\r\n")
        XCTAssertTrue(terminal.selectionActive, "Incoming output must not erase the user's text selection")
        XCTAssertTrue(terminal.getSelection()?.contains("Continue") == true)
    }

    func testDisablingTerminalMouseReportingRestoresNativeGestureOwnership() {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 400), font: nil)
        func extraPans() -> Int {
            (terminal.gestureRecognizers ?? []).filter { $0 is UIPanGestureRecognizer && $0 !== terminal.panGestureRecognizer }.count
        }
        let original = extraPans()
        terminal.feed(text: "\u{1b}[?1002h\u{1b}[?1006h")
        XCTAssertGreaterThan(extraPans(), original)
        terminal.allowMouseReporting = false
        XCTAssertEqual(extraPans(), original, "Disabled mouse reporting must release gestures back to scrolling and selection")
        terminal.allowMouseReporting = true
        XCTAssertGreaterThan(extraPans(), original, "Re-enabling mouse reporting must restore app interaction")
        terminal.feed(text: "\u{1b}[?1002l")
        XCTAssertEqual(extraPans(), original)
    }

    func testTerminalMenuKeysAreVisibleAndSendNavigationWithoutKeyboard() throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 400), font: nil)
        let recorder = TerminalInputRecorder()
        terminal.terminalDelegate = recorder
        let accessory = try XCTUnwrap(terminal.inputAccessoryView)
        let scroll = try XCTUnwrap(accessory.subviews.compactMap { $0 as? UIScrollView }.first)
        accessory.frame = CGRect(x: 0, y: 0, width: 320, height: 52)
        accessory.setNeedsLayout()
        accessory.layoutIfNeeded()
        for (label, expected) in [("Up arrow", [UInt8(27), 91, 65]), ("Down arrow", [27, 91, 66]), ("Enter", [13])] {
            let button = try XCTUnwrap(scroll.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityLabel == label })
            XCTAssertTrue(scroll.bounds.contains(button.frame), "\(label) must be fully visible without scrolling")
            recorder.bytes = []
            button.sendActions(for: .touchUpInside)
            XCTAssertEqual(recorder.bytes, expected)
            XCTAssertFalse(terminal.isFirstResponder, "Menu controls must also work with the keyboard hidden")
        }
    }

    func testRecordedClaudeStartupRedrawAndMenuInputAcrossRotation() throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 400), font: nil)
        let recorder = TerminalInputRecorder()
        terminal.terminalDelegate = recorder
        let input = TerminalShortcutInput()
        input.terminal = terminal
        func resize(columns: Int, rows: Int) {
            terminal.resize(cols: columns, rows: rows)
            terminal.frame = terminal.getOptimalFrameSize()
            terminal.setNeedsLayout()
            terminal.layoutIfNeeded()
        }
        func replay(_ name: String) throws {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "bin", subdirectory: "ClaudeStartup"))
            let bytes = Array(try Data(contentsOf: url))
            // Network delivery may split escape sequences at any byte.
            for start in stride(from: 0, to: bytes.count, by: 7) {
                terminal.feed(byteArray: bytes[start..<min(start + 7, bytes.count)])
            }
        }
        func screen() -> String {
            // Cursor-positioning escape sequences leave empty cells rather than
            // literal spaces. Normalize those cells as the renderer displays them.
            String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
                .replacingOccurrences(of: "\0", with: " ")
        }
        resize(columns: 46, rows: 24)
        try replay("initial")
        XCTAssertTrue(screen().contains("Choose the text style"), "Startup screen: \(screen())")
        recorder.bytes = []
        input.send(.down)
        XCTAssertEqual(recorder.bytes, [27, 91, 66])
        try replay("down")
        XCTAssertTrue(screen().split(separator: "\n").contains { $0.contains("❯") && $0.contains("Light mode") }, "Down screen: \(screen())")
        input.send(.up)
        try replay("up")
        XCTAssertTrue(screen().split(separator: "\n").contains { $0.contains("❯") && $0.contains("Dark mode") }, "Up screen: \(screen())")
        resize(columns: 100, rows: 10)
        try replay("landscape")
        input.send(.down)
        try replay("landscape-down")
        recorder.bytes = []
        input.send(.enter)
        XCTAssertEqual(recorder.bytes, [13])
        try replay("enter")
        XCTAssertTrue(screen().contains("Press Enter to continue"), "Claude must advance to the next screen: \(screen())")
        XCTAssertTrue(terminal.isUserInteractionEnabled)
        XCTAssertGreaterThanOrEqual(terminal.contentOffset.y, 0)
    }

    func testHistoryPagingStaysLocalExceptInFullScreenTerminalApps() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300), font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        let recorder = TerminalInputRecorder()
        terminal.terminalDelegate = recorder
        terminal.layoutIfNeeded()
        terminal.feed(text: String(repeating: "history\r\n", count: 100))
        try await terminalEventually { terminal.contentSize.height > 600 }
        let bottom = terminal.contentOffset.y
        terminal.pageHistory(up: true)
        XCTAssertLessThan(terminal.contentOffset.y, bottom)
        XCTAssertTrue(recorder.bytes.isEmpty, "Reading history must not send input to the shell")
        terminal.jumpToLatest()
        XCTAssertEqual(terminal.contentOffset.y, bottom, accuracy: 1)
        terminal.feed(text: "\u{1b}[?1049h")
        terminal.pageHistory(up: true)
        XCTAssertEqual(recorder.bytes, [27, 91, 53, 126], "Full-screen apps need the actual Page Up key")
    }

    func testEndedTerminalRejectsKeyboardFocusButKeepsScrolling() {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300), font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        let window = UIWindow(frame: terminal.frame)
        window.rootViewController = UIViewController()
        window.rootViewController?.view.addSubview(terminal)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        XCTAssertTrue(terminal.becomeFirstResponder())
        terminal.acceptsInput = false
        XCTAssertFalse(terminal.isFirstResponder)
        XCTAssertFalse(terminal.becomeFirstResponder())
        XCTAssertTrue(terminal.isScrollEnabled && terminal.isUserInteractionEnabled)
    }

    func testTerminalFollowsLiveOutputAcrossKeyboardAndOrientationResizes() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 844, height: 200),
            font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        terminal.layoutIfNeeded()
        terminal.feed(text: (0..<200).map { "line \($0)\r\n" }.joined())
        try await Task.sleep(for: .milliseconds(100))
        terminal.jumpToLatest()
        for size in [CGSize(width: 390, height: 700), CGSize(width: 390, height: 350),
                     CGSize(width: 844, height: 140), CGSize(width: 390, height: 700)] {
            terminal.frame.size = size
            terminal.setNeedsLayout()
            terminal.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(terminal.contentOffset.y, max(0, terminal.contentSize.height - size.height), accuracy: 1,
                           "Rotation and keyboard changes must keep the live prompt visible")
            let fitted = terminal.getOptimalFrameSize().size
            XCTAssertLessThanOrEqual(abs(fitted.height - size.height), 20)
            XCTAssertLessThanOrEqual(abs(fitted.width - size.width), 12)
        }
    }

    func testTerminalRotationPreservesManualScrollbackAndTouchInput() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 700),
            font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        let recorder = TerminalInputRecorder()
        terminal.terminalDelegate = recorder
        terminal.layoutIfNeeded()
        terminal.feed(text: (0..<200).map { "line \($0)\r\n" }.joined())
        try await Task.sleep(for: .milliseconds(100))
        terminal.contentOffset.y = 170
        terminal.layoutIfNeeded()
        terminal.frame.size = CGSize(width: 844, height: 180)
        terminal.setNeedsLayout()
        terminal.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(terminal.contentOffset.y, 170, accuracy: 1,
                       "Resizing must not pull a reader away from history")
        terminal.insertText("hello")
        terminal.deleteBackward()
        terminal.insertText("\n")
        XCTAssertEqual(recorder.bytes, Array("hello".utf8) + [127, 13],
                       "Soft keyboard text, delete and return must survive resizing")
    }

    func testTerminalOutputDoesNotPullReaderBackToBottom() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 300), font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        terminal.layoutIfNeeded()
        terminal.feed(text: (1...150).map { "line \($0)\r\n" }.joined())
        try await terminalEventually { terminal.contentSize.height > terminal.bounds.height * 2 }
        terminal.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
        terminal.feed(text: "new output\r\n")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(terminal.contentOffset.y, 100, accuracy: 1, "Keep the reader's scroll position when output arrives")
        terminal.setContentOffset(CGPoint(x: 0, y: terminal.contentSize.height - terminal.bounds.height), animated: false)
        terminal.feed(text: "following output\r\n")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertGreaterThanOrEqual(terminal.contentOffset.y, terminal.contentSize.height - terminal.bounds.height - 1, "Continue following when already at the bottom")
    }

    func testExpandingTerminalViewportKeepsHistoryPausedUntilJumpToLatest() async throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 390, height: 260), font: nil)
        terminal.layoutIfNeeded()
        terminal.feed(text: String(repeating: "history\r\n", count: 140))
        try await terminalEventually { terminal.contentSize.height > 1000 }
        terminal.jumpToLatest()
        terminal.contentOffset.y -= 150
        terminal.layoutIfNeeded()
        terminal.frame.size.height = 600
        terminal.setNeedsLayout()
        terminal.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        let historyOffset = terminal.contentOffset.y
        terminal.feed(text: String(repeating: "new output\r\n", count: 4))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(terminal.contentOffset.y, historyOffset, accuracy: 1)
        terminal.jumpToLatest()
        terminal.feed(text: "live output\r\n")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(terminal.contentOffset.y, terminal.contentSize.height - terminal.bounds.height, accuracy: 1)
    }

    func testShellExitReturnsToSessionListAndKeepsHistoryAvailable() {
        let model = ConnectionModel()
        let id = UUID()
        model.receiveTerminalSessions([TerminalSessionInfo(id: id, title: "Shell", kind: .shell, isRunning: true)])
        model.selectedTerminalID = id
        model.receiveTerminalSessions([TerminalSessionInfo(id: id, title: "Shell", kind: .shell, isRunning: false)])
        XCTAssertNil(model.selectedTerminalID, "Exit must leave the dead input screen")
        XCTAssertEqual(model.sessions.first?.id, id, "Keep the ended session available for reading")
        model.selectedTerminalID = id
        model.receiveTerminalSessions(model.sessions)
        XCTAssertEqual(model.selectedTerminalID, id, "Refreshing must not close history the user reopened")
    }

    func testRemoteTerminalCannotReadOrDeleteCompanionFiles() throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), font: .monospacedSystemFont(ofSize: 14, weight: .regular))
        let recorder = TerminalInputRecorder()
        terminal.terminalDelegate = recorder
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tty-graphics-protocol-" + UUID().uuidString)
        let pixels = Data([255, 0, 0, 255])
        try pixels.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let encoded = Data(file.path.utf8).base64EncodedString()
        for transport in ["f", "t", "s"] {
            recorder.bytes = []
            terminal.feed(text: "\u{1b}_Ga=t,t=\(transport),f=32,s=1,v=1,i=17;\(encoded)\u{1b}\\")
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Remote output must never delete a companion file")
            XCTAssertTrue(String(decoding: recorder.bytes, as: UTF8.self).contains("ENOTSUP"), "Remote file and shared-memory transports must be rejected")
        }
        recorder.bytes = []
        terminal.feed(text: "\u{1b}_Ga=t,t=d,f=32,s=1,v=1,i=18;\(pixels.base64EncodedString())\u{1b}\\")
        XCTAssertTrue(String(decoding: recorder.bytes, as: UTF8.self).contains("OK"), "Inline images must keep working")
    }

    func testPasscodeRevealPreservesFocusSelectionAndSubsequentTyping() throws {
        let type = try XCTUnwrap(NSClassFromString("Trunkline.ConnectionPasscodeTextField") as? UITextField.Type,
                                 "The connection form needs a native, focus-preserving passcode field")
        let field = type.init(frame: CGRect(x: 20, y: 100, width: 300, height: 48))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 768, height: 1024))
        window.rootViewController = UIViewController(); window.makeKeyAndVisible()
        defer { field.resignFirstResponder(); window.isHidden = true }
        window.rootViewController?.view.addSubview(field)
        field.text = "abcd"
        XCTAssertTrue(field.isSecureTextEntry)
        XCTAssertTrue(field.becomeFirstResponder())
        let insertion = try XCTUnwrap(field.position(from: field.beginningOfDocument, offset: 2))
        field.selectedTextRange = field.textRange(from: insertion, to: insertion)
        let reveal = try XCTUnwrap(field.rightView as? UIButton)
        reveal.sendActions(for: .touchUpInside)
        XCTAssertFalse(field.isSecureTextEntry)
        XCTAssertTrue(field.isFirstResponder, "Revealing the password must not dismiss the iPad keyboard")
        field.insertText("x")
        XCTAssertEqual(field.text, "abxcd", "Keep the insertion point when revealing")
        reveal.sendActions(for: .touchUpInside)
        XCTAssertTrue(field.isSecureTextEntry)
        XCTAssertTrue(field.isFirstResponder)
        field.insertText("y")
        XCTAssertEqual(field.text, "abxycd", "Hiding must not clear or replace the passcode on the next key")
        field.resignFirstResponder()
        XCTAssertTrue(field.becomeFirstResponder())
        field.insertText("z")
        XCTAssertEqual(field.text, "abxyzcd", "Returning to a saved draft must preserve the passcode")
    }

    func testConnectionFormKeepsFocusedPasscodeAboveSoftwareKeyboard() async throws {
        let suite = "trunkline-keyboard-form-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults)
        for index in 1...4 {
            let pairing = try PairingDetails(host: "mac-\(index).local", port: 47995,
                                            fingerprint: String(repeating: String(index), count: 64))
            model.receivePairingLink(try XCTUnwrap(URL(string: pairing.link)))
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: ConnectView(model: model))
        window.rootViewController = host; window.makeKeyAndVisible()
        defer { host.view.endEditing(true); window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        host.view.layoutIfNeeded()
        func findPasscode(_ view: UIView) -> ConnectionPasscodeTextField? {
            (view as? ConnectionPasscodeTextField) ?? view.subviews.lazy.compactMap(findPasscode).first
        }
        try await terminalEventually { findPasscode(host.view) != nil }
        let field = try XCTUnwrap(findPasscode(host.view))
        XCTAssertTrue(field.becomeFirstResponder(), "Tapping the native input must activate the keyboard")
        try await terminalEventually(timeout: 4) { host.view.keyboardLayoutGuide.layoutFrame.height > 100 }
        try await terminalEventually(timeout: 4) {
            let input = field.convert(field.bounds, to: host.view)
            let keyboard = host.view.keyboardLayoutGuide.layoutFrame
            return input.minY >= host.view.safeAreaInsets.top && input.maxY <= keyboard.minY
        }
        field.insertText("test-passcode")
        try await terminalEventually { model.passcode == "test-passcode" }
        let reveal = try XCTUnwrap(field.rightView as? UIButton)
        reveal.sendActions(for: .touchUpInside)
        XCTAssertFalse(field.isSecureTextEntry)
        XCTAssertTrue(field.isFirstResponder)
        field.resignFirstResponder()
        XCTAssertTrue(field.isSecureTextEntry, "Leaving the input must conceal the passcode")
    }

    func testThreeFingerSwipesRouteSpacesAndMissionControlWithoutTakingTwoFingerPan() throws {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
        let content = UIView(frame: scroll.bounds); scroll.addSubview(content)
        let viewport = ViewportCoordinator(scroll: scroll, content: content, aspect: 16.0 / 10)
        let swipes = (scroll.gestureRecognizers ?? []).compactMap { $0 as? UISwipeGestureRecognizer }
        XCTAssertEqual(swipes.count, 4, "Install a three-finger shortcut for each direction")
        guard swipes.count == 4 else { return }
        XCTAssertTrue(swipes.allSatisfy { $0.numberOfTouchesRequired == 3 })
        XCTAssertEqual(scroll.panGestureRecognizer.maximumNumberOfTouches, 2)
        var actions: [String] = []
        let callback: @convention(block) (String) -> Void = { actions.append($0) }
        viewport.setValue(callback, forKey: "workspaceAction")
        for (direction, expected) in [(UISwipeGestureRecognizer.Direction.left, "nextSpace"),
                                      (.right, "previousSpace"), (.up, "missionControl"), (.down, "appWindows")] {
            let recognized = RecognizedWorkspaceSwipe(); recognized.direction = direction
            recognized.state = .ended
            _ = viewport.perform(NSSelectorFromString("handleWorkspaceSwipe:"), with: recognized)
            XCTAssertEqual(actions.last, expected)
        }
        let cancelled = RecognizedWorkspaceSwipe(); cancelled.state = .cancelled
        _ = viewport.perform(NSSelectorFromString("handleWorkspaceSwipe:"), with: cancelled)
        XCTAssertEqual(actions.count, 4, "A cancelled gesture must not change the Mac workspace")
    }

    // Cold simulator services can take seconds to create listeners or open files.
    // This bounds fixture startup; heartbeat and protocol deadlines below stay short.
    private let fixtureStartupTimeout: TimeInterval = 10

    func testSavedMacRefreshWaitsForDefaultsWritesAndUpdatesOtherWindows() async throws {
        let suite = "saved-mac-notifications-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = ConnectionModel(defaults: defaults, automaticallyResume: false)
        let second = ConnectionModel(defaults: defaults, automaticallyResume: false)
        let observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .sink { _ in
                MainActor.assumeIsolated {
                    first.refreshSavedMacs()
                    second.refreshSavedMacs()
                }
            }
        defer { observer.cancel(); first.disconnect(); second.disconnect() }
        let pairing = try PairingDetails(host: "studio.local", port: 47995, fingerprint: String(repeating: "a", count: 64))
        first.receivePairingLink(try XCTUnwrap(URL(string: pairing.link)))
        XCTAssertTrue(second.savedMacs.isEmpty, "Refresh must wait until the current save finishes")
        try await terminalEventually { second.savedMacs.count == 1 }
        XCTAssertEqual(second.savedMacs.map(\.id), [pairing.fingerprint])
        XCTAssertEqual(first.savedMacs, second.savedMacs)
        XCTAssertNil(second.selectedMacID, "Refreshing choices must not switch another window's Mac")
        first.forget()
        try await terminalEventually { second.savedMacs.isEmpty }
    }

    func testAcceptedConnectionSavesMacWhileDefaultsObserverIsActive() async throws {
        let ready = expectation(description: "Sign-in fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "sign-in-notifications-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, automaticallyResume: false,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
                SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
            })
        let observer = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .sink { _ in MainActor.assumeIsolated { model.refreshSavedMacs() } }
        defer { observer.cancel(); model.disconnect() }
        let pairing = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "b", count: 64))
        model.pairingText = pairing.link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected && model.savedMacs.count == 1 }
        XCTAssertEqual(model.savedMacs.first?.id, pairing.fingerprint)
        XCTAssertEqual(model.savedMacs.first?.name, model.name)
        XCTAssertEqual(SavedMacStore(defaults: defaults).selectedID, pairing.fingerprint)
        XCTAssertTrue(model.passcode.isEmpty)
    }

    func testPairingSeveralMacsPreservesChoicesAndClearsUnsavedPasscode() throws {
        let suite = "trunkline-multi-mac-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = try PairingDetails(host: "studio.local", port: 47995, fingerprint: String(repeating: "a", count: 64))
        let b = try PairingDetails(host: "laptop.local", port: 47995, fingerprint: String(repeating: "b", count: 64))
        let model = ConnectionModel(defaults: defaults)
        model.receivePairingLink(try XCTUnwrap(URL(string: a.link)))
        model.passcode = "never-use-on-another-mac"
        model.receivePairingLink(try XCTUnwrap(URL(string: b.link)))
        XCTAssertTrue(model.passcode.isEmpty)
        let saved = SavedMacStore(defaults: defaults)
        XCTAssertEqual(saved.macs.count, 2, "Scanning another Mac must retain the previous Mac")
        XCTAssertEqual(saved.selectedID, b.fingerprint)
        let restored = ConnectionModel(defaults: defaults)
        XCTAssertEqual(restored.pairingText, b.link, "Keep the selected Mac across app launches")
    }

    func testSwitchingMacReleasesConnectionAndRestoresIndependentRoute() throws {
        let suite = "trunkline-switch-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = try PairingDetails(host: "studio.local", port: 47995, fingerprint: String(repeating: "d", count: 64))
        let b = try PairingDetails(host: "laptop.local", port: 47995, fingerprint: String(repeating: "e", count: 64))
        let model = ConnectionModel(defaults: defaults)
        model.receivePairingLink(try XCTUnwrap(URL(string: a.link)))
        model.receivePairingLink(try XCTUnwrap(URL(string: b.link)))
        model.phase = .connected; model.passcode = "unsaved"
        model.switchMac(a.fingerprint)
        XCTAssertEqual(model.phase, .setup)
        XCTAssertEqual(model.pairingText, a.link)
        XCTAssertTrue(model.passcode.isEmpty)
        model.forget()
        XCTAssertEqual(model.pairingText, b.link)
        XCTAssertEqual(model.savedMacs.count, 1)
    }

    func testAutomaticRouteUsesLocalThenAwayWhenLocalStopsWorking() async throws {
        let ready = expectation(description: "Route fixture")
        let terminal = TerminalSessionInfo(id: UUID(), title: "Existing job", kind: .shell, isRunning: true)
        let server = try TerminalCreationServer(ready: ready, sessions: [terminal])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "trunkline-route-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ticket = RemoteAccessTicket(config: .init(key: [1, 2, 3], expected: "12D3KooWfixture"),
                                        helper: "/ip4/203.0.113.1/udp/4001/quic-v1/p2p/12D3KooWfixture")
        let pairing = try PairingDetails(host: "192.0.2.1", port: port.rawValue, fingerprint: String(repeating: "f", count: 64))
        var savedMacs = SavedMacStore(defaults: defaults)
        savedMacs.save(pairing, away: true)
        var localAvailable = true
        var awayStarts = 0
        let model = ConnectionModel(defaults: defaults,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { details in
                let reachable = localAvailable || details.host == "127.0.0.1"
                return SecureChannel(connection: NWConnection(host: "127.0.0.1", port: reachable ? port : 1, using: .tcp))
            }, loadAwayTicket: { _ in ticket }, startAwayTunnel: { _, _ in
                awayStarts += 1
                if localAvailable { try await Task.sleep(for: .seconds(3)) }
            })
        defer { model.disconnect() }
        model.networkChanged(available: true)
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected && model.hasLoadedTerminals }
        XCTAssertEqual(model.diagnostic.route, .local)
        model.workspaceSection = .terminal
        model.selectedTerminalID = terminal.id
        let initialAwayStarts = awayStarts
        localAvailable = false
        server.suppressPongsUntilNextAuthentication = true
        model.networkChanged(available: true)
        XCTAssertEqual(model.phase, .connected)
        try await terminalEventually(timeout: 5) { model.phase == .connected && model.hasLoadedTerminals && model.diagnostic.route == .away }
        XCTAssertEqual(model.diagnostic.route, .away)
        XCTAssertEqual(awayStarts, initialAwayStarts + 1)
        XCTAssertEqual(server.authenticationPasscodes, ["fixture-passcode", "fixture-passcode"])
        XCTAssertEqual(model.selectedTerminalID, terminal.id)
        XCTAssertEqual(model.workspaceSection, .terminal)
        XCTAssertEqual(server.creations, 0)

        model.networkChanged(available: false)
        XCTAssertEqual(model.phase, .connecting)
        XCTAssertEqual(model.connectionStatus, "Waiting for a network connection…")
        XCTAssertEqual(server.authentications, 2)
        model.networkChanged(available: true)
        try await terminalEventually { model.phase == .connected && model.hasLoadedTerminals }
        XCTAssertEqual(model.diagnostic.route, .away)
        XCTAssertEqual(model.selectedTerminalID, terminal.id)
    }

    func testUnreachableLocalRouteFallsBackToAwayWithoutAskingForThePasscodeAgain() async throws {
        let ready = expectation(description: "Away tunnel fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "hotspot-route-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = try PairingDetails(host: "192.0.2.1", port: port.rawValue, fingerprint: String(repeating: "a", count: 64))
        let ticket = RemoteAccessTicket(config: .init(key: [1, 2, 3], expected: "12D3KooWfixture"),
                                        helper: "/ip4/203.0.113.1/udp/4001/quic-v1/p2p/12D3KooWfixture")
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") },
            makeChannel: { details in
                SecureChannel(connection: NWConnection(host: "127.0.0.1", port: details.host == "127.0.0.1" ? port : 1, using: .tcp))
            }, loadAwayTicket: { $0 == pairing.fingerprint ? ticket : nil }, startAwayTunnel: { _, _ in },
            containsSavedSecret: { $0 == RemoteAccessTicket.storageKey(pairing.fingerprint) })
        defer { model.disconnect() }
        model.pairingText = pairing.link
        model.passcode = "fixture-passcode"
        let started = ContinuousClock.now
        model.connect()
        try await terminalEventually(timeout: 7) { model.phase == .connected }
        XCTAssertLessThan(started.duration(to: .now), .seconds(1.5), "Away should not wait for a stalled local connection")
        XCTAssertEqual(model.diagnostic.route, .away)
        XCTAssertEqual(server.authenticationPasscodes, ["fixture-passcode"])
        XCTAssertTrue(model.passcode.isEmpty)
    }

    func testStaleLocalPairingRediscoversMacWhileAwayIsTrying() async throws {
        let ready = expectation(description: "Local fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "trunkline-local-rediscovery-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let stale = try PairingDetails(host: "192.0.2.1", port: port.rawValue, fingerprint: String(repeating: "e", count: 64))
        let current = try PairingDetails(host: "mac.local.", port: port.rawValue, fingerprint: stale.fingerprint)
        let ticket = RemoteAccessTicket(config: .init(key: [1, 2, 3], expected: "12D3KooWfixture"),
                                        helper: "/ip4/203.0.113.1/udp/4001/quic-v1/p2p/12D3KooWfixture")
        var attempts: [PairingDetails] = []
        var awayStarts = 0
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") },
            makeChannel: { details in
                attempts.append(details)
                return SecureChannel(connection: NWConnection(host: "127.0.0.1", port: details == current ? port : 1, using: .tcp))
            }, resolveLocalMac: { _ in current }, loadAwayTicket: { _ in ticket },
            startAwayTunnel: { _, _ in awayStarts += 1; try await Task.sleep(for: .seconds(3)) })
        defer { model.disconnect() }
        model.pairingText = stale.link
        model.passcode = "fixture"
        let started = ContinuousClock.now
        model.connect()
        try await terminalEventually(timeout: 7) { model.phase == .connected }
        XCTAssertLessThan(started.duration(to: .now), .seconds(2),
                          "Bonjour must run before the saved address times out")
        XCTAssertEqual(attempts, [stale, current])
        XCTAssertEqual(model.diagnostic.route, .local)
        XCTAssertEqual(model.sessionPairingLink, current.link)
        XCTAssertLessThanOrEqual(awayStarts, 1)
        XCTAssertEqual(server.authenticationPasscodes, ["fixture"])
    }

    func testAlternateRouteSurvivesFirstRouteAuthenticationFailure() async throws {
        let stalledReady = expectation(description: "First route ready")
        let fallbackReady = expectation(description: "Fallback route ready")
        let stalled = try TerminalCreationServer(ready: stalledReady, sessions: [])
        let fallback = try TerminalCreationServer(ready: fallbackReady, sessions: [])
        defer { stalled.stop(); fallback.stop() }
        stalled.holdAuthentication = true
        await fulfillment(of: [stalledReady, fallbackReady], timeout: fixtureStartupTimeout)
        let stalledPort = try XCTUnwrap(stalled.listener.port)
        let fallbackPort = try XCTUnwrap(fallback.listener.port)
        let fingerprint = String(repeating: "d", count: 64)
        let saved = try PairingDetails(host: "192.0.2.1", port: stalledPort.rawValue, fingerprint: fingerprint)
        let discovered = try PairingDetails(host: "mac.local.", port: stalledPort.rawValue, fingerprint: fingerprint)
        let suite = "stalled-route-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, authenticationTimeout: .milliseconds(500),
            deviceIdentity: { _ in DeviceClaim(name: "Fixture") }, makeChannel: { pairing in
                SecureChannel(connection: NWConnection(host: "127.0.0.1", port: pairing == saved ? stalledPort : fallbackPort, using: .tcp))
            }, resolveLocalMac: { _ in
                try? await Task.sleep(for: .milliseconds(100)); return discovered
            }, loadAwayTicket: { _ in nil })
        defer { model.disconnect() }
        model.pairingText = saved.link
        model.passcode = "fixture"
        model.connect()
        try await terminalEventually { stalled.authentications == 1 }
        XCTAssertEqual(fallback.authentications, 0)
        try await terminalEventually { model.phase == .connected }
        XCTAssertEqual(model.sessionPairingLink, discovered.link)
        XCTAssertEqual(stalled.authentications, 1)
        XCTAssertEqual(fallback.authenticationPasscodes, ["fixture"])
    }

    func testLateRouteGetsAnAuthenticationWindowAfterTheRecoveryDeadline() async throws {
        let ready = expectation(description: "Late route ready")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        server.holdAuthentication = true
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let saved = try PairingDetails(host: "192.0.2.1", port: port.rawValue, fingerprint: String(repeating: "a", count: 64))
        let discovered = try PairingDetails(host: "mac.local.", port: port.rawValue, fingerprint: saved.fingerprint)
        let suite = "late-route-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, recoveryTimeout: .milliseconds(350), authenticationTimeout: .seconds(1),
            deviceIdentity: { _ in DeviceClaim(name: "Fixture") }, makeChannel: { pairing in
                SecureChannel(connection: NWConnection(host: "127.0.0.1", port: pairing == discovered ? port : 1, using: .tcp))
            }, resolveLocalMac: { _ in
                try? await Task.sleep(for: .milliseconds(150)); return discovered
            }, loadAwayTicket: { _ in nil })
        defer { model.disconnect() }
        model.pairingText = saved.link
        model.passcode = "fixture"
        model.connect()
        try await terminalEventually { server.authentications == 1 }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(model.phase, .authenticating)
        server.acceptSession()
        try await terminalEventually { model.phase == .connected }
    }

    func testFastSavedAddressDoesNotWaitForLocalDiscovery() async throws {
        let ready = expectation(description: "Fast local fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "trunkline-fast-address-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = try PairingDetails(host: "192.0.2.1", port: port.rawValue, fingerprint: String(repeating: "e", count: 64))
        var cancelledDiscovery = false
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") },
            makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) },
            resolveLocalMac: { _ in
                do { try await Task.sleep(for: .seconds(3)) } catch { cancelledDiscovery = true }
                return nil
            })
        defer { model.disconnect() }
        model.pairingText = pairing.link
        model.passcode = "fixture"
        model.connect()
        try await terminalEventually { model.phase == .connected && cancelledDiscovery }
        XCTAssertEqual(server.authenticationPasscodes, ["fixture"])
    }

    func testSavedUnlockRetriesWhenMacIsFinishingPreviousSession() async throws {
        let ready = expectation(description: "Busy host fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        server.rejection = "This Mac is in use on another device."
        server.rejectionCause = .hostBusy
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "trunkline-saved-busy-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pairing = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "1", count: 64))
        let model = ConnectionModel(defaults: defaults,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") },
            makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) },
            containsSavedSecret: { $0 == SavedMac.credentialKey(pairing.fingerprint) },
            unlockSavedSecret: { _ in Data("fixture".utf8) })
        defer { model.disconnect() }
        model.pairingText = pairing.link
        await model.unlockSaved()
        try await terminalEventually { model.diagnostic.failure == .hostBusy }
        XCTAssertEqual(model.phase, .connecting)
        server.rejection = nil
        try await terminalEventually { model.phase == .connected }
        XCTAssertEqual(server.authenticationPasscodes, ["fixture", "fixture"])
    }

    func testBusyRejectionArrivesBeforeChannelCloses() async throws {
        let ready = expectation(description: "Busy host fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        server.rejection = "This Mac is in use on another device."
        server.rejectionCause = .hostBusy
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "trunkline-busy-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "1", count: 64)).link
        model.passcode = "fixture"
        model.connect()
        try await terminalEventually { model.error != nil }
        XCTAssertEqual(model.error, server.rejection)
        XCTAssertEqual(model.diagnostic.failure, .hostBusy)
        XCTAssertEqual(model.phase, .setup)
        XCTAssertFalse(model.canRetryConnection)
    }

    func testTerminalCreationWaitsForInitialSessionList() async throws {
        let ready = expectation(description: "Delayed terminal list fixture")
        let original = [TerminalSessionInfo(id: UUID(), title: "Existing session", kind: .shell, isRunning: true)]
        let server = try TerminalCreationServer(ready: ready, sessions: original)
        server.holdLists = true
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let suite = "trunkline-terminal-initial-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let port = try XCTUnwrap(server.listener.port)
        let model = ConnectionModel(defaults: defaults,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue,
            fingerprint: String(repeating: "a", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected }
        model.createTerminal(.shell)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.creations, 0, "Load the existing IDs before creating a session")
        server.publish(original)
        try await terminalEventually { model.sessions.count == 1 }
        XCTAssertNil(model.selectedTerminalID, "The initial list must not be mistaken for a newly created session")
    }

    func testCreatingTerminalIgnoresOldListsAndRepeatedTaps() async throws {
        let ready = expectation(description: "Terminal fixture ready")
        let original = [TerminalSessionInfo(id: UUID(), title: "Build", kind: .shell, isRunning: true),
                        TerminalSessionInfo(id: UUID(), title: "Logs", kind: .shell, isRunning: true)]
        let server = try TerminalCreationServer(ready: ready, sessions: original)
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let suite = "trunkline-terminal-create-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let port = try XCTUnwrap(server.listener.port)
        let model = ConnectionModel(defaults: defaults,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue,
            fingerprint: String(repeating: "a", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.sessions.count == 2 }
        model.selectedTerminalID = original[0].id
        model.createTerminal(.shell)
        model.createTerminal(.shell)
        try await terminalEventually { server.creations > 0 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(server.creations, 1, "Repeated taps must not start duplicate remote shells")
        XCTAssertEqual(model.selectedTerminalID, original[0].id, "An unchanged list is not the new-session acknowledgement")
        let created = TerminalSessionInfo(id: UUID(), title: "Terminal 3", kind: .shell, isRunning: true)
        server.publish([created] + original)
        try await terminalEventually { model.sessions.count == 3 }
        XCTAssertEqual(model.selectedTerminalID, created.id, "Open the new ID regardless of snapshot ordering")
        XCTAssertFalse(model.isCreatingTerminal)
    }

    func testTerminalCreationTimeoutErrorAndDisconnectReleasePendingState() async throws {
        let ready = expectation(description: "Terminal timeout fixture ready")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let suite = "trunkline-terminal-timeout-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let port = try XCTUnwrap(server.listener.port)
        let model = ConnectionModel(defaults: defaults, terminalCreationTimeout: 0.15,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue,
            fingerprint: String(repeating: "a", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.hasLoadedTerminals }
        model.createTerminal(.shell)
        XCTAssertTrue(model.isCreatingTerminal)
        try await terminalEventually { !model.isCreatingTerminal }
        XCTAssertNotNil(model.error)
        XCTAssertEqual(model.phase, .connected, "A stalled operation must not discard a healthy connection")
        XCTAssertEqual(server.creations, 1, "Timeout must not automatically create another shell")
        server.publish([TerminalSessionInfo(id: UUID(), title: "Late session", kind: .shell, isRunning: true)])
        try await terminalEventually { model.sessions.count == 1 }
        XCTAssertNil(model.selectedTerminalID, "A late response may update the list but must not navigate after timeout")
        model.createTerminal(.shell)
        try await terminalEventually { server.creations == 2 }
        model.handleOperationError("Session limit reached", context: .init(.terminal))
        XCTAssertFalse(model.isCreatingTerminal)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(model.error, "Session limit reached", "Cancelled deadline must not overwrite the server error")
        model.createTerminal(.shell)
        try await terminalEventually { server.creations == 3 }
        model.disconnect()
        XCTAssertFalse(model.isCreatingTerminal)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(model.error, "A deadline from the closed connection must not publish an error")
        model.createTerminal(.shell)
        XCTAssertFalse(model.isCreatingTerminal, "Offline creation must not enter a pending state")
    }

    func testUnfocusedTerminalShortcutsFollowCurrentCursorModeWithoutShowingKeyboard() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let state = TerminalKeyboardFixtureState()
        let host = UIHostingController(rootView: TerminalKeyboardFixture(state: state))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        defer { window.isHidden = true; window.rootViewController = nil }
        func findTerminal(_ view: UIView) -> SessionTerminalView? {
            (view as? SessionTerminalView) ?? view.subviews.lazy.compactMap(findTerminal).first
        }
        let terminal = try XCTUnwrap(findTerminal(host.view))
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        for (mode, prefix) in [(false, UInt8(91)), (true, UInt8(79)), (false, UInt8(91))] {
            terminal.feed(text: mode ? "\u{1b}[?1h" : "\u{1b}[?1l")
            for (key, suffix) in [(TerminalShortcut.up, UInt8(65)), (.down, 66), (.right, 67), (.left, 68)] {
                output.bytes = []
                state.input.send(key)
                XCTAssertEqual(output.bytes, [27, prefix, suffix], "Shortcut \(key) must follow the terminal's current cursor mode")
                XCTAssertFalse(terminal.isFirstResponder, "A shortcut must not summon the keyboard")
            }
        }
        output.bytes = []
        for key in [TerminalShortcut.escape, .tab, .controlC, .controlD] { state.input.send(key) }
        XCTAssertEqual(output.bytes, [27, 9, 3, 4])
        XCTAssertFalse(state.keyboard)
    }

    func testTerminalAccessoryKeepsReadableTouchTargetsAtNarrowAndLargeTextSizes() throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), font: nil)
        let accessory = try XCTUnwrap(terminal.inputAccessoryView)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        host.view.addSubview(accessory)
        window.isHidden = false
        defer { window.isHidden = true; accessory.removeFromSuperview(); window.rootViewController = nil }
        func buttons(in view: UIView) -> [UIButton] {
            (view as? UIButton).map { [$0] } ?? view.subviews.flatMap { buttons(in: $0) }
        }
        var normalHeight: CGFloat = 0
        for category in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
            accessory.traitOverrides.preferredContentSizeCategory = category
            for width in [CGFloat(320), 430, 744, 1024] {
                let fitted = accessory.systemLayoutSizeFitting(CGSize(width: width, height: 0))
                accessory.frame = CGRect(x: 0, y: 0, width: width, height: max(52, fitted.height))
                accessory.bounds = CGRect(origin: .zero, size: accessory.frame.size)
                accessory.setNeedsLayout(); accessory.layoutIfNeeded()
                let keys = buttons(in: accessory)
                XCTAssertGreaterThan(keys.count, 8)
                XCTAssertFalse(keys.contains { $0.accessibilityLabel == "Hide keyboard" })
                if category == .large { normalHeight = keys.first?.bounds.height ?? 0 }
                else { XCTAssertGreaterThan(keys.first?.bounds.height ?? 0, normalHeight, "Large text must grow the keys, not clip or shrink labels") }
                for key in keys {
                    XCTAssertGreaterThanOrEqual(key.bounds.width, 44, "Key \(key.accessibilityLabel ?? key.currentTitle ?? "?") at width \(width)")
                    XCTAssertGreaterThanOrEqual(key.bounds.height, 44)
                }
                let ordered = keys.sorted { $0.convert($0.bounds, to: accessory).minX < $1.convert($1.bounds, to: accessory).minX }
                for pair in zip(ordered, ordered.dropFirst()) where pair.0.superview === pair.1.superview {
                    XCTAssertLessThanOrEqual(pair.0.frame.maxX, pair.1.frame.minX, "Keys must not overlap")
                }
            }
        }
    }

    func testTerminalAccessoryShowsWholeAlignedKeysAtRest() throws {
        let terminal = SessionTerminalView(frame: .zero, font: nil)
        let accessory = try XCTUnwrap(terminal.inputAccessoryView)
        let scroll = try XCTUnwrap(accessory.subviews.compactMap { $0 as? UIScrollView }.first)
        for width: CGFloat in [320, 402, 430, 744, 874, 1133] {
            accessory.frame = CGRect(x: 0, y: 0, width: width, height: 52)
            accessory.setNeedsLayout()
            accessory.layoutIfNeeded()
            let keys = scroll.subviews.compactMap { $0 as? UIButton }
            let first = try XCTUnwrap(keys.first)
            for key in keys {
                XCTAssertEqual(key.frame.width, first.frame.width, accuracy: 0.5)
                let visible = key.frame.intersection(scroll.bounds)
                if !visible.isNull && visible.width > 0.5 {
                    XCTAssertEqual(visible.width, key.frame.width, accuracy: 0.5,
                                   "A key is cut off beside More at width \(width)")
                }
            }
        }
    }

    func testTerminalAccessoryPreservesControlThroughResizeAndUsesApplicationCursorMode() throws {
        let terminal = SessionTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), font: nil)
        let output = TerminalInputRecorder()
        terminal.terminalDelegate = output
        let accessory = try XCTUnwrap(terminal.inputAccessoryView)
        func find(_ label: String, in view: UIView) -> UIButton? {
            if let button = view as? UIButton, button.accessibilityLabel == label { return button }
            return view.subviews.lazy.compactMap { find(label, in: $0) }.first
        }
        let control = try XCTUnwrap(find("Control", in: accessory))
        control.sendActions(for: .touchUpInside)
        XCTAssertTrue(terminal.controlModifier)
        accessory.frame.size = CGSize(width: 744, height: 52)
        accessory.layoutIfNeeded()
        XCTAssertTrue(control.isSelected, "Rotation must not clear an armed Control key")
        terminal.insertText("c")
        XCTAssertEqual(output.bytes, [3])
        XCTAssertFalse(terminal.controlModifier)
        XCTAssertFalse(control.isSelected)
        terminal.insertText("x")
        XCTAssertEqual(output.bytes, [3, 120], "Control must apply to one key only")
        let left = try XCTUnwrap(find("Left arrow", in: accessory))
        output.bytes = []
        left.sendActions(for: .touchUpInside)
        XCTAssertEqual(output.bytes, [27, 91, 68])
        terminal.feed(text: "\u{1b}[?1h")
        output.bytes = []
        left.sendActions(for: .touchUpInside)
        XCTAssertEqual(output.bytes, [27, 79, 68], "Use application cursor mode requested by terminal programs")
        control.sendActions(for: .touchUpInside)
        _ = terminal.resignFirstResponder()
        XCTAssertFalse(terminal.controlModifier, "Leaving input must not leave a hidden modifier armed")
    }

    func testDelayedPongKeepsConnectionWhileMacStillDeliversTerminalOutput() async throws {
        let ready = expectation(description: "Companion fixture listening")
        let server = try HeartbeatCompanionServer(ready: ready)
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let suite = "trunkline-active-heartbeat-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let port = try XCTUnwrap(server.listener.port)
        let model = ConnectionModel(defaults: defaults, heartbeatInterval: 0.025, heartbeatTimeout: 0.25,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
                SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
            })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue,
            fingerprint: String(repeating: "a", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { server.pings == 2 && model.roundTripMS != nil }
        var outputs = 0
        model.onTerminalData = { _, _, _ in outputs += 1 }
        for _ in 0..<8 {
            server.publishTerminalOutput()
            try await Task.sleep(for: .milliseconds(60))
        }
        XCTAssertEqual(model.phase, .connected)
        XCTAssertEqual(outputs, 8)
        XCTAssertEqual(server.pings, 2, "Keep a single outstanding RTT probe")
        server.replyEveryPing = true
        server.replyToOutstandingPing()
        try await terminalEventually { server.pings > 2 }
        XCTAssertEqual(model.phase, .connected)
    }

    func testSilentCompanionReconnectsAfterHeartbeatDeadline() async throws {
        let ready = expectation(description: "Companion fixture listening")
        let pongSent = expectation(description: "Initial ping received a real reply")
        let closed = expectation(description: "Stalled channel closed by client")
        let server = try HeartbeatCompanionServer(ready: ready, firstReply: pongSent, closed: closed)
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let suite = "trunkline-heartbeat-test-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let port = try XCTUnwrap(server.listener.port)
        let model = ConnectionModel(defaults: defaults, heartbeatInterval: 0.025, heartbeatTimeout: 0.15,
            deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp)) })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue,
            fingerprint: String(repeating: "a", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        await fulfillment(of: [pongSent], timeout: 2)
        try await terminalEventually { model.roundTripMS != nil }
        XCTAssertEqual(model.phase, .connected)
        await fulfillment(of: [closed], timeout: 2)
        XCTAssertNil(model.roundTripMS)
        XCTAssertEqual(server.pings, 2, "Do not overwrite the outstanding ping or queue more pings on a stalled link")
        XCTAssertTrue(model.passcode.isEmpty)
        // Recover when the replacement channel can reach the Mac again.
        server.replyEveryPing = true
        try await terminalEventually { model.phase == .connected && model.roundTripMS != nil }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(model.phase, .connected, "Timely replies must keep the new connection alive across deadlines")
        XCTAssertNil(model.error)
        XCTAssertGreaterThan(server.pings, 3)
    }

    func testClosingTerminalSurfaceReleasesItsConnectionModel() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        var state: TerminalKeyboardFixtureState? = TerminalKeyboardFixtureState()
        let releasedModel = WeakTerminalModel(state!.model)
        var host: UIHostingController<TerminalKeyboardFixture>? = UIHostingController(rootView: TerminalKeyboardFixture(state: state!))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        host?.view.layoutIfNeeded()
        // Let the view's initial attach/layout work finish before releasing its owners.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(state?.model.onTerminalData, "The real terminal must be mounted before checking its release")
        window.isHidden = true
        window.rootViewController = nil
        host = nil
        state = nil
        previousWindow?.makeKey()
        try await terminalEventually { releasedModel.value == nil }
    }

    func testTerminalNativeDismissalUpdatesToolbarAndDoesNotReopenOnRedraw() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        let state = TerminalKeyboardFixtureState()
        let host = UIHostingController(rootView: TerminalKeyboardFixture(state: state))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; previousWindow?.makeKey() }
        host.view.layoutIfNeeded()
        func findTerminal(_ view: UIView) -> UIView? {
            if view.accessibilityLabel == "Mac terminal session" { return view }
            return view.subviews.lazy.compactMap(findTerminal).first
        }
        let terminal = try XCTUnwrap(findTerminal(host.view))
        state.keyboard = true
        try await terminalEventually { terminal.isFirstResponder }
        XCTAssertTrue(terminal.resignFirstResponder())
        try await terminalEventually { !state.keyboard }
        state.fontSize = 15 // A normal SwiftUI redraw must not undo native dismissal.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(terminal.isFirstResponder)
        XCTAssertTrue(terminal.becomeFirstResponder()) // Native tap-to-focus path.
        try await terminalEventually { state.keyboard }
        XCTAssertTrue(terminal.resignFirstResponder())
        try await terminalEventually { !state.keyboard }
    }

    private func terminalEventually(timeout: TimeInterval = 2, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testDesktopDiscoveryStillParsesServerInfoAfterTransportCancellationSupport() async throws {
        let ready = expectation(description: "Desktop listener ready")
        let received = expectation(description: "Discovery received")
        let closed = expectation(description: "Discovery connection closed")
        let loaded = expectation(description: "Desktop discovery completed")
        let xml = #"<?xml version="1.0" encoding="UTF-16"?><root status_code="200"><hostname>Test Mac</hostname><uniqueid>test-desktop</uniqueid><mac>00:00:00:00:00:00</mac><LocalIP>127.0.0.1</LocalIP><state>SUNSHINE_SERVER_FREE</state><PairStatus>0</PairStatus><HttpsPort>47984</HttpsPort></root>"#
        let server = try StalledDesktopServer(ready: ready, received: received, closed: closed, responseXML: xml)
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let engine = TrunklineStream()
        defer { engine.cancel() }
        engine.loadHost("127.0.0.1:\(try XCTUnwrap(server.port))", certificate: nil) { apps, error, _ in
            XCTAssertNil(error)
            XCTAssertEqual(apps?.count, 0, "Unpaired discovery cannot expose authenticated applications")
            loaded.fulfill()
        }
        await fulfillment(of: [received, loaded, closed], timeout: 3)
        XCTAssertNil(engine.configuration(forApp: "1", title: "Desktop", width: 1280, height: 720, fps: 60,
            bitrate: 10000, directTouch: true, framePacing: false, stats: false), "Unpaired HTTP discovery cannot authorize a stream")
    }

    func testControlsPullRefreshWaitsForReplyAndBackgroundRefreshStaysQuiet() async {
        let controls = ClientControls()
        defer { controls.reset() }
        let state = MacControlSnapshot(apps: [], windows: [], displays: [], volume: 0.5,
                                       muted: false, accessibility: true, frontmostApp: "Finder")
        _ = controls.handle(.controls(state))
        controls.refresh(automatically: true)
        XCTAssertTrue(controls.isRefreshing)
        XCTAssertFalse(controls.isUserRefreshing, "Background polling must not flash the toolbar")
        XCTAssertNotNil(controls.snapshot)
        _ = controls.handle(.controls(state))
        let finished = expectation(description: "Pull refresh completes after the reply")
        var completed = false
        let refresh = Task { @MainActor in
            await controls.refreshAndWait()
            completed = true
            finished.fulfill()
        }
        defer { refresh.cancel() }
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(controls.isUserRefreshing)
        XCTAssertFalse(completed, "Pull-to-refresh must remain active while a response is pending")
        _ = controls.handle(.controls(state))
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertFalse(controls.isUserRefreshing)
    }

    func testDesktopRefreshKeepsReadyContentUntilAResponseArrives() async throws {
        let engine = ControlledDesktopEngine()
        let desktop = DesktopSession(engineFactory: { engine })
        defer { desktop.close() }
        let link = try PairingDetails(host: "127.0.0.1", port: 47995,
                                      fingerprint: String(repeating: "c", count: 64)).link
        desktop.open(pairingLink: link) { _ in }
        engine.loads[0]([["id": "desktop", "name": "Desktop"]], nil)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(desktop.hostReady)
        desktop.refresh()
        XCTAssertTrue(desktop.busy)
        XCTAssertTrue(desktop.hostReady, "Refresh must preserve the last ready presentation")
        XCTAssertEqual(desktop.apps.map(\.id), ["desktop"])
        engine.loads[1](nil, "The Mac is unavailable")
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(desktop.busy)
        XCTAssertFalse(desktop.hostReady, "A failed refresh must invalidate stale readiness")
        XCTAssertNotNil(desktop.error)
    }

    func testIdenticalFileRefreshDoesNotRepublishTheListing() {
        let files = ClientFiles()
        defer { files.reset() }
        let entries = [RemoteFile(name: "Notes.txt", path: "Notes.txt", isDirectory: false, size: 5)]
        files.list()
        _ = files.handle(.fileList(path: "", entries: entries))
        var updates = 0
        let observation = files.$entries.dropFirst().sink { _ in updates += 1 }
        defer { observation.cancel() }
        files.list()
        XCTAssertEqual(files.entries, entries)
        _ = files.handle(.fileList(path: "", entries: entries))
        XCTAssertEqual(updates, 0, "Unchanged replies must not reload existing file rows")
        XCTAssertFalse(files.isLoading)
    }

    func testIdenticalTerminalRefreshPreservesItsEmptyStateView() throws {
        let controller = TerminalSessionsController()
        controller.update(sessions: [], pending: [], loaded: true)
        let emptyState = try XCTUnwrap(controller.tableView.backgroundView)
        controller.update(sessions: [], pending: [], loaded: true)
        XCTAssertTrue(controller.tableView.backgroundView === emptyState,
                      "Unchanged refreshes must preserve the visible empty state")
        let session = TerminalSessionInfo(id: UUID(), title: "Build", kind: .shell, isRunning: true)
        controller.update(sessions: [session], pending: [], loaded: true)
        XCTAssertNil(controller.tableView.backgroundView,
                     "Receiving a session must still replace the empty state")
    }

    func testIdenticalTerminalSnapshotsDoNotPublishAgain() {
        let model = ConnectionModel()
        let sessions = [TerminalSessionInfo(id: UUID(), title: "Shell", kind: .shell, isRunning: true)]
        model.receiveTerminalSessions(sessions)
        var updates = 0
        let observation = model.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }
        model.receiveTerminalSessions(sessions)
        XCTAssertEqual(updates, 0)
    }

    func testTerminalSendsOnlyTheSettledGridDuringKeyboardResize() async throws {
        let ready = expectation(description: "Resize fixture")
        let server = try TerminalCreationServer(ready: ready, sessions: [])
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.listener.port)
        let suite = "terminal-resize-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults, deviceIdentity: { _ in DeviceClaim(name: "Fixture device") }, makeChannel: { _ in
            SecureChannel(connection: NWConnection(host: "127.0.0.1", port: port, using: .tcp))
        })
        defer { model.disconnect() }
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: port.rawValue, fingerprint: String(repeating: "c", count: 64)).link
        model.passcode = "fixture-passcode"
        model.connect()
        try await terminalEventually { model.phase == .connected }
        let terminal = SessionTerminalView(frame: .zero, font: nil)
        let coordinator = TerminalSurface.Coordinator(model: model, id: UUID(), keyboard: .constant(true))
        for rows in [28, 26, 24, 22, 20] {
            coordinator.sizeChanged(source: terminal, newCols: 40, newRows: rows)
            try await Task.sleep(for: .milliseconds(8))
        }
        try await terminalEventually { server.resizeRows.last == 20 }
        XCTAssertEqual(server.resizeRows, [20])
    }

    func testDesktopTimeoutReleasesBusyStateAndRejectsLateDiscovery() async throws {
        var engines: [ControlledDesktopEngine] = []
        let desktop = DesktopSession(discoveryTimeout: .milliseconds(40), pairingTimeout: .milliseconds(40), engineFactory: {
            let engine = ControlledDesktopEngine(); engines.append(engine); return engine
        })
        defer { desktop.close() }
        let link = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "f", count: 64)).link
        desktop.open(pairingLink: link) { _ in }
        let old = engines[0]
        XCTAssertTrue(desktop.busy)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(desktop.busy)
        XCTAssertFalse(desktop.hostReady)
        XCTAssertNotNil(desktop.error)
        XCTAssertEqual(old.cancellations, 1)
        desktop.refresh()
        XCTAssertTrue(desktop.busy)
        old.loads[0]([["id": "old", "name": "Stale"]], nil)
        await Task.yield()
        XCTAssertTrue(desktop.busy)
        XCTAssertTrue(desktop.apps.isEmpty)
        engines.last!.loads[0]([["id": "new", "name": "Desktop"]], nil)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(desktop.hostReady)
        XCTAssertEqual(desktop.apps.map(\.id), ["new"])
        XCTAssertNil(desktop.error)
    }

    func testOpeningDesktopRetriesDiscoveryWhileTheMacStartsIt() async throws {
        let engine = ControlledDesktopEngine()
        let desktop = DesktopSession(engineFactory: { engine })
        defer { desktop.close() }
        let link = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "f", count: 64)).link
        desktop.open(pairingLink: link) { _ in }
        desktop.openDesktop()
        engine.loads[0](nil, "Desktop is still starting", true)
        try await terminalEventually { engine.loads.count == 2 }
        guard engine.loads.count == 2 else { return }
        XCTAssertNil(desktop.error)
        engine.loads[1]([], nil, false)
        try await terminalEventually { engine.pairings == 1 }
    }

    func testDesktopChecksLegacyTrustAtSavedAddressAfterLocalRediscovery() throws {
        let original = try PairingDetails(host: "192.0.2.1", port: 47995, fingerprint: String(repeating: "e", count: 64))
        let rediscovered = try PairingDetails(host: "mac.local", port: original.port, fingerprint: original.fingerprint)
        let other = try PairingDetails(host: original.host, port: original.port, fingerprint: String(repeating: "f", count: 64))
        for saved in [original, other] {
            var requested: [String] = []
            let engine = ControlledDesktopEngine()
            let desktop = DesktopSession(readCertificate: { requested.append($0); return nil }, engineFactory: { engine })
            defer { desktop.close() }
            desktop.open(pairingLink: rediscovered.link, savedPairingLink: saved.link) { _ in }
            XCTAssertEqual(requested.contains(DesktopTrustKey.legacy(saved)), saved == original)
        }
    }

    func testPairedDesktopDiscoveryCanFinishBeforeCompanionAuthentication() async throws {
        let engine = ControlledDesktopEngine()
        engine.launchConfiguration = StreamConfiguration()
        let pairing = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "0", count: 64))
        let certificateKey = DesktopTrustKey.current(pairing)
        let desktop = DesktopSession(readCertificate: { $0 == certificateKey ? Data([1]) : nil }, engineFactory: { engine })
        defer { desktop.close() }
        XCTAssertTrue(desktop.prepareWhileAuthenticating(pairing))
        XCTAssertEqual(engine.loads.count, 1)
        engine.loads[0]([["id": "1", "name": "Desktop"]], nil)
        try await terminalEventually { desktop.hostReady }
        XCTAssertFalse(desktop.presenting)
        desktop.open(pairingLink: pairing.link, automaticallyOpen: true) { _ in XCTFail("Already paired") }
        XCTAssertTrue(desktop.presenting)
        XCTAssertEqual(engine.loads.count, 1, "Reuse discovery performed during authentication")
    }

    func testDesktopRetriesRTSPAfterTheFailedViewerDismisses() async throws {
        let engine = ControlledDesktopEngine()
        engine.launchConfiguration = StreamConfiguration()
        let pairing = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "0", count: 64))
        let desktop = DesktopSession(readCertificate: { $0 == DesktopTrustKey.current(pairing) ? Data([1]) : nil },
                                     engineFactory: { engine })
        defer { desktop.close() }
        desktop.open(pairingLink: pairing.link, automaticallyOpen: true) { _ in XCTFail("Already paired") }
        engine.loads[0]([["id": "1", "name": "Desktop"]], nil)
        try await terminalEventually { desktop.presenting }

        desktop.streamFailed("RTSP handshake timed out")
        XCTAssertFalse(desktop.presenting)
        XCTAssertTrue(desktop.busy)
        XCTAssertNil(desktop.error)
        XCTAssertEqual(engine.loads.count, 1, "Wait until the old viewer dismisses")
        desktop.streamDismissed()
        try await terminalEventually { engine.loads.count == 2 }
        engine.loads[1]([["id": "1", "name": "Desktop"]], nil)
        try await terminalEventually { desktop.presenting }
        XCTAssertEqual(engine.launchBitrates, [4000, 4000], "RTSP retries should keep the requested video profile")

        desktop.streamFailed("Temporary loss")
        desktop.streamDismissed()
        desktop.cancelPreparation()
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(desktop.presenting)
        XCTAssertFalse(desktop.busy)
        XCTAssertEqual(engine.loads.count, 2, "Cancel must stop the pending retry")
    }

    func testDesktopVideoLossRestartsWithALighterStream() async throws {
        let engine = ControlledDesktopEngine()
        engine.launchConfiguration = StreamConfiguration()
        let pairing = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "0", count: 64))
        let desktop = DesktopSession(readCertificate: { $0 == DesktopTrustKey.current(pairing) ? Data([1]) : nil },
                                     engineFactory: { engine })
        defer { desktop.close() }
        desktop.open(pairingLink: pairing.link, automaticallyOpen: true) { _ in XCTFail("Already paired") }
        engine.loads[0]([["id": "1", "name": "Desktop"]], nil)
        try await terminalEventually { desktop.presenting }

        desktop.streamFailed("No usable video", videoStalled: true, appliedKbps: 3000)
        desktop.streamDismissed()
        try await terminalEventually { engine.loads.count == 2 }
        engine.loads[1]([["id": "1", "name": "Desktop"]], nil)
        try await terminalEventually { desktop.presenting }
        XCTAssertEqual(engine.launchBitrates, [4000, 1500])
        XCTAssertEqual(engine.launchFrameRates.last, 30)
        XCTAssertEqual(desktop.profile, .responsive)
    }

    func testRestoredDesktopOpenStartsWithoutTappingOpenAgain() async throws {
        let engine = ControlledDesktopEngine()
        let configuration = StreamConfiguration()
        engine.launchConfiguration = configuration
        let pairing = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "0", count: 64))
        let key = DesktopTrustKey.current(pairing)
        let desktop = DesktopSession(readCertificate: { $0 == key ? Data([1]) : nil }, engineFactory: { engine })
        defer { desktop.close() }
        desktop.open(pairingLink: pairing.link, automaticallyOpen: true) { _ in
            XCTFail("An already paired desktop should reuse its certificate")
        }
        engine.loads[0]([["id": "1", "name": "Desktop"]], nil)
        try await terminalEventually { desktop.presenting }
        XCTAssertTrue(desktop.stream === configuration)
    }

    func testClosingDesktopOrSwitchingWorkspaceClearsItsOpenIntent() throws {
        let suite = "desktop-intent-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = ConnectionModel(defaults: defaults)
        model.pairingText = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "a", count: 64)).link
        model.phase = .connected
        model.requestDesktop()
        XCTAssertTrue(model.wantsDesktopOpen)
        model.cancelDesktop()
        XCTAssertFalse(model.wantsDesktopOpen)
        model.requestDesktop()
        model.workspaceSection = .terminal
        model.workspaceSection = .desktop
        XCTAssertFalse(model.wantsDesktopOpen)
    }

    func testDesktopRetryRediscoversAfterLaunchFailure() async throws {
        let engine = ControlledDesktopEngine()
        engine.launchConfiguration = StreamConfiguration()
        let desktop = DesktopSession(readCertificate: { _ in Data([1, 2, 3]) }, engineFactory: { engine })
        defer { desktop.close() }
        let link = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "e", count: 64)).link
        desktop.open(pairingLink: link, automaticallyOpen: true) { _ in }
        engine.loads[0]([["id": "desktop", "name": "Desktop"]], nil)
        try await terminalEventually { desktop.presenting }
        engine.launchFailure?("Desktop service could not launch", false)
        XCTAssertFalse(desktop.hostReady)
        XCTAssertFalse(desktop.presenting)
        desktop.streamDismissed()
        desktop.openDesktop(resetRecovery: true)
        XCTAssertEqual(engine.loads.count, 2)
        XCTAssertFalse(desktop.presenting)
        engine.loads[1]([["id": "desktop", "name": "Desktop"]], nil)
        try await terminalEventually { desktop.presenting }
        engine.launchFailure?("Pairing rejected while launching", true)
        XCTAssertTrue(desktop.needsRepair)
        XCTAssertFalse(desktop.paired)
    }

    func testRejectedDesktopPairingCanBeRenewedExplicitly() async throws {
        var engines: [ControlledDesktopEngine] = []
        let certificate = Data([1, 2, 3])
        let desktop = DesktopSession(readCertificate: { _ in certificate }, engineFactory: {
            let engine = ControlledDesktopEngine(); engines.append(engine); return engine
        })
        defer { desktop.close() }
        let link = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "e", count: 64)).link
        desktop.open(pairingLink: link) { _ in }
        XCTAssertEqual(engines[0].loads[0].certificate, certificate)
        engines[0].loads[0](nil, "Pairing rejected", pairingRejected: true)
        try await terminalEventually { desktop.needsRepair }
        XCTAssertEqual(engines[0].loads.count, 1)
        desktop.repairPairing()
        XCTAssertNil(engines.last?.loads.first?.certificate)
        engines.last?.loads.first?([], nil)
        try await terminalEventually { engines.last?.pairings == 1 }
    }

    func testDesktopCancelClearsPairingAndCloseClearsReadiness() async throws {
        var engines: [ControlledDesktopEngine] = []
        let desktop = DesktopSession(engineFactory: { let engine = ControlledDesktopEngine(); engines.append(engine); return engine })
        defer { desktop.close() }
        let link = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "e", count: 64)).link
        desktop.open(pairingLink: link) { _ in }
        engines[0].loads[0]([], nil)
        for _ in 0..<10 { await Task.yield() }
        desktop.pair()
        engines[0].pairingCode?("1234")
        XCTAssertTrue(desktop.busy)
        desktop.cancelPreparation()
        XCTAssertFalse(desktop.busy)
        XCTAssertNil(desktop.pin)
        XCTAssertFalse(desktop.hostReady)
        XCTAssertNil(desktop.error)
        XCTAssertEqual(engines[0].cancellations, 1)
        desktop.refresh()
        let callback = engines.last!.loads[0]
        desktop.close()
        callback([["id": "closed", "name": "Desktop"]], nil)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(desktop.busy)
        XCTAssertFalse(desktop.hostReady)
        XCTAssertTrue(desktop.apps.isEmpty)
    }

    func testPairingDeadlineRestoresRetryWithoutSavingAnOldResult() async throws {
        var engines: [ControlledDesktopEngine] = []
        let desktop = DesktopSession(pairingTimeout: .milliseconds(40), engineFactory: {
            let engine = ControlledDesktopEngine(); engines.append(engine); return engine
        })
        defer { desktop.close() }
        let link = try PairingDetails(host: "127.0.0.1", port: 47995, fingerprint: String(repeating: "d", count: 64)).link
        desktop.open(pairingLink: link) { _ in }
        engines[0].loads[0]([], nil)
        for _ in 0..<10 { await Task.yield() }
        desktop.pair()
        engines[0].pairingCode?("1234")
        let previousFailure = engines[0].failed
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(desktop.busy)
        XCTAssertNil(desktop.pin)
        XCTAssertFalse(desktop.hostReady)
        XCTAssertNotNil(desktop.error)
        let timeoutMessage = desktop.error
        previousFailure?("Late pairing failure")
        XCTAssertEqual(desktop.error, timeoutMessage)
        desktop.refresh()
        XCTAssertTrue(desktop.busy)
        XCTAssertEqual(engines.last?.loads.count, 1)
    }

    func testDesktopCancellationClosesAnInFlightHTTPRequest() async throws {
        let ready = expectation(description: "Loopback desktop listening")
        let received = expectation(description: "Actual desktop discovery request received")
        let closed = expectation(description: "Cancel closes the stalled HTTP connection")
        let server = try StalledDesktopServer(ready: ready, received: received, closed: closed)
        defer { server.stop() }
        await fulfillment(of: [ready], timeout: fixtureStartupTimeout)
        let port = try XCTUnwrap(server.port)
        let engine = TrunklineStream()
        defer { engine.cancel() }
        engine.loadHost("127.0.0.1:\(port)", certificate: nil) { _, _, _ in
            XCTFail("A cancelled discovery must not deliver a UI result")
        }
        await fulfillment(of: [received], timeout: 3)
        engine.cancel()
        await fulfillment(of: [closed], timeout: 1)
    }

    func testFileIOYieldsUIAndDisconnectDiscardsPendingRead() async throws {
        let files = ClientFiles()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 41, count: 256 * 1024).write(to: url)
        defer { files.reset(); try? FileManager.default.removeItem(at: url) }
        var replies: [WireMessage] = []
        let opened = expectation(description: "File opened away from the UI")
        files.send = { message in replies.append(message); opened.fulfill() }
        files.upload(url)
        XCTAssertTrue(files.isBusy)
        XCTAssertTrue(replies.isEmpty, "Opening the file must not block this UI turn")
        await fulfillment(of: [opened], timeout: fixtureStartupTimeout)
        XCTAssertEqual(replies, [.beginUpload(name: url.lastPathComponent, size: 262_144)])
        replies.removeAll()
        files.send = { replies.append($0) }
        files.handle(.uploadReady(id: UUID()))
        XCTAssertTrue(replies.isEmpty, "Reading bytes must not block this UI turn")
        files.reset()
        let nextOpened = expectation(description: "Next session can open its file")
        files.send = { message in
            replies.append(message)
            if case .beginUpload = message { nextOpened.fulfill() }
        }
        files.upload(url)
        await fulfillment(of: [nextOpened], timeout: fixtureStartupTimeout)
        XCTAssertEqual(replies, [.beginUpload(name: url.lastPathComponent, size: 262_144)],
                       "The old read must not send data into the reconnected session")
        XCTAssertNil(files.error)
    }

    func testRejectedPairingReleasesBusyStateAndOldEngine() {
        let model = ConnectionModel(), desktop = DesktopSession()
        defer { desktop.close(); model.disconnect() }
        let oldEngine = desktop.engine
        desktop.busy = true; desktop.pin = "1234"; desktop.hostReady = true
        model.onDesktopError = { [weak desktop] message, token in desktop?.receivePairingFailure(message, token: token) }
        model.handleOperationError("Pairing rejected", context: .init(.desktop, requestID: oldEngine.pairingToken))
        XCTAssertEqual(desktop.error, "Pairing rejected")
        XCTAssertFalse(desktop.busy, "Retry must become available immediately")
        XCTAssertNil(desktop.pin)
        XCTAssertFalse(desktop.hostReady, "Retry must rediscover the host")
        XCTAssertFalse(desktop.engine === oldEngine, "A cancelled engine cannot reuse an in-flight pairing request")
        XCTAssertNotEqual(desktop.engine.pairingToken, oldEngine.pairingToken)
        XCTAssertNil(model.error)
    }

    func testStalePairingRejectionCannotInterruptCurrentAttempt() {
        let desktop = DesktopSession()
        defer { desktop.close() }
        desktop.busy = true; desktop.pin = "1234"
        desktop.receivePairingFailure("Previous attempt failed", token: UUID().uuidString)
        XCTAssertTrue(desktop.busy)
        XCTAssertEqual(desktop.pin, "1234")
        XCTAssertNil(desktop.error)
    }

    func testCancelledEngineCallbacksCannotChangeRetryState() {
        let desktop = DesktopSession()
        defer { desktop.close() }
        desktop.busy = true; desktop.pin = "1234"
        desktop.receivePairingFailure("First attempt rejected", token: desktop.engine.pairingToken)
        let previousFailure = desktop.engine.failed
        let previousPIN = desktop.engine.pairingCode
        desktop.busy = true; desktop.pin = "5678"
        desktop.receivePairingFailure("Second attempt rejected", token: desktop.engine.pairingToken)
        desktop.busy = true; desktop.pin = "9012"; desktop.error = nil
        previousFailure?("Late engine failure")
        previousPIN?("0000")
        XCTAssertTrue(desktop.busy)
        XCTAssertEqual(desktop.pin, "9012")
        XCTAssertNil(desktop.error)
    }

    func testTerminalFailureIsVisibleWithoutCancellingUpload() throws {
        let model = ConnectionModel()
        defer { model.disconnect() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("upload still running".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        model.files.upload(url)
        model.handleOperationError("Session ended", context: .init(.terminal))
        XCTAssertEqual(model.error, "Session ended")
        XCTAssertNotNil(model.files.transferName)
        XCTAssertNil(model.files.cancellation)
        XCTAssertNil(model.files.error)
    }

    func testClipboardFailureStaysInClipboardWithoutCancellingUpload() throws {
        let model = ConnectionModel()
        defer { model.disconnect() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("upload still running".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        model.files.upload(url)
        model.handleOperationError("Clipboard too large", context: .init(.clipboard))
        XCTAssertEqual(model.files.clipboardError, "Clipboard too large")
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.files.transferName)
        XCTAssertNil(model.files.cancellation)
        XCTAssertNil(model.files.error)
        _ = model.files.handle(.clipboard("recovered"))
        XCTAssertNil(model.files.clipboardError)
    }

    func testClipboardFailureIsLocalWhenFilesAreIdle() {
        let model = ConnectionModel()
        defer { model.disconnect() }
        model.handleOperationError("Clipboard unavailable", context: .init(.clipboard))
        XCTAssertEqual(model.files.clipboardError, "Clipboard unavailable")
        XCTAssertNil(model.error)
    }

    func testFileFailureCancelsOnlyItsTransfer() throws {
        let model = ConnectionModel()
        defer { model.disconnect() }
        model.files.configure(fileFeatures: ["cancellation"])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("upload".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        model.files.upload(url)
        model.handleOperationError("Destination unavailable", context: .init(.files))
        XCTAssertNotNil(model.files.cancellation)
        XCTAssertEqual(model.files.error, "Destination unavailable")
        XCTAssertNil(model.error)
    }

    func testLegacyFileFailurePreservesConnectionUntilExplicitDisconnect() {
        let model = ConnectionModel()
        defer { model.disconnect() }
        model.phase = .connected
        model.files.download(.init(name: "example.txt", path: "example.txt", isDirectory: false, size: 3))
        model.handleOperationError("Destination unavailable", context: .init(.files))
        XCTAssertTrue(model.files.requiresReconnect)
        XCTAssertNil(model.files.cancellation)
        XCTAssertEqual(model.phase, .connected, "A file failure cannot disconnect desktop access")
        XCTAssertNil(model.error)
        model.files.onReconnect?()
        XCTAssertEqual(model.phase, .setup)
        XCTAssertFalse(model.files.requiresReconnect)
    }
}

private final class ControlledDesktopEngine: TrunklineStream {
    struct Discovery {
        let certificate: Data?
        let completion: ([[String: String]]?, String?, TrunklineDesktopDiscoveryFailure) -> Void
        func callAsFunction(_ apps: [[String: String]]?, _ error: String?, _ retryable: Bool = false, pairingRejected: Bool = false) {
            completion(apps, error, pairingRejected ? .pairingRejected : retryable ? .retryable : error == nil ? .none : .other)
        }
    }
    var loads: [Discovery] = []
    private(set) var pairings = 0
    var launchConfiguration: StreamConfiguration?
    private(set) var launchBitrates: [Int32] = []
    private(set) var launchFrameRates: [Int32] = []
    var cancellations = 0
    override func loadHost(_ address: String, certificate: Data?, completion: @escaping ([[String: String]]?, String?, TrunklineDesktopDiscoveryFailure) -> Void) {
        loads.append(Discovery(certificate: certificate, completion: completion))
    }
    override func pair() { pairings += 1 }
    override func configuration(forApp appID: String, title: String, width: Int32, height: Int32, fps: Int32,
                                bitrate: Int32, directTouch: Bool, framePacing: Bool, stats: Bool) -> StreamConfiguration? {
        launchBitrates.append(bitrate)
        launchFrameRates.append(fps)
        return launchConfiguration
    }
    override func cancel() { cancellations += 1; super.cancel() }
}

/// Real loopback HTTP peer: stall by default, or return a bounded server-info fixture.
/// A remote EOF in the stalled mode proves cancellation rather than hiding a callback.
private final class StalledDesktopServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Trunkline.tests.stalled-desktop")
    private var connections: [NWConnection] = []
    private let received: XCTestExpectation
    private let closed: XCTestExpectation
    private let responseXML: String?
    var port: UInt16? { listener.port?.rawValue }
    init(ready: XCTestExpectation, received: XCTestExpectation, closed: XCTestExpectation, responseXML: String? = nil) throws {
        self.received = received; self.closed = closed
        self.responseXML = responseXML
        listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(connection, first: true)
        }
        listener.start(queue: queue)
    }
    private func receive(_ connection: NWConnection, first: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            let receivedBytes = data?.isEmpty == false
            if first && receivedBytes { self.received.fulfill() }
            if complete || error != nil { self.closed.fulfill(); return }
            if first && receivedBytes, let xml = self.responseXML {
                let body = Data(xml.utf8)
                let headers = Data("HTTP/1.1 200 OK\r\nContent-Type: application/xml\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                connection.send(content: headers + body, completion: .contentProcessed { _ in connection.cancel() })
            }
            self.receive(connection, first: first && !receivedBytes)
        }
    }
    func stop() {
        queue.async { [self] in listener.cancel(); connections.forEach { $0.cancel() }; connections.removeAll() }
    }
}

@MainActor private final class TerminalInputRecorder: NSObject, @preconcurrency TerminalViewDelegate {
    var bytes: [UInt8] = []
    func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes.append(contentsOf: data) }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    func clipboardCopy(source: TerminalView, content: Data) {}
    func bell(source: TerminalView) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

@MainActor private final class TerminalKeyboardFixtureState: ObservableObject {
    @Published var keyboard = false
    @Published var fontSize: CGFloat = 14
    let model = ConnectionModel()
    let sessionID = UUID()
    let input = TerminalShortcutInput()
}

@MainActor private final class WeakTerminalModel {
    weak var value: ConnectionModel?
    init(_ value: ConnectionModel) { self.value = value }
}

private struct TerminalKeyboardFixture: View {
    @ObservedObject var state: TerminalKeyboardFixtureState
    var body: some View {
        TerminalSurface(model: state.model, sessionID: state.sessionID,
                        showKeyboard: $state.keyboard, fontSize: state.fontSize, input: state.input)
    }
}

@MainActor private final class HeartbeatCompanionServer {
    let listener: NWListener
    private var channel: SecureChannel?
    private(set) var pings = 0
    var replyEveryPing = false
    init(ready: XCTestExpectation, firstReply: XCTestExpectation? = nil, closed: XCTestExpectation? = nil) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { return }
                let channel = SecureChannel(connection: connection)
                self.channel = channel
                channel.onMessage = { [weak self, weak channel] message in
                    guard let self else { return }
                    switch message {
                    case let .authenticate(passcode, _):
                        XCTAssertEqual(passcode, "fixture-passcode")
                        channel?.send(.accepted(name: "Fixture Mac", display: .fallback))
                    case .ping:
                        self.pings += 1
                        if self.pings == 1 || self.replyEveryPing { channel?.send(.pong) }
                        if self.pings == 1 { firstReply?.fulfill() }
                    default: break
                    }
                }
                if !self.replyEveryPing { channel.onClose = { _ in closed?.fulfill() } }
                channel.start()
            }
        }
        listener.start(queue: .main)
    }
    func publishTerminalOutput() {
        channel?.send(.terminalOutput(id: UUID(), bytes: Data([65]), reset: false))
    }
    func replyToOutstandingPing() { channel?.send(.pong) }
    func stop() {
        listener.cancel()
        channel?.onClose = nil
        channel?.close()
        channel = nil
    }
}

@MainActor private final class TerminalCreationServer {
    let listener: NWListener
    private var channel: SecureChannel?
    private var sessions: [TerminalSessionInfo]
    private var admission = SessionAdmission()
    var keepAdmissionAfterDisconnect = false
    var suppressPongsUntilNextAuthentication = false
    private(set) var pings = 0
    var holdLists = false
    var rejection: String?
    var rejectionCause: ConnectionFailureCause?
    var dropAuthentications = 0
    var holdAuthentication = false
    private(set) var authentications = 0
    private(set) var authenticationPasscodes: [String] = []
    private(set) var creations = 0
    private(set) var closures = 0
    private(set) var resizeRows: [Int] = []
    init(ready: XCTestExpectation, stopped: XCTestExpectation? = nil,
         disconnected: XCTestExpectation? = nil, sessions: [TerminalSessionInfo]) throws {
        self.sessions = sessions
        listener = try NWListener(using: .tcp, on: .any)
        listener.stateUpdateHandler = {
            if case .ready = $0 { ready.fulfill() }
            if case .cancelled = $0 { stopped?.fulfill() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated {
                guard let self else { return }
                let id = UUID()
                let channel = SecureChannel(connection: connection)
                self.channel = channel
                channel.onClose = { _ in disconnected?.fulfill() }
                channel.onMessage = { [weak self, weak channel] message in
                    guard let self else { return }
                    switch message {
                    case let .authenticate(passcode, device):
                        self.authentications += 1
                        self.authenticationPasscodes.append(passcode)
                        self.suppressPongsUntilNextAuthentication = false
                        if self.keepAdmissionAfterDisconnect,
                           self.admission.admit(id, device: device, session: device?.connectionSession,
                                                verify: { passcode == "fixture-passcode" }) != .accepted {
                            channel?.reject("Mac in use", cause: .hostBusy)
                            return
                        }
                        if self.dropAuthentications > 0 {
                            self.dropAuthentications -= 1
                            channel?.close()
                            return
                        }
                        if let rejection = self.rejection { channel?.reject(rejection, cause: self.rejectionCause) }
                        else if !self.holdAuthentication { channel?.send(.accepted(name: "Fixture Mac", display: .fallback)) }
                    case .ping:
                        self.pings += 1
                        if !self.suppressPongsUntilNextAuthentication { channel?.send(.pong) }
                    case .listTerminals:
                        if !self.holdLists { channel?.send(.terminals(self.sessions)) }
                    case .createTerminal:
                        self.creations += 1
                        channel?.send(.terminals(self.sessions))
                    case .closeTerminal:
                        self.closures += 1
                    case let .resizeTerminal(_, _, rows):
                        self.resizeRows.append(rows)
                    default: break
                    }
                }
                channel.start()
            }
        }
        listener.start(queue: .main)
    }
    func rejectSession(cause: ConnectionFailureCause) {
        channel?.reject(cause.guidance, cause: cause)
    }
    func rejectSession(message: String) { channel?.reject(message) }
    func acceptSession() { channel?.send(.accepted(name: "Fixture Mac", display: .fallback)) }
    func publish(_ sessions: [TerminalSessionInfo]) {
        self.sessions = sessions
        channel?.send(.terminals(sessions))
    }
    func stop() { listener.cancel(); channel?.onClose = nil; channel?.close(); channel = nil }
}

private final class RecognizedWorkspaceSwipe: UISwipeGestureRecognizer {
    private var reportedState: UIGestureRecognizer.State = .possible
    override var state: UIGestureRecognizer.State {
        get { reportedState }
        set { reportedState = newValue }
    }
}

@MainActor private final class TerminalFixtureKey: UIKey {
    var usage: UIKeyboardHIDUsage = .keyboardA
    var flags: UIKeyModifierFlags = []
    var text = ""
    override var keyCode: UIKeyboardHIDUsage { usage }
    override var modifierFlags: UIKeyModifierFlags { flags }
    override var characters: String { text }
    override var charactersIgnoringModifiers: String { text }
}
@MainActor private final class TerminalFixturePress: UIPress {
    var fixtureKey: UIKey?
    override var key: UIKey? { fixtureKey }
}
