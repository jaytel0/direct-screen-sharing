import AppKit

// No tap is installed and no event is posted. The callback gets constructed
// events, and the receiver's rebuilt events stay inside the test process.
func shortcutTests() throws {
  for state in 0..<64 {
    let focus = ShortcutFocus(
      control: state & 1 != 0, activeApp: state & 2 != 0, keyWindow: state & 4 != 0,
      activeSpace: state & 8 != 0, visible: state & 16 != 0, blocked: state & 32 != 0)
    precondition(focus.acceptsInput == (state == 31))
  }
  let command = CGEventFlags.maskCommand
  let capture: CGEventFlags = [.maskCommand, .maskShift]
  var global: [(UInt16, CGEventFlags)] = [
    (49, command), (49, .maskAlternate), (49, [.maskCommand, .maskAlternate]),
    (12, command), (13, command), (4, command), (46, command),
    (8, [.maskControl, .maskAlternate]), (4, [.maskControl, .maskShift, .maskCommand]),
  ]
  for code: UInt16 in [20, 21, 22, 23, 26] {
    for flags in [
      capture, capture.union(.maskControl), capture.union([.maskAlphaShift, .maskNumericPad]),
    ] { global.append((code, flags)) }
  }
  let local: [(UInt16, CGEventFlags)] = [
    (48, command), (48, capture), (43, command), (3, [.maskCommand, .maskControl]),
    (53, [.maskCommand, .maskAlternate]), (12, [.maskCommand, .maskControl]),
    (12, capture), (12, capture.union(.maskAlternate)), (49, .maskControl),
    (123, .maskControl), (124, .maskControl), (125, .maskControl), (126, .maskControl),
    (18, .maskControl), (29, .maskControl),
  ]
  for (key, flags) in local {
    precondition(ShortcutRoute.route(key: key, flags: flags) == .local)
  }
  for (key, flags) in global {
    precondition(ShortcutRoute.route(key: key, flags: flags) == .shortcut)
    precondition(ShortcutRoute.route(key: key, flags: flags, enabled: false) != .shortcut)
  }
  for key: UInt16 in [12, 13] {
    precondition(ShortcutRoute.route(key: key, flags: command, enabled: false) == .local)
  }
  precondition(ShortcutRoute.route(key: 9, flags: command) == .regularInput)
  for key in UInt16(0)...127 {
    precondition(ShortcutRoute.route(key: key, flags: []) == .regularInput)
    precondition(ShortcutRoute.route(key: key, flags: .maskShift) == .regularInput)
  }

  precondition(ShortcutRoute.route(key: 24, flags: .maskControl) == .shortcut)
  precondition(ShortcutRoute.route(key: 18, flags: [.maskShift, .maskControl]) != .local)
  var fallback = ShortcutKeys()
  func appKit(
    _ kind: Input.Kind, _ key: UInt16, _ flags: CGEventFlags = [], repeated: Bool = false
  ) -> Bool {
    fallback.claim(
      kind, key: key, repeated: repeated,
      start: ShortcutRoute.route(key: key, flags: flags) != .local)
  }
  precondition(appKit(.keyDown, 12, command) && appKit(.keyDown, 12, command, repeated: true))
  fallback.reset()
  precondition(!appKit(.keyDown, 12, command, repeated: true))
  for key: UInt16 in [49, 123, 124, 125, 126] {
    // A plain key followed by Control still needs its remote release.
    precondition(appKit(.keyDown, key))
    precondition(appKit(.keyUp, key, .maskControl))
    // A local chord stays local when the modifier comes up first.
    precondition(!appKit(.keyDown, key, .maskControl))
    precondition(!appKit(.keyUp, key))
  }
  precondition(appKit(.keyDown, 0) && appKit(.keyDown, 0, repeated: true))
  var active = false
  var sent: [Input] = []
  let tap = ShortcutTap(active: { active }, forward: { sent.append($0) })
  func press(_ key: UInt16, down: Bool, _ flags: CGEventFlags, repeated: Bool = false) -> Bool {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!
    event.flags = flags
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    return tap.take(down ? .keyDown : .keyUp, event)
  }

  for (key, flags) in global {
    precondition(!press(key, down: true, flags) && !press(key, down: false, []))
  }
  precondition(sent.isEmpty)
  active = true
  for (key, flags) in local {
    precondition(!press(key, down: true, flags) && !press(key, down: false, []))
  }
  precondition(!press(21, down: true, []) && !press(9, down: true, command))
  precondition(!press(12, down: true, command, repeated: true))
  precondition(sent.isEmpty)
  for (key, flags) in global {
    sent = []
    precondition(press(key, down: true, flags))
    precondition(press(key, down: true, flags, repeated: true))
    precondition(press(key, down: false, []))
    precondition(!press(key, down: false, []))
    precondition(sent.map(\.kind) == [.keyDown, .keyDown, .keyUp])
    precondition(sent.map(\.repeated) == [false, true, false])
    precondition(sent.allSatisfy { $0.valid && $0.key == key })
    let received = try JSONDecoder().decode(Input.self, from: JSONEncoder().encode(sent[0]))
    let event = received.event(in: CGRect(x: 0, y: 0, width: 2560, height: 1440))!
    precondition(event.type == .keyDown && event.flags.isSuperset(of: flags))
    precondition(event.getIntegerValueField(.keyboardEventKeycode) == Int64(key))
  }

  sent = []
  precondition(press(20, down: true, capture))
  active = false
  precondition(press(20, down: false, []) && !press(20, down: true, capture))
  active = true
  precondition(press(49, down: true, command))
  tap.stop()
  precondition(!press(49, down: false, []))
  precondition(sent.map(\.kind) == [.keyDown, .keyUp, .keyDown])

  var modifiers = HeldModifiers()
  modifiers.observe(Input(kind: .flags, key: 55, flags: command.rawValue))
  modifiers.observe(Input(kind: .flags, key: 60, flags: capture.rawValue))
  modifiers.observe(Input(kind: .flags, key: 60, flags: capture.rawValue))
  let interrupted = modifiers.release()
  precondition(interrupted.map(\.key) == [60, 55])
  precondition(interrupted.map(\.flags) == [command.rawValue, 0])
  precondition(interrupted.allSatisfy { $0.kind == .flags && $0.valid })
  precondition(modifiers.release().isEmpty)
  modifiers.observe(Input(kind: .flags, key: 54, flags: command.rawValue))
  modifiers.observe(Input(kind: .flags, key: 54, flags: 0))
  precondition(modifiers.release().isEmpty)
  print("PASS focused shortcuts, capture, search, quit, close, local controls and modifier release")
}
