import Foundation
import Network

public enum LocalPairingService {
    private static let type = "_trunkline._tcp"
    private static let domain = "local."

    private static func serviceName(_ fingerprint: String) -> String {
        // Bonjour instance names allow 63 bytes. TLS still verifies the full pin.
        String(fingerprint.prefix(32))
    }

    public static func advertisement(fingerprint: String, hostname: String) -> NWListener.Service {
        NWListener.Service(name: serviceName(fingerprint), type: type, domain: domain,
                           txtRecord: NWTXTRecord(["hostname": hostname]))
    }

    public static func discover(_ pairing: PairingDetails) async -> PairingDetails? {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: domain), using: .tcp)
        let (stream, continuation) = AsyncStream<PairingDetails>.makeStream(bufferingPolicy: .bufferingNewest(1))
        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                guard case let .service(name, _, _, _) = result.endpoint,
                      case let .bonjour(record) = result.metadata,
                      let resolved = candidate(for: pairing, name: name, hostname: record["hostname"]) else { continue }
                continuation.yield(resolved)
                continuation.finish()
                return
            }
        }
        browser.stateUpdateHandler = { state in
            if case .failed = state { continuation.finish() }
        }
        let timeout = DispatchWorkItem { continuation.finish() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: timeout)
        defer { timeout.cancel(); browser.cancel() }
        browser.start(queue: .main)
        for await result in stream { return result }
        return nil
    }

    static func candidate(for pairing: PairingDetails, name: String, hostname: String?) -> PairingDetails? {
        guard name == serviceName(pairing.fingerprint), let hostname else { return nil }
        let host = hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname
        guard host.lowercased().hasSuffix(".local"), host.count > ".local".count,
              host.caseInsensitiveCompare(pairing.host.trimmingCharacters(in: CharacterSet(charactersIn: "."))) != .orderedSame,
              host.utf8.allSatisfy({ $0 == 45 || $0 == 46 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        return try? PairingDetails(host: host, port: pairing.port, fingerprint: pairing.fingerprint)
    }
}
