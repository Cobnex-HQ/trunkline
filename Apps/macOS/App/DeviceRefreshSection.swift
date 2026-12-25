#if DEBUG
import SwiftUI

struct RefreshState: Decodable {
    struct Record: Decodable {
        let kind: String
        let expires: TimeInterval?
        let status: String

        func countdown(at now: Date) -> String {
            guard let expires else { return "Awaiting first install" }
            let remaining = expires - now.timeIntervalSince1970
            guard remaining > 0 else { return "Expired" }
            return remaining >= 86400 ? "\(Int(remaining / 86400))d \(Int(remaining / 3600) % 24)h left"
                : "\(Int(ceil(remaining / 3600)))h left"
        }
    }
    let devices: [String: Record]
}

private enum RefreshTool {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let state = home.appendingPathComponent("Library/com.trunkline.refresh-ios/state.json")
    static let agent = home.appendingPathComponent("Library/LaunchAgents/com.trunkline.refresh-ios.plist")
    static let source = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }

    static func execute(_ args: [String]) -> String? {
        guard let tool = Bundle.main.url(forResource: "refresh_ios", withExtension: "py") else {
            return "Rebuild the local Mac app to include the refresh helper."
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [tool.path] + args
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus != 0 else { return nil }
            let last = String(decoding: data, as: UTF8.self).split(separator: "\n").last
            return last.map { String($0.prefix(210)) } ?? "The refresh helper stopped unexpectedly."
        } catch { return error.localizedDescription }
    }
}

struct DeviceRefreshSection: View {
    @State private var enabled = false
    @State private var records: [RefreshState.Record] = []
    @State private var busy = false
    @State private var message: String?
    @State private var configure = false
    @State private var tablet = true
    @State private var phone = false
    @State private var source = RefreshTool.source

    var body: some View {
        Section {
            LabeledContent("Automatic refresh") {
                if busy { ProgressView().controlSize(.small) }
                Text(enabled ? "On · hourly" : "Off").foregroundStyle(.secondary)
            }
            ForEach(records, id: \.kind) { record in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Label(record.kind, systemImage: record.kind == "iPad" ? "ipad" : "iphone")
                        Spacer()
                        TimelineView(.periodic(from: .now, by: 60)) { tick in
                            Text(record.countdown(at: tick.date)).monospacedDigit()
                        }
                    }
                    if let expires = record.expires {
                        Text("Last confirmed expiry · \(Date(timeIntervalSince1970: expires).formatted())")
                            .foregroundStyle(.secondary)
                    }
                    Text(record.status).font(.callout).textSelection(.enabled)
                }.padding(.vertical, 3)
            }
            HStack {
                Button(enabled ? "Change Devices…" : "Set Up…") {
                    if !records.isEmpty {
                        tablet = records.contains { $0.kind == "iPad" }
                        phone = records.contains { $0.kind == "iPhone" }
                    }
                    configure = true
                }
                if enabled {
                    Button("Refresh Now") { perform(["now"]) }
                    Spacer()
                    Button("Turn Off", role: .destructive) { perform(["disable"]) }
                }
            }.disabled(busy)
            if let message { Text(message).foregroundStyle(.orange).textSelection(.enabled) }
        } header: { Text("Device Refresh") } footer: {
            Text("Personal Team apps expire after seven days. This Mac starts checking for a newer profile two days before expiry. Keep your devices nearby and unlocked for installation.")
        }
        .task {
            while !Task.isCancelled {
                reload()
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
        .sheet(isPresented: $configure) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Refresh development apps").font(.title2.bold())
                Text("Select devices paired in Xcode. Enabling saves a private copy of this project, starts an installation check now and runs hourly while you’re logged in. An update can interrupt a session.")
                Toggle("iPad", isOn: $tablet)
                Toggle("iPhone", isOn: $phone)
                Text("Only use a project you trust. Its build scripts will run on this Mac.").font(.callout)
                HStack {
                    Text(source.path).lineLimit(2).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        if panel.runModal() == .OK, let url = panel.url { source = url }
                    }
                }
                HStack {
                    Spacer()
                    Button("Cancel") { configure = false }.keyboardShortcut(.cancelAction)
                    Button("Enable Refresh") {
                        configure = false
                        perform(["enable", "--source", source.path, "--devices"] +
                                (tablet ? ["iPad"] : []) + (phone ? ["iPhone"] : []))
                    }.disabled(!tablet && !phone).buttonStyle(.borderedProminent)
                }
            }.padding(24).frame(width: 460)
        }
    }

    private func reload() {
        enabled = FileManager.default.fileExists(atPath: RefreshTool.agent.path)
        guard FileManager.default.fileExists(atPath: RefreshTool.state.path) else { records = []; return }
        do {
            let state = try JSONDecoder().decode(RefreshState.self, from: Data(contentsOf: RefreshTool.state))
            records = state.devices.values.sorted { $0.kind < $1.kind }
        } catch { message = "Could not read the last refresh status." }
    }

    private func perform(_ args: [String]) {
        busy = true
        message = nil
        Task {
            message = await Task.detached { RefreshTool.execute(args) }.value
            busy = false
            reload()
        }
    }
}
#endif
