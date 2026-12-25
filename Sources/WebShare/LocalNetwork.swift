import Darwin
import Foundation

public enum LocalNetwork {
    /// The Mac's IPv4 address on Wi-Fi or Ethernet, or nil when it isn't on a network.
    public static func address() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return nil }
        defer { freeifaddrs(first) }
        var found: [(interface: String, address: String)] = []
        for pointer in sequence(first: first, next: { $0?.pointee.ifa_next }) {
            guard let entry = pointer?.pointee, let socket = entry.ifa_addr, socket.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(socket, socklen_t(socket.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            found.append((String(cString: entry.ifa_name), String(cString: host)))
        }
        return best(found)
    }

    /// Prefers the built-in interfaces (en0, en1…) over virtual ones, and skips self-assigned addresses.
    static func best(_ candidates: [(interface: String, address: String)]) -> String? {
        candidates.filter { $0.interface.hasPrefix("en") && !$0.address.hasPrefix("169.254.") }
            .min { $0.interface.localizedStandardCompare($1.interface) == .orderedAscending }?.address
    }
}
