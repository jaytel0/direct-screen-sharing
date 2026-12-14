import AppKit
import CryptoKit
import IOKit
import SystemConfiguration

// Read the hardware once. A computer name is editable and a MacBook's main
// screen can be an external display. Neither identifies the machine.
enum MacFamily: String {
  case macBook, macMini, iMac, other

  init(product: String) {
    let name = product.lowercased().filter { !$0.isWhitespace }
    if name.hasPrefix("macbook") {
      self = .macBook
    } else if name.hasPrefix("macmini") {
      self = .macMini
    } else if name.hasPrefix("imac") {
      self = .iMac
    } else {
      self = .other
    }
  }

  static let current: MacFamily = {
    let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
    guard entry != 0 else { return .other }
    defer { IOObjectRelease(entry) }
    for key in ["product-name", "product-description"] {
      let value = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue()
      if let data = value as? Data {
        let family = MacFamily(product: String(decoding: data.prefix { $0 != 0 }, as: UTF8.self))
        if family != .other { return family }
      }
    }
    return .other
  }()

  var symbol: String {
    switch self {
    case .macBook: "laptopcomputer"
    case .macMini: "macmini"
    case .iMac, .other: "desktopcomputer"
    }
  }
}

struct Beacon: Codable, Equatable {
  let role: Role
  let ready: Bool
  let service: String
  let name: String
  let model: String
  let key: Data
  var tiles: Int? = nil
  // Keep the old symbol for older peers. Only a broad family goes over the
  // cable. An unknown future value must not prevent pairing or load an asset.
  var family: String? = nil
  // Older releases test tiles == 1. Keep that advertisement intact.
  var tileVersion: Int? = nil
  var macFamily: MacFamily {
    if let family { return MacFamily(rawValue: family) ?? .other }
    switch model {
    case "macmini": return .macMini
    case "laptopcomputer": return .macBook
    default: return .other
    }
  }
  var valid: Bool {
    service == "DSS4" && key.count == 32 && !name.isEmpty && name.count <= 64
      && name.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
      && ["macmini", "laptopcomputer", "desktopcomputer"].contains(model)
  }
  static func local(_ key: Data, role: Role, ready: Bool) -> Beacon {
    let raw = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    let name = String(raw.components(separatedBy: .controlCharacters).joined().prefix(64))
    let family = MacFamily.current
    return Beacon(
      role: role, ready: ready, service: "DSS4", name: name.isEmpty ? "Mac" : name,
      model: family.symbol, key: key, tiles: 1, family: family.rawValue, tileVersion: 2)
  }
}

struct Peer: Equatable {
  let ip: String
  let info: Beacon
}
final class Discovery {
  var identity = Curve25519.KeyAgreement.PrivateKey()
  private var udp: Wire?
  private var listener: Wire?
  private var ip = ""
  private var lastSeen = Date.distantPast
  private var lastSent = Date.distantPast
  private var packet = Data()
  private(set) var peer: Peer?
  var available: Bool { udp != nil }
  var publishedReady: Bool?
  func reset() {
    listener = nil
    udp = nil
    ip = ""
    peer = nil
  }
  func poll(_ role: Role, ready: Bool) throws {
    guard let local = try? bridgeAddress() else {
      reset()
      throw Fault.bridge
    }
    if ip != local {
      reset()
      let sock = socket(AF_INET, SOCK_DGRAM, 0)
      guard sock >= 0 else { throw Fault.bridge }
      let channel = Wire(fd: sock)
      var idx = if_nametoindex("bridge0")
      var yes: Int32 = 1
      guard idx != 0, setsockopt(sock, IPPROTO_IP, IP_BOUND_IF, &idx, 4) == 0,
        setsockopt(sock, SOL_SOCKET, SO_BROADCAST, &yes, 4) == 0,
        fcntl(sock, F_SETFL, O_NONBLOCK) == 0
      else { throw Fault.bridge }
      var a = try address("0.0.0.0", 49378)
      let result = withUnsafePointer(to: &a) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, 16) }
      }
      guard result == 0 else { throw Fault.busy }
      publishedReady = nil
      if role == .secondary { listener = try Wire.connect(local, listen: true) }
      udp = channel
      ip = local
    }
    guard let udp else { return }
    if publishedReady != ready {
      packet = try JSONEncoder().encode(
        Beacon.local(identity.publicKey.rawRepresentation, role: role, ready: ready))
      publishedReady = ready
      lastSent = .distantPast
    }
    if Date().timeIntervalSince(lastSent) > 0.85 {
      var dest = try address("255.255.255.255", 49378)
      _ = packet.withUnsafeBytes { bytes in
        withUnsafePointer(to: &dest) { p in
          p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            sendto(udp.fd, bytes.baseAddress!, bytes.count, 0, $0, 16)
          }
        }
      }
      lastSent = Date()
    }
    for _ in 0..<16 {
      var a = sockaddr_in()
      var len: socklen_t = 16
      var buf = [UInt8](repeating: 0, count: 1024)
      let n = withUnsafeMutablePointer(to: &a) { p in
        p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          recvfrom(udp.fd, &buf, 1024, 0, $0, &len)
        }
      }
      if n < 0 { break }
      guard n < 1024, a.sin_port == UInt16(49378).bigEndian,
        let hello = try? JSONDecoder().decode(Beacon.self, from: Data(buf.prefix(n))), hello.valid,
        hello.key != identity.publicKey.rawRepresentation
      else { continue }
      var source = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      guard inet_ntop(AF_INET, &a.sin_addr, &source, socklen_t(source.count)) != nil else {
        continue
      }
      let address = String(cString: source)
      guard address != local else { continue }
      peer = Peer(ip: address, info: hello)
      lastSeen = Date()
    }
    if Date().timeIntervalSince(lastSeen) > 4 { peer = nil }
  }
  func incoming() -> (Wire, Peer)? {
    guard let (socket, source) = listener?.incoming(), let peer, peer.ip == source else {
      return nil
    }
    return (socket, peer)
  }
}
