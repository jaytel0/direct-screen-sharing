import AppKit
import Carbon
import Metal
import OSLog
import QuartzCore

final class Surface: NSView {
  var presenter: Presenter?
  let events = DispatchQueue(label: "input", qos: .userInteractive)
  var session: Session!
  var canControl = false
  var buttons = Set<Int>()
  var resuming = false
  var imageRect = CGRect.zero
  var lastSize = CGSize.zero
  override var acceptsFirstResponder: Bool { true }
  override var isOpaque: Bool { true }

  func setup() throws {
    let presenter = try Presenter { number, _ in
      if number == 0 { Logger().notice("First 5K frame presented") }
    }
    self.presenter = presenter
    wantsLayer = true
    layer = presenter.layer
  }

  override func layout() {
    super.layout()
    guard let presenter else { return }
    let size = convertToBacking(bounds).size
    guard size.width > 0, size.height > 0 else {
      presenter.resize(nil)
      return
    }
    presenter.layer.contentsScale = window?.backingScaleFactor ?? 2
    presenter.layer.drawableSize = size
    let scale = min(bounds.width / CGFloat(width), bounds.height / CGFloat(height))
    let w = CGFloat(width) * scale
    let h = CGFloat(height) * scale
    imageRect = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    if size != lastSize {
      Logger().notice(
        "Viewer backing \(Int(size.width), privacy:.public) × \(Int(size.height), privacy:.public)")
      lastSize = size
    }
    updateViewport()
  }

  func updateViewport() {
    guard let window, window.isVisible, !window.isMiniaturized, !imageRect.isEmpty
    else {
      presenter?.resize(nil)
      return
    }
    let r = convertToBacking(imageRect)
    presenter?.resize(
      MTLViewport(
        originX: r.minX, originY: r.minY, width: r.width, height: r.height, znear: 0, zfar: 1))
  }

  func start() {
    guard let presenter, let session else { return }
    let receiver = VideoReceiver(session: session, presenter: presenter, events: events)
    DispatchQueue.global(qos: .userInteractive).async { [weak self] in
      do {
        try receiver.receive {
          DispatchQueue.main.async { [weak self] in
            guard let self, Controller.shared.active === session else { return }
            Controller.shared.waiting = false
            Controller.shared.recovery.connected()
            Controller.shared.window.orderOut(nil)
            let state = Controller.shared.relaunch
            Controller.shared.relaunch = nil
            if !Controller.shared.hiddenViewer {
              let settings = Controller.shared.settingsWindow
              if !self.resuming {
                if let settings, settings.isKeyWindow {
                  self.window?.order(.below, relativeTo: settings.windowNumber)
                } else if state?.background == true {
                  self.window?.orderFront(nil)
                } else {
                  self.window?.makeKeyAndOrderFront(nil)
                }
              }
              self.window?.makeFirstResponder(self)
              self.needsLayout = true
              self.layoutSubtreeIfNeeded()
              if !self.resuming && state?.background != true && settings?.isKeyWindow != true {
                NSApp.activate(ignoringOtherApps: true)
              }
              Controller.shared.viewerMode.restore()
              Controller.shared.restoreViewerMode()
            }
          }
        }
      } catch { report(session, error.localizedDescription) }
    }
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  func send(_ m: Input) {
    guard canControl else { return }
    let active = session!
    events.async {
      do { try active.send(JSONEncoder().encode(m)) } catch {
        report(active, error.localizedDescription)
      }
    }
  }
  func input(_ e: NSEvent) -> NSEvent? {
    guard canControl, let window else { return e }
    let keyboard = e.type == .keyDown || e.type == .keyUp || e.type == .flagsChanged
    guard
      e.window == window
        || (keyboard && window.firstResponder === self && e.window == nil && window.isKeyWindow
          && NSApp.isActive)
    else { return e }
    var m = Input(kind: .move)
    switch e.type {
    case .keyDown, .keyUp, .flagsChanged:
      guard window.isKeyWindow, NSApp.isActive, window.attachedSheet == nil,
        NSApp.modalWindow == nil
      else { return e }
      if Appearance.isSettingsShortcut(e) { return e }
      if e.type != .flagsChanged,
        let shortcut = RemoteShortcut.alternate(e.keyCode, e.modifierFlags)
      {
        if e.type == .keyDown && !e.isARepeat { shortcut.messages.forEach { send($0) } }
        return nil
      }
      if e.modifierFlags.contains(.command)
        && ([12, 13].contains(e.keyCode) || (e.keyCode == 3 && e.modifierFlags.contains(.control)))
      {
        return e
      }
      m.kind = e.type == .flagsChanged ? .flags : (e.type == .keyDown ? .keyDown : .keyUp)
      m.key = e.keyCode
      if e.type == .keyDown { m.repeated = e.isARepeat }
    case .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
      .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
      .scrollWheel:
      let p = convert(e.locationInWindow, from: nil)
      guard imageRect.width > 0, imageRect.height > 0 else { return e }
      let scrolling = e.type == .scrollWheel
      let button = scrolling ? 0 : e.buttonNumber
      guard imageRect.contains(p) || buttons.contains(button) else { return e }
      m.x = min(1, max(0, (p.x - imageRect.minX) / imageRect.width))
      m.y = min(1, max(0, 1 - (p.y - imageRect.minY) / imageRect.height))
      m.button = UInt32(clamping: button)
      if scrolling {
        m.readScroll(e)
      } else {
        m.dx = e.deltaX
        m.dy = e.deltaY
        switch e.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
          // The local monitor consumes mouseDown before AppKit dispatches it.
          // Restore normal click-to-focus behavior in a background window.
          if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
          window.makeKeyAndOrderFront(nil)
          window.makeFirstResponder(self)
          buttons.insert(button)
          m.kind = .down
          m.clicks = min(32, e.clickCount)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
          buttons.remove(button)
          m.kind = .up
          m.clicks = min(32, e.clickCount)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: m.kind = .drag
        default: break
        }
      }
    default: return e
    }
    m.flags = UInt64(e.modifierFlags.rawValue)
    if m.valid { send(m) }
    return nil
  }
}
final class Viewer: NSObject, NSWindowDelegate {
  static var targetScreen: NSScreen? {
    NSScreen.screens.first(where: { $0.localizedName.contains("Studio Display") }) ?? NSScreen.main
  }
  var monitor: Any?
  private(set) var changingMode = false
  private var reportedAway: Bool?
  private var lastReport: TimeInterval = 0
  let win: NSWindow
  let surface = Surface(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
  init(_ session: Session, control: Bool, reusing window: NSWindow? = nil) throws {
    win =
      window
      ?? NSWindow(
        contentRect: surface.bounds, styleMask: [.titled, .closable, .resizable, .miniaturizable],
        backing: .buffered, defer: false,
        screen: Self.targetScreen)
    super.init()
    try surface.setup()
    surface.resuming = window != nil
    surface.session = session
    surface.canControl = control
    win.title = control ? "Direct Screen Sharing" : "Direct Screen Sharing — View Only"
    win.collectionBehavior = .fullScreenPrimary
    win.contentView = surface
    win.contentAspectRatio = NSSize(width: 16, height: 9)
    win.isReleasedWhenClosed = false
    win.delegate = self
    win.acceptsMouseMovedEvents = true
    if window == nil { win.center() }
    monitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] e in
      guard let self else { return e }
      return self.surface.input(e)
    }
    surface.start()
  }
  private var hotKeyToken: UnsafeMutableRawPointer?
  private func restoreLocalKeys() {
    if let token = hotKeyToken {
      PopSymbolicHotKeyMode(token)
      hotKeyToken = nil
    }
  }
  func windowDidBecomeKey(_ note: Notification) { focusViewer() }
  func focusViewer() {
    guard win.isKeyWindow, NSApp.isActive, surface.canControl, win.attachedSheet == nil,
      NSApp.modalWindow == nil, win.contentView === surface
    else { return }
    win.makeFirstResponder(surface)
    refreshShortcuts()
  }
  func refreshShortcuts() {
    restoreLocalKeys()
    guard UserDefaults.standard.bool(forKey: "forwardSystemShortcuts"), win.isKeyWindow,
      NSApp.isActive, surface.canControl, AXIsProcessTrusted()
    else { return }
    hotKeyToken = PushSymbolicHotKeyMode(UInt32(kHIHotKeyModeAllDisabledExceptUniversalAccess))
  }
  func windowDidResignKey(_ note: Notification) { releaseFocus() }
  func releaseFocus() {
    restoreLocalKeys()
    surface.buttons.removeAll()
    surface.send(Input(kind: .release))
  }
  func windowWillEnterFullScreen(_ note: Notification) { changingMode = true }
  func windowWillExitFullScreen(_ note: Notification) { changingMode = true }
  func windowDidFailToEnterFullScreen(_ window: NSWindow) { changingMode = false }
  func windowDidFailToExitFullScreen(_ window: NSWindow) { changingMode = false }
  func windowDidEnterFullScreen(_ note: Notification) { finishedMode(true) }
  func windowDidExitFullScreen(_ note: Notification) { finishedMode(false) }
  private func finishedMode(_ fullscreen: Bool) {
    changingMode = false
    let app = Controller.shared
    guard app.viewer === self, !app.hiddenViewer, win.isVisible else { return }
    app.viewerMode.completed(fullscreen: fullscreen)
    focusViewer()
  }
  func windowDidMiniaturize(_ note: Notification) { surface.presenter?.resize(nil) }
  func windowDidDeminiaturize(_ note: Notification) { surface.updateViewport() }
  func reportActivity(away: Bool) {
    guard let session = surface.session, session.tileRate != nil else { return }
    let now = ProcessInfo.processInfo.systemUptime
    guard reportedAway != away || now - lastReport >= 5 else { return }
    lastReport = now
    reportedAway = away
    surface.events.async {
      do { try session.send(away ? ViewerActivity.away : ViewerActivity.busy) } catch {
        report(session, error.localizedDescription)
      }
    }
  }
  func stop(keepingWindow: Bool = false) {
    restoreLocalKeys()
    if let monitor { NSEvent.removeMonitor(monitor) }
    win.delegate = nil
    surface.presenter?.stop()
    win.contentView = nil
    if !keepingWindow { win.close() }
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    Controller.shared.hiddenViewer = true
    surface.presenter?.resize(nil)
    sender.orderOut(nil)
    return false
  }
}
