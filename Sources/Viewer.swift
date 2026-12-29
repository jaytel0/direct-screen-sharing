import AppKit
import Metal
import OSLog
import QuartzCore

final class Surface: NSView {
  var presenter: Presenter?
  let events = DispatchQueue(label: "input", qos: .userInteractive)
  var session: Session!
  var canControl = false
  var dockClick = DockClick()
  var buttons = Set<Int>()
  var menuDepth = 0
  private var keys = ShortcutKeys()
  private var sentPress = false
  var resuming = false
  var imageRect = CGRect.zero
  var lastSize = CGSize.zero
  override var acceptsFirstResponder: Bool { true }
  override var isOpaque: Bool { true }

  func setup(screen: NSScreen?) throws {
    let presenter = try Presenter(refreshRate: screen?.maximumFramesPerSecond ?? 60)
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
    presenter.layout(size: size, scale: window?.backingScaleFactor ?? 2)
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
        try receiver.receive(onDockReturn: { id in
          DispatchQueue.main.async { Controller.shared.handleDockReturn(id, from: session) }
        }) {
          Logger().notice("First 5K frame decoded")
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
  func send(_ input: Input) {
    guard canControl else { return }
    let active = session!
    var m = input
    if m.kind == .up, m.button == 0, active.tileRate != nil {
      m.dockClick = UInt16.random(in: .min ... .max)
    }
    if m.kind == .keyDown || m.kind == .flags || m.kind == .down { sentPress = true }
    dockClick.observe(m)
    events.async { [m] in
      do { try active.send(JSONEncoder().encode(m)) } catch {
        report(active, error.localizedDescription)
      }
    }
  }
  func releaseInput() {
    keys.reset()
    buttons.removeAll()
    guard sentPress else { return }
    sentPress = false
    send(Input(kind: .release))
  }

  var focus: ShortcutFocus? {
    guard let window else { return nil }
    let app = Controller.shared
    return ShortcutFocus(
      control: canControl && session != nil && app.active === session
        && window.contentView === self,
      activeApp: NSApp.isActive, keyWindow: window.isKeyWindow && NSApp.keyWindow === window,
      activeSpace: window.isOnActiveSpace,
      visible: window.isVisible && !window.isMiniaturized
        && window.occlusionState.contains(.visible),
      blocked: app.waiting || app.sleeping || app.hiddenViewer || window.attachedSheet != nil
        || NSApp.modalWindow != nil || menuDepth > 0)
  }

  func input(_ e: NSEvent) -> NSEvent? {
    guard canControl, let window, e.window === window else { return e }
    var m = Input(kind: .move)
    switch e.type {
    case .keyDown, .keyUp, .flagsChanged:
      guard focus?.acceptsInput == true, window.firstResponder === self else {
        releaseInput()
        return e
      }
      m.kind = e.type == .flagsChanged ? .flags : (e.type == .keyDown ? .keyDown : .keyUp)
      m.key = e.keyCode
      if e.type == .keyDown { m.repeated = e.isARepeat }
      if m.kind != .flags {
        let forward = keys.claim(
          m.kind, key: m.key, repeated: m.repeated,
          start: !Appearance.isSettingsShortcut(e)
            && !ViewerShortcuts.staysLocal(m.key, e.modifierFlags))
        // Don't start an app shortcut from a repeat after a focus change.
        guard forward else { return m.repeated ? nil : e }
      }
    case .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
      .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
      .scrollWheel:
      guard let focus, focus.control, focus.activeSpace, focus.visible, !focus.blocked else {
        releaseInput()
        return e
      }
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
          // The local monitor consumes the click before AppKit can focus us.
          if !NSApp.isActive { NSApp.activate() }
          window.makeKeyAndOrderFront(nil)
          window.makeFirstResponder(self)
          buttons.insert(button)
          m.kind = .down
          m.clicks = min(32, e.clickCount)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
          guard buttons.remove(button) != nil else { return e }
          m.kind = .up
          m.clicks = min(32, e.clickCount)
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
          // Focus loss already released the drag on the other Mac.
          guard buttons.contains(button) else { return e }
          m.kind = .drag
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
    try surface.setup(screen: win.screen ?? Self.targetScreen)
    surface.resuming = window != nil
    surface.session = session
    surface.canControl = control
    win.backgroundColor = .black
    win.title =
      control
      ? "Direct Screen Sharing"
      : String(localized: "Direct Screen Sharing — View Only")
    win.collectionBehavior = .fullScreenPrimary
    win.contentView = surface
    win.contentAspectRatio = NSSize(width: 16, height: 9)
    win.isReleasedWhenClosed = false
    win.delegate = self
    win.acceptsMouseMovedEvents = true
    // AppKit can center on the built-in screen after a display change.
    // Place a fresh window in the target's global coordinates before it
    // enters full screen. Keep the user's Space on a session reconnect.
    if window == nil, let screen = Self.targetScreen {
      let area = screen.visibleFrame
      let frame = win.frame
      win.setFrameOrigin(
        NSPoint(
          x: (area.midX - frame.width / 2).rounded(),
          y: (area.midY - frame.height / 2).rounded()))
    }
    guard control else {
      surface.start()
      return
    }
    let forwarded: NSEvent.EventTypeMask = [
      .keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
      .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
      .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
    ]
    monitor = NSEvent.addLocalMonitorForEvents(matching: forwarded) { [weak self] e in
      guard let self else { return e }
      return self.surface.input(e)
    }
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(menuOpened), name: NSMenu.didBeginTrackingNotification, object: nil)
    center.addObserver(
      self, selector: #selector(menuClosed), name: NSMenu.didEndTrackingNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(refreshFocus), name: NSWorkspace.activeSpaceDidChangeNotification,
      object: nil)
    surface.start()
  }

  @objc private func menuOpened() {
    surface.menuDepth += 1
    surface.releaseInput()
  }
  @objc private func menuClosed() {
    surface.menuDepth = max(0, surface.menuDepth - 1)
    restoreKeyboardFocus()
  }

  func restoreKeyboardFocus() {
    guard surface.focus?.acceptsInput == true else { return }
    if win.firstResponder !== surface { win.makeFirstResponder(surface) }
  }
  func windowDidBecomeKey(_ note: Notification) { restoreKeyboardFocus() }
  func windowDidResignKey(_ note: Notification) { surface.releaseInput() }
  func windowDidChangeOcclusionState(_ note: Notification) { refreshFocus(note) }
  @objc private func refreshFocus(_ note: Notification) {
    if surface.focus?.acceptsInput == true {
      restoreKeyboardFocus()
    } else {
      surface.releaseInput()
    }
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
    restoreKeyboardFocus()
  }
  func windowDidMiniaturize(_ note: Notification) { surface.presenter?.resize(nil) }
  func windowDidDeminiaturize(_ note: Notification) { surface.updateViewport() }
  func reportActivity(away: Bool) {
    if away { surface.releaseInput() }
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
    NotificationCenter.default.removeObserver(self)
    NSWorkspace.shared.notificationCenter.removeObserver(self)
    if let monitor { NSEvent.removeMonitor(monitor) }
    win.delegate = nil
    surface.presenter?.stop()
    win.contentView = nil
    if !keepingWindow { win.close() }
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    surface.releaseInput()
    Controller.shared.hiddenViewer = true
    surface.presenter?.resize(nil)
    sender.orderOut(nil)
    return false
  }
}
