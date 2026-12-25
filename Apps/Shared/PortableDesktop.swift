import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import TrunklineCore

@MainActor
final class PortableViewer: ObservableObject {
    @Published private(set) var image: CGImage?
    private(set) var enabled = false
    private(set) var clicks = false
    private(set) var allowsFiles = false
    var waiting = false

    func configure(_ features: [String]?) {
        let flags = Set(features ?? [])
        enabled = flags.isSuperset(of: ["portableOnly", "portableDesktopV1"])
        allowsFiles = enabled && flags.contains("portableFilesV1")
        clicks = enabled && flags.contains("portableClickV1")
        image = nil
        waiting = false
    }

    func receive(_ data: Data) {
        guard enabled, waiting else { return }
        waiting = false
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, (1...2048).contains(w),
              let h = props[kCGImagePropertyPixelHeight] as? Int, (1...2048).contains(h)
        else { image = nil; return }
        image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}

struct PortableDesktopView: View {
    @ObservedObject var viewer: PortableViewer
    let name: String
    @ObservedObject var files: ClientFiles
    let openStream: () -> Void
    @State private var sharingFiles = false
    let send: (WireMessage) -> Void
    let disconnect: () -> Void
    @Environment(\.scenePhase) private var phase

    var body: some View {
        VStack {
            HStack {
                Text(name).bold().lineLimit(1)
                Spacer()
                Menu("Options") {
                    Button("Stream with Sunshine", action: openStream)
                    if viewer.allowsFiles { Button("Shared files") { sharingFiles = true } }
                    Text(viewer.clicks ? "Click enabled" : "View only")
                }
                Button("Disconnect", action: disconnect)
            }.padding()
            GeometryReader { proxy in
                ZStack {
                    Color.black
                    if let image = viewer.image, phase == .active {
                        let scale = min(proxy.size.width / CGFloat(image.width), proxy.size.height / CGFloat(image.height))
                        let w = CGFloat(image.width) * scale
                        let h = CGFloat(image.height) * scale
                        Image(decorative: image, scale: 1).resizable().frame(width: w, height: h)
                            .onTapGesture(coordinateSpace: .local) { point in
                                guard viewer.clicks, w > 0, h > 0 else { return }
                                send(.desktopClick(x: point.x / w, y: point.y / h))
                            }
                    } else { ProgressView().tint(.white) }
                }
            }
        }
        .sheet(isPresented: $sharingFiles) { PortableFileView(files: files) }
        .task(id: phase) {
            guard phase == .active else { return }
            while !Task.isCancelled {
                if !viewer.waiting && !sharingFiles {
                    viewer.waiting = true
                    send(.requestDesktopImage)
                }
                try? await Task.sleep(for: .milliseconds(180))
            }
        }
    }
}

private struct PortableFileView: View {
    @ObservedObject var files: ClientFiles
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Button("Upload") { importing = true }.disabled(files.isBusy)
                Button("Refresh") { files.list() }.disabled(files.isBusy)
                Spacer()
                Button("Done") { dismiss() }
            }
            if let name = files.transferName {
                ProgressView(name, value: files.progress)
                Button("Cancel") { files.cancelTransfer() }
            }
            if let url = files.downloadedURL {
                ShareLink(item: url) { Label("Save or share " + url.lastPathComponent, systemImage: "square.and.arrow.up") }
                #if os(macOS)
                Button("Save As…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = url.lastPathComponent
                    if panel.runModal() == .OK, let target = panel.url {
                        do { try FileManager.default.copyItem(at: url, to: target) }
                        catch { files.error = error.localizedDescription }
                    }
                }
                #endif
            }
            if let error = files.error { Text(error).foregroundStyle(.red) }
            List(files.entries) { item in
                Button { files.download(item) } label: {
                    Label(item.name, systemImage: "arrow.down.circle")
                }.disabled(files.isBusy || item.isDirectory)
            }
        }.padding()
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 360)
        #endif
        .onAppear { files.list() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do { files.upload(try result.get()) } catch { files.error = error.localizedDescription }
        }
    }
}
