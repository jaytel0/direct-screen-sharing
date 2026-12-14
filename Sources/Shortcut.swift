import AppKit

struct RemoteShortcut {
  let name: String
  let key: UInt16
  var shift = false
  static let list: [RemoteShortcut] = [
    .init(name: "Switch App  ⌘Tab  (⌥⌘1)", key: 48),
    .init(name: "Switch App Backward  ⇧⌘Tab", key: 48, shift: true),
    .init(name: "Spotlight  ⌘Space  (⌥⌘2)", key: 49),
  ]
  static func alternate(_ key: UInt16, _ flags: NSEvent.ModifierFlags) -> RemoteShortcut? {
    let mods = flags.intersection([.command, .control, .option, .shift])
    guard mods == [.command, .option] else { return nil }
    switch key {
    case 18: return list[0]
    case 19: return list[2]
    default: return nil
    }
  }
  var messages: [Input] {
    let cmd = NSEvent.ModifierFlags.command.rawValue
    let mask = UInt64(cmd | (shift ? NSEvent.ModifierFlags.shift.rawValue : 0))
    var result = [Input(kind: .flags, key: 55, flags: UInt64(cmd))]
    if shift { result.append(Input(kind: .flags, key: 56, flags: mask)) }
    result.append(Input(kind: .keyDown, key: key, flags: mask))
    result.append(Input(kind: .keyUp, key: key, flags: mask))
    if shift { result.append(Input(kind: .flags, key: 56, flags: UInt64(cmd))) }
    result.append(Input(kind: .flags, key: 55))
    return result
  }
}
