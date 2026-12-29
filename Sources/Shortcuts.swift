import AppKit

// Only an interactive, focused remote desktop owns shortcuts. A full-screen
// window can remain key after the user has switched to another Space.
struct ShortcutFocus {
  let control: Bool
  let activeApp: Bool
  let keyWindow: Bool
  let activeSpace: Bool
  let visible: Bool
  let blocked: Bool

  var acceptsInput: Bool {
    control && activeApp && keyWindow && activeSpace && visible && !blocked
  }
}

// Only events already delivered to this app by AppKit are considered.
// Keep ways to leave the viewer and the existing local menu commands.
enum ViewerShortcuts {
  static func staysLocal(_ key: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
    let mods = flags.intersection([.command, .control, .option, .shift])
    if mods.contains(.command) {
      switch key {
      case 12, 13, 48: return true  // Quit, Close, Switch apps
      case 3: return mods.contains(.control)  // Toggle Full Screen
      case 53: return mods.contains(.option)  // Force Quit
      default: break
      }
    }
    if mods == .control {
      switch key {
      case 123...126, 49, 18...23, 25, 26, 28, 29: return true  // Spaces and input sources
      default: break
      }
    }
    return false
  }
}

// Block only the shortcuts actually sent to the other Mac. The modifiers may
// be released before the key. A repeat that started outside the viewer stays
// outside it, even if the viewer gained focus in the meantime.
struct ShortcutKeys {
  private var held = Set<UInt16>()

  // Decide who owns a key on the first down. Modifier changes must never
  // turn a remote key-up into a local shortcut, or vice versa.
  mutating func claim(
    _ kind: Input.Kind, key: UInt16, repeated: Bool, start: @autoclosure () -> Bool
  ) -> Bool {
    switch kind {
    case .keyDown:
      if repeated { return held.contains(key) }
      guard start() else {
        held.remove(key)
        return false
      }
      held.insert(key)
      return true
    case .keyUp: return held.remove(key) != nil
    default: return false
    }
  }

  mutating func reset() { held.removeAll() }
}
