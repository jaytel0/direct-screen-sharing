import AppKit

// Screenshot shortcuts are global, so the Main Mac's screenshot app would take
// them before the viewer sees a key. Pick out only those keys.
struct ScreenshotKeys {
  // The 3, 4, 5, 6 and 7 keys in the number row. macOS uses 3 to 6. CleanShot
  // users often add 7. With Control, macOS copies instead of saving.
  static let codes: Set<UInt16> = [20, 21, 23, 22, 26]
  private var held = Set<UInt16>()

  static func matches(key: UInt16, flags: CGEventFlags) -> Bool {
    let pressed = flags.intersection([.maskCommand, .maskShift, .maskControl, .maskAlternate])
    return codes.contains(key)
      && (pressed == [.maskCommand, .maskShift]
        || pressed == [.maskCommand, .maskShift, .maskControl])
  }

  // Command or Shift can be released first. Always pair a key-up with the
  // key-down we took, and leave every other key-up alone.
  mutating func claim(_ kind: Input.Kind, key: UInt16, flags: CGEventFlags, active: Bool) -> Bool {
    switch kind {
    case .keyDown:
      guard active, Self.matches(key: key, flags: flags) else { return false }
      held.insert(key)
      return true
    case .keyUp: return held.remove(key) != nil
    default: return false
    }
  }

  mutating func reset() { held.removeAll() }
}

// Runs only while the other Mac's desktop has the keyboard. An active event tap
// needs Accessibility on the Main Mac. Without it, nothing changes.
final class ScreenshotTap {
  private var keys = ScreenshotKeys()
  private var port: CFMachPort?
  private var source: CFRunLoopSource?
  private let active: () -> Bool
  private let forward: (Input) -> Void

  init(active: @escaping () -> Bool, forward: @escaping (Input) -> Void) {
    self.active = active
    self.forward = forward
  }
  deinit { stop() }

  func start() {
    guard port == nil, AXIsProcessTrusted() else { return }
    let mask =
      CGEventMask(1 << CGEventType.keyDown.rawValue) | CGEventMask(1 << CGEventType.keyUp.rawValue)
    guard
      let port = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, type, event, info in
          guard let info else { return Unmanaged.passUnretained(event) }
          let tap = Unmanaged<ScreenshotTap>.fromOpaque(info).takeUnretainedValue()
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
    keys.reset()
  }

  // Returns true when this Mac must not see the event.
  func take(_ type: CGEventType, _ event: CGEvent) -> Bool {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let port { CGEvent.tapEnable(tap: port, enable: true) }
      return false
    }
    guard type == .keyDown || type == .keyUp else { return false }
    let kind: Input.Kind = type == .keyDown ? .keyDown : .keyUp
    let key = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
    let active = self.active()
    guard keys.claim(kind, key: key, flags: event.flags, active: active) else { return false }
    forward(
      Input(
        kind: kind, key: key, flags: event.flags.rawValue,
        repeated: event.getIntegerValueField(.keyboardEventAutorepeat) != 0))
    return true
  }
}
