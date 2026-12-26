import CryptoKit
import Foundation
import Network
import TrunklineCore

/// A stream-specific UDP route. Only the authenticated TLS peer can confirm
/// receipt of the probe. An unconfirmed path never carries desktop content.
@MainActor
final class MediaDatagrams {
    let id: UUID
    private let key = SymmetricKey(size: .bits256)
    var keyData: Data { key.withUnsafeBytes { Data($0) } }
    private let connection: NWConnection
    private let worker = DispatchQueue(label: "trunkline.media.udp", qos: .userInteractive)
    private var timer: Task<Void, Never>?
    private var challenge: UUID?
    private var missed = 0
    private var videoSequence: UInt64 = 2
    private var audioSequence: UInt64 = 1
    private var pending = 0
    var backlogged: Bool { pending >= 4 }
    private(set) var active = false
    var onChange: (() -> Void)?

    init(host: NWEndpoint.Host, port: NWEndpoint.Port, id: UUID) {
        self.id = id
        connection = NWConnection(host: host, port: port, using: .udp)
    }

    func start() {
        connection.start(queue: worker)
        timer = Task { [weak self] in
            while !Task.isCancelled {
                guard self?.probe() == true else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func probe() -> Bool {
        guard missed < 3 else { stop(); return false }
        missed += 1
        let token = UUID()
        challenge = token
        var probe = Data(repeating: 0, count: 8)
        probe.append(contentsOf: token.uuidString.utf8)
        guard let packet = try? AES.GCM.seal(probe, using: key).combined else { stop(); return false }
        connection.send(content: packet, completion: .idempotent)
        return true
    }

    func confirm(_ stream: UUID, _ token: UUID) {
        guard stream == id, token == challenge, timer != nil else { return }
        challenge = nil
        missed = 0
        if !active { active = true; onChange?() }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        challenge = nil
        connection.cancel()
        if active { active = false; onChange?() }
    }

    // Even IDs are video, odd IDs are audio. Sequence zero is reserved for probes.
    // Each fragment fits in a 1200-byte datagram including the GCM nonce and tag.
    func send(_ media: EncodedMedia, video: Bool) {
        guard active else { return }
        let sequence = video ? videoSequence : audioSequence
        if video { videoSequence += 2 } else { audioSequence += 2 }
        pending += 1
        worker.async { [weak self, connection, key] in
            let body = media.packet.dropFirst(4)
            let count = (body.count + 1159) / 1160
            do {
                for index in 0..<count {
                    var fragment = Data()
                    withUnsafeBytes(of: sequence.bigEndian) { fragment.append(contentsOf: $0) }
                    withUnsafeBytes(of: UInt16(index).bigEndian) { fragment.append(contentsOf: $0) }
                    withUnsafeBytes(of: UInt16(count).bigEndian) { fragment.append(contentsOf: $0) }
                    fragment.append(body.dropFirst(index * 1160).prefix(1160))
                    guard let packet = try AES.GCM.seal(fragment, using: key).combined else {
                        throw MacPhoneError.invalidPacket
                    }
                    let last = index + 1 == count
                    connection.send(content: packet, completion: .contentProcessed { [weak self] error in
                        if last || error != nil {
                            Task { @MainActor [weak self] in
                                if last { self?.pending -= 1 }
                                if error != nil { self?.stop() }
                            }
                        }
                    })
                }
            } catch {
                Task { @MainActor [weak self] in self?.stop() }
            }
        }
    }
}
