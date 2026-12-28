import Foundation

public struct SavedMacHost: Codable, Identifiable, Equatable, Sendable {
    public var id: String { endpointID }
    public let endpointID: String
    public let hostName: String
    public let endpointAddrJSON: String
    public let lastConnectedUnix: TimeInterval
}

/// Persists previously paired Mac hosts in UserDefaults so opening Mote reconnects in <1 second
/// without ever needing to re-scan a QR code.
public final class SavedHostStore: Sendable {
    private let key = "mote.ios.saved_hosts.v1"

    public init() {}

    public func loadAll() -> [SavedMacHost] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([SavedMacHost].self, from: data) else {
            return []
        }
        return list.sorted { $0.lastConnectedUnix > $1.lastConnectedUnix }
    }

    public func save(_ host: SavedMacHost) {
        var list = loadAll().filter { $0.endpointID != host.endpointID }
        list.insert(host, at: 0)
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    public func remove(endpointID: String) {
        let list = loadAll().filter { $0.endpointID != endpointID }
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// Extracts `endpoint_addr` JSON and `host_name` from a scanned QR `PairingTicket`.
    public static func extractHostMetadata(fromTicketJSON ticketJSON: String) -> SavedMacHost? {
        guard let data = ticketJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hostName = obj["host_name"] as? String,
              let addrObj = obj["endpoint_addr"],
              let addrData = try? JSONSerialization.data(withJSONObject: addrObj),
              let addrStr = String(data: addrData, encoding: .utf8) else {
            return nil
        }
        let endpointID = (addrObj as? [String: Any])?["id"] as? String ?? hostName
        return SavedMacHost(
            endpointID: endpointID,
            hostName: hostName,
            endpointAddrJSON: addrStr,
            lastConnectedUnix: Date().timeIntervalSince1970
        )
    }
}
