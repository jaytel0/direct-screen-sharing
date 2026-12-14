import Darwin
import Foundation

struct BridgeEndpoint: Equatable {
  let ip: String
  let broadcast: String

  static func select(_ rows: [(String, String, String)]) -> Self? {
    // Never use another interface. Prefer configured IPv4 over a link-local alias.
    rows.compactMap { (name, ip, broadcast) -> Self? in
      var address = in_addr()
      guard name == "bridge0", inet_pton(AF_INET, ip, &address) == 1,
        inet_pton(AF_INET, broadcast, &address) == 1,
        ip != broadcast, broadcast != "255.255.255.255",
        broadcast != "0.0.0.0", ip != "0.0.0.0", !ip.hasPrefix("127.")
      else { return nil }
      return Self(ip: ip, broadcast: broadcast)
    }.min { a, b in
      (a.ip.hasPrefix("169.254.") ? 1 : 0, a.ip) < (b.ip.hasPrefix("169.254.") ? 1 : 0, b.ip)
    }
  }

  static func current() -> Self? {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return nil }
    defer { freeifaddrs(head) }
    var cursor = head
    var rows = [(String, String, String)]()
    func ipv4(_ p: UnsafeMutablePointer<sockaddr>?) -> String? {
      guard let p, p.pointee.sa_family == AF_INET else { return nil }
      var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      guard
        getnameinfo(
          p, socklen_t(p.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST) == 0
      else { return nil }
      return String(cString: buf)
    }
    while let ptr = cursor {
      let e = ptr.pointee
      cursor = e.ifa_next
      guard String(cString: e.ifa_name) == "bridge0",
        e.ifa_flags & UInt32(IFF_UP | IFF_BROADCAST) == UInt32(IFF_UP | IFF_BROADCAST),
        let ip = ipv4(e.ifa_addr), let broadcast = ipv4(e.ifa_dstaddr)
      else { continue }
      rows.append(("bridge0", ip, broadcast))
    }
    return select(rows)
  }
}
