import AppKit

// No keyboard monitoring and no synthetic events posted to the system.
func shortcutTests() {
  for state in 0..<64 {
    let focus = ShortcutFocus(
      control: state & 1 != 0, activeApp: state & 2 != 0, keyWindow: state & 4 != 0,
      activeSpace: state & 8 != 0, visible: state & 16 != 0, blocked: state & 32 != 0)
    precondition(focus.acceptsInput == (state == 31))
  }
  let local: [(UInt16, NSEvent.ModifierFlags)] = [
    (12, .command), (13, .command), (48, .command), (48, [.command, .shift]),
    (3, [.control, .command]), (53, [.command, .option]), (49, .control),
    (123, .control), (124, [.control, .numericPad]), (125, .control), (126, .control),
    (18, .control), (29, .control),
  ]
  for (key, flags) in local {
    precondition(ViewerShortcuts.staysLocal(key, flags))
    precondition(!ViewerShortcuts.staysLocal(key, []))
  }
  // Command-C and V continue to act on the other Mac's own selection.
  for key: UInt16 in [8, 9] {
    precondition(!ViewerShortcuts.staysLocal(key, .command))
  }
  var keys = ShortcutKeys()
  func claim(
    _ kind: Input.Kind, _ key: UInt16, _ flags: NSEvent.ModifierFlags = [],
    repeated: Bool = false
  ) -> Bool {
    keys.claim(kind, key: key, repeated: repeated, start: !ViewerShortcuts.staysLocal(key, flags))
  }
  for (key, flags) in local {
    precondition(claim(.keyDown, key))
    precondition(claim(.keyDown, key, flags, repeated: true))
    precondition(claim(.keyUp, key, flags))
    precondition(!claim(.keyDown, key, flags))
    precondition(!claim(.keyUp, key))
  }
  precondition(claim(.keyDown, 9, .command))
  keys.reset()
  precondition(!claim(.keyDown, 9, .command, repeated: true))
  precondition(!claim(.keyUp, 9))
  precondition(claim(.keyDown, 9) && claim(.keyUp, 9))
  precondition(!claim(.keyUp, 9))

  var modifiers = HeldModifiers()
  let command = CGEventFlags.maskCommand
  let shifted: CGEventFlags = [.maskCommand, .maskShift]
  modifiers.observe(Input(kind: .flags, key: 55, flags: command.rawValue))
  modifiers.observe(Input(kind: .flags, key: 60, flags: shifted.rawValue))
  modifiers.observe(Input(kind: .flags, key: 60, flags: shifted.rawValue))
  let interrupted = modifiers.release()
  precondition(interrupted.map(\.key) == [60, 55])
  precondition(interrupted.map(\.flags) == [command.rawValue, 0])
  precondition(interrupted.allSatisfy { $0.kind == .flags && $0.valid })
  precondition(modifiers.release().isEmpty)
  modifiers.observe(Input(kind: .flags, key: 54, flags: command.rawValue))
  modifiers.observe(Input(kind: .flags, key: 54, flags: 0))
  precondition(modifiers.release().isEmpty)
  // Releasing one Command key must leave the other down until its own
  // release. Caps Lock is a toggle and is never synthesized on focus loss.
  modifiers.observe(Input(kind: .flags, key: 54, flags: command.rawValue))
  modifiers.observe(Input(kind: .flags, key: 55, flags: command.rawValue))
  modifiers.observe(Input(kind: .flags, key: 57, flags: CGEventFlags.maskAlphaShift.rawValue))
  let both = modifiers.release()
  precondition(both.map(\.key) == [55, 54])
  precondition(both.map(\.flags) == [command.rawValue, 0])
  for release in both {
    let event = release.event(in: .zero)
    precondition(event?.type == .flagsChanged && event?.flags.rawValue == release.flags)
  }
  print("PASS viewer focus, local navigation, paired key releases and interrupted modifiers")
}
