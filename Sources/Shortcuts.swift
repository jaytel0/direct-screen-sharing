import AppKit

// Only an interactive, focused remote desktop owns shortcuts. A full-screen
// window can remain key after the user has switched to another Space.
struct ShortcutFocus {
  var control: Bool
  var activeApp: Bool
  var keyWindow: Bool
  var activeSpace: Bool
  var visible: Bool
  var blocked: Bool

  var acceptsInput: Bool {
    control && activeApp && keyWindow && activeSpace && visible && !blocked
  }
}

enum ShortcutRoute {
  case local, regularInput, shortcut

  // Use physical keys, as with the rest of the input protocol. Keep ways to
  // leave the viewer and system safety commands available on the Main Mac.
  static func route(key: UInt16, flags: CGEventFlags, enabled: Bool = true) -> Self {
    let modifiers = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
    let command = modifiers.contains(.maskCommand)
    let control = modifiers.contains(.maskControl)
    let option = modifiers.contains(.maskAlternate)
    guard command || control || option else { return .regularInput }
    if command {
      switch key {
      case 48: return .local  // Switch apps on the Main Mac.
      case 3 where control: return .local  // Toggle full screen.
      case 12 where control || modifiers.contains(.maskShift): return .local  // Lock or log out.
      case 53 where option: return .local  // Force Quit.
      case 43 where modifiers == .maskCommand: return .local  // Viewer settings.
      case 12, 13: return enabled ? .shortcut : .local  // Quit and close.
      case 9 where modifiers == .maskCommand:
        // Paste goes through the normal input path to synchronize the clipboard.
        return .regularInput
      default: break
      }
    }
    if modifiers == .maskControl {
      switch key {
      case 123...126, 49, 18...23, 25, 26, 28, 29:
        return .local  // Mission Control, Spaces and input sources.
      default: break
      }
    }
    // Leave hardware controls and function keys to their usual handlers.
    guard key < 127, !(54...63).contains(key), !(72...74).contains(key),
      !flags.contains(.maskSecondaryFn)
    else { return .regularInput }
    return enabled ? .shortcut : .regularInput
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
      guard start() else { return false }
      held.insert(key)
      return true
    case .keyUp: return held.remove(key) != nil
    default: return false
    }
  }

  mutating func reset() { held.removeAll() }
}

// AppKit sees key equivalents too late for global shortcuts such as search
// and screen capture. Install a session tap only while the viewer has focus.
final class ShortcutTap {
  private var keys = ShortcutKeys()
  private var port: CFMachPort?
  private var source: CFRunLoopSource?
  private var retryAfter: TimeInterval = 0
  private let active: () -> Bool
  private let forward: (Input) -> Void

  init(active: @escaping () -> Bool, forward: @escaping (Input) -> Void) {
    self.active = active
    self.forward = forward
  }
  deinit { stop() }

  func refresh() {
    guard active() else {
      stop()
      return
    }
    if let port, CFMachPortIsValid(port), CGEvent.tapIsEnabled(tap: port) { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard now >= retryAfter else { return }
    stop()
    retryAfter = now + 1
    guard AXIsProcessTrusted() else { return }
    let mask =
      CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, type, event, info in
          guard let info else { return Unmanaged.passUnretained(event) }
          let tap = Unmanaged<ShortcutTap>.fromOpaque(info).takeUnretainedValue()
          return tap.take(type, event) ? nil : Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
    else { return }
    let source = CFMachPortCreateRunLoopSource(nil, port, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    self.port = port
    self.source = source
  }

  func stop() {
    if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    if let port {
      CGEvent.tapEnable(tap: port, enable: false)
      CFMachPortInvalidate(port)
    }
    source = nil
    port = nil
    retryAfter = 0
    keys.reset()
  }

  // Nothing is logged. Pass through unclaimed events, including ordinary typing.
  func take(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let port, active() { CGEvent.tapEnable(tap: port, enable: true) }
      return false
    }
    guard type == .keyDown || type == .keyUp else { return false }
    let kind: Input.Kind = type == .keyDown ? .keyDown : .keyUp
    let code = event.getIntegerValueField(.keyboardEventKeycode)
    guard (0...255).contains(code) else { return false }
    let key = UInt16(code)
    let repeated = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    guard kind == .keyUp || active(),
      keys.claim(
        kind, key: key, repeated: repeated,
        start: ShortcutRoute.route(key: key, flags: event.flags) == .shortcut)
    else { return false }
    forward(Input(kind: kind, key: key, flags: event.flags.rawValue, repeated: repeated))
    return true
  }
}
