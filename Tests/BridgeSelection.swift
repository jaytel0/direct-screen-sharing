func testBridgeSelection() {
  let configured = ("bridge0", "192.0.2.1", "192.0.2.255")
  let alias = ("bridge0", "169.254.10.2", "169.254.255.255")
  let wifi = ("en0", "198.51.100.17", "198.51.100.255")
  let selected = BridgeEndpoint(ip: configured.1, broadcast: configured.2)
  precondition(BridgeEndpoint.select([alias, configured, wifi]) == selected)
  precondition(BridgeEndpoint.select([configured, alias]) == selected)
  precondition(
    BridgeEndpoint.select([wifi, alias]) == BridgeEndpoint(ip: alias.1, broadcast: alias.2))
  precondition(BridgeEndpoint.select([wifi]) == nil)
  precondition(BridgeEndpoint.select([]) == nil)
  precondition(BridgeEndpoint.select([("bridge0", "::1", "::2")]) == nil)
  precondition(BridgeEndpoint.select([("bridge0", "0.0.0.0", "255.255.255.255")]) == nil)
  precondition(BridgeEndpoint.select([("bridge1", "192.0.2.1", "192.0.2.255")]) == nil)
}
