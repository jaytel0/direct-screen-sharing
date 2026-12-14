import AppKit

func testShortcuts() throws {
  precondition(RemoteShortcut.alternate(18, [.command, .option])?.key == 48)
  precondition(RemoteShortcut.alternate(19, [.command, .option])?.key == 49)
  precondition(RemoteShortcut.alternate(18, [.command]) == nil)
  precondition(RemoteShortcut.alternate(18, [.command, .option, .shift]) == nil)
  for shortcut in RemoteShortcut.list {
    let sequence = shortcut.messages
    precondition(sequence.last!.flags == 0)
    let packets = try JSONDecoder().decode([Input].self, from: JSONEncoder().encode(sequence))
    let events = packets.compactMap { $0.event(in: CGRect(x: 0, y: 0, width: 3008, height: 1269)) }
    precondition(events.count == sequence.count)
    let down = events.filter { $0.type == .keyDown }
    precondition(down.count == 1 && down[0].flags.contains(.maskCommand))
    precondition(down[0].getIntegerValueField(.keyboardEventKeycode) == shortcut.key)
    precondition(events.filter { $0.type == .keyUp }.count == 1)
    precondition(events.last!.flags.isEmpty)
  }
}
