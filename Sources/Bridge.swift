import Darwin
import Foundation

// Discovery and TCP must agree on the same address, even when bridge0 has
// both a configured address and a link-local alias. Values are in host order.
struct BridgeEndpoint: Equatable {
  private let local: UInt32
  private let mask: UInt32
  private var network: UInt32 { local & mask }
  var ip: String { Self.text(local) }
  var broadcast: String { Self.text(network | ~mask) }

  private static func text(_ value: UInt32) -> String {
    var address = in_addr(s_addr: value.bigEndian)
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    inet_ntop(AF_INET, &address, &buf, socklen_t(buf.count))
    return String(cString: buf)
  }

  private static func unicast(_ ip: UInt32) -> Bool {
    let first = ip >> 24
    return first > 0 && first != 127 && first < 224
  }

  func accepts(_ source: in_addr) -> Bool {
    let peer = UInt32(bigEndian: source.s_addr)
    return Self.unicast(peer) && peer != local && peer & mask == network
      && peer != network && peer != network | ~mask
  }

  init?(interface: String, address: UInt32, mask: UInt32) {
    let hosts = ~mask
    // Reject non-contiguous masks, limited broadcast and point-to-point rows.
    guard interface == "bridge0", Self.unicast(address), mask != 0, hosts >= 3,
      hosts & (hosts &+ 1) == 0, address & hosts != 0, address & hosts != hosts,
      address | hosts != UInt32.max
    else { return nil }
    local = address
    self.mask = mask
  }

  private var rank: (Int, UInt32, UInt32) {
    (local >> 16 == 0xa9fe ? 1 : 0, local, ~mask)
  }

  static func select(_ rows: [BridgeEndpoint]) -> Self? {
    rows.min { $0.rank < $1.rank }
  }

  // Darwin may omit trailing zero bytes in a netmask (e.g. a /16 is six
  // bytes including the sockaddr header). Never read beyond sa_len.
  static func ipv4(_ pointer: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
    guard let pointer, pointer.pointee.sa_family == AF_INET else { return nil }
    var address = sockaddr_in()
    let size = Int(pointer.pointee.sa_len)
    guard size > 4, size <= MemoryLayout<sockaddr_in>.size else { return nil }
    _ = withUnsafeMutableBytes(of: &address) { memcpy($0.baseAddress!, pointer, size) }
    return UInt32(bigEndian: address.sin_addr.s_addr)
  }

  static func current() -> Self? {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0 else { return nil }
    defer { freeifaddrs(head) }
    var cursor = head
    var rows = [Self]()
    while let ptr = cursor {
      let e = ptr.pointee
      cursor = e.ifa_next
      let required = UInt32(IFF_UP | IFF_BROADCAST)
      guard e.ifa_flags & required == required, let ip = ipv4(e.ifa_addr),
        let mask = ipv4(e.ifa_netmask),
        let row = Self(interface: String(cString: e.ifa_name), address: ip, mask: mask),
        ipv4(e.ifa_dstaddr) == ip | ~mask
      else { continue }
      rows.append(row)
    }
    return select(rows)
  }

  // The receive socket must listen on the wildcard address for broadcasts.
  // Pin the outgoing IP as well as IP_BOUND_IF, including same-subnet aliases.
  func announce(_ packet: Data, on socket: Int32) throws {
    var destination = try address(broadcast, 49378)
    // Darwin aligns both cmsghdr and in_pktinfo to four bytes.
    let headerBytes = MemoryLayout<cmsghdr>.stride
    let size = headerBytes + MemoryLayout<in_pktinfo>.stride
    let header = cmsghdr(cmsg_len: socklen_t(size), cmsg_level: IPPROTO_IP, cmsg_type: IP_PKTINFO)
    var info = in_pktinfo()
    info.ipi_spec_dst.s_addr = local.bigEndian
    try withUnsafeTemporaryAllocation(byteCount: size, alignment: 4) { control in
      control.storeBytes(of: header, as: cmsghdr.self)
      control.storeBytes(of: info, toByteOffset: headerBytes, as: in_pktinfo.self)
      try packet.withUnsafeBytes { bytes in
        var vector = iovec(
          iov_base: UnsafeMutableRawPointer(mutating: bytes.baseAddress),
          iov_len: bytes.count)
        try withUnsafeMutablePointer(to: &vector) { payload in
          try withUnsafeMutablePointer(to: &destination) { target in
            var message = msghdr()
            message.msg_name = UnsafeMutableRawPointer(target)
            message.msg_namelen = socklen_t(MemoryLayout<sockaddr_in>.size)
            message.msg_iov = payload
            message.msg_iovlen = 1
            message.msg_control = control.baseAddress
            message.msg_controllen = socklen_t(size)
            guard sendmsg(socket, &message, 0) == bytes.count else { throw Fault.bridge }
          }
        }
      }
    }
  }
}
