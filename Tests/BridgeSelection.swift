import Darwin

func testBridgeSelection() throws {
  func row(_ ip: String, _ mask: String, interface: String = "bridge0") throws -> BridgeEndpoint? {
    let host = try address(ip, 0).sin_addr
    let subnet = try address(mask, 0).sin_addr
    return BridgeEndpoint(
      interface: interface, address: UInt32(bigEndian: host.s_addr),
      mask: UInt32(bigEndian: subnet.s_addr))
  }
  let configured = try row("192.0.2.10", "255.255.255.0")!
  let alias = try row("169.254.10.2", "255.255.0.0")!
  let second = try row("192.0.2.2", "255.255.255.0")!
  precondition(BridgeEndpoint.select([alias, configured]) == configured)
  precondition(BridgeEndpoint.select([configured, alias]) == configured)
  precondition(BridgeEndpoint.select([alias]) == alias)
  precondition(BridgeEndpoint.select([configured, alias, second]) == second)
  precondition(BridgeEndpoint.select([second, configured]) == second)
  precondition(BridgeEndpoint.select([]) == nil)
  precondition(configured.ip == "192.0.2.10" && configured.broadcast == "192.0.2.255")
  precondition(alias.broadcast == "169.254.255.255")

  for name in ["en0", "bridge1", "lo0", "utun0"] {
    let other = try row("192.0.2.20", "255.255.255.0", interface: name)
    precondition(other == nil)
  }
  for ip in ["0.0.0.0", "127.0.0.1", "192.0.2.0", "192.0.2.255", "224.0.0.1", "255.255.255.255"] {
    let invalid = try row(ip, "255.255.255.0")
    precondition(invalid == nil)
  }
  for mask in ["0.0.0.0", "255.0.255.0", "255.255.255.254", "255.255.255.255"] {
    let invalid = try row("192.0.2.3", mask)
    precondition(invalid == nil)
  }
  let narrow = try row("192.0.2.10", "255.255.255.252")!
  precondition(narrow != configured && narrow.broadcast == "192.0.2.11")
  for ip in ["192.0.2.8", "192.0.2.10", "192.0.2.11", "192.0.2.12", "169.254.1.1"] {
    let source = try address(ip, 49378).sin_addr
    precondition(!narrow.accepts(source))
  }
  let source = try address("192.0.2.9", 49378).sin_addr
  precondition(narrow.accepts(source))

  // Darwin truncates /16 masks. Fill the missing bytes with nonzero data
  // to make a read past the end of the sockaddr observable.
  var mask = try address("255.255.1.1", 0)
  mask.sin_len = 6
  withUnsafeMutablePointer(to: &mask) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      precondition(BridgeEndpoint.ipv4($0) == 0xffff_0000)
      $0.pointee.sa_len = 4
      precondition(BridgeEndpoint.ipv4($0) == nil)
      $0.pointee.sa_family = UInt8(AF_INET6)
      $0.pointee.sa_len = 16
      precondition(BridgeEndpoint.ipv4($0) == nil)
    }
  }
  precondition(BridgeEndpoint.ipv4(nil) == nil)
  print("PASS bridge aliases, subnet changes, broadcast bounds and short Darwin netmasks")
}
