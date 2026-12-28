import AppKit

// No event tap is created and no event is posted, so these tests need no
// permission and can't trigger a screenshot.
func shortcutTests() throws {
  let base: CGEventFlags = [.maskCommand, .maskShift]
  for key: UInt16 in [20, 21, 22, 23, 26] {
    for flags in [base, base.union(.maskControl), base.union([.maskAlphaShift, .maskNumericPad])] {
      precondition(ScreenshotKeys.matches(key: key, flags: flags))
    }
    for flags in [
      [], .maskCommand, .maskShift, [.maskControl, .maskShift], base.union(.maskAlternate),
    ] as [CGEventFlags] {
      precondition(!ScreenshotKeys.matches(key: key, flags: flags))
    }
  }
  // 2, V, Q, Tab and Space keep their current behavior.
  for key: UInt16 in [19, 9, 12, 48, 49] {
    precondition(!ScreenshotKeys.matches(key: key, flags: base))
  }

  var active = false
  var sent: [Input] = []
  let tap = ScreenshotTap(active: { active }, forward: { sent.append($0) })
  func press(_ key: UInt16, down: Bool, _ flags: CGEventFlags, repeated: Bool = false) -> Bool {
    let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)!
    event.flags = flags
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    return tap.take(down ? .keyDown : .keyUp, event)
  }
  // On this Mac's own desktop its screenshot app gets the shortcut.
  precondition(!press(21, down: true, base) && !press(21, down: false, base))
  precondition(sent.isEmpty)

  active = true
  precondition(press(21, down: true, base))
  precondition(press(21, down: true, base, repeated: true))
  // Command and Shift can come up first.
  precondition(press(21, down: false, []))
  precondition(!press(21, down: false, []))
  precondition(sent.map(\.kind) == [.keyDown, .keyDown, .keyUp])
  precondition(sent.map(\.repeated) == [false, true, false])
  precondition(sent.allSatisfy { $0.valid && $0.key == 21 })
  let received = try JSONDecoder().decode(Input.self, from: JSONEncoder().encode(sent[0]))
  let event = received.event(in: CGRect(x: 0, y: 0, width: 2560, height: 1440))!
  precondition(event.type == .keyDown && event.flags.isSuperset(of: base))
  precondition(event.getIntegerValueField(.keyboardEventKeycode) == 21)

  sent = []
  precondition(!press(9, down: true, .maskCommand) && !press(21, down: true, []))
  // Switching desktops with the key down still pairs its key-up.
  precondition(press(20, down: true, base))
  active = false
  precondition(press(20, down: false, base) && !press(20, down: true, base))
  // Losing the keyboard forgets a held key.
  active = true
  precondition(press(20, down: true, base))
  tap.stop()
  precondition(!press(20, down: false, base))
  precondition(sent.map(\.kind) == [.keyDown, .keyUp, .keyDown])
  print("PASS screenshot shortcuts, modifiers, repeats and the active Mac")
}
