import AppKit
import Metal
import OSLog
import QuartzCore

final class Surface: NSView {
  var presenter: Presenter?
  let events = DispatchQueue(label: "input", qos: .userInteractive)
  var session: Session!
  var canControl = false
  private var clipboardReady = false
  private lazy var lane: InputLane = {
    let active = session!
    return InputLane(
      queue: events, write: { try active.send($0) },
      failed: { report(active, $0.localizedDescription) })
  }()
  var dockClick = DockClick()
  var buttons = Set<Int>()
  var appKitKeys = ShortcutKeys()
  var menuDepth = 0
  var resuming = false
  var imageRect = CGRect.zero
  private var remoteCursor: NSCursor?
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
    window?.invalidateCursorRects(for: self)
    if size != lastSize {
      Logger().notice(
        "Viewer backing \(Int(size.width), privacy:.public) × \(Int(size.height), privacy:.public)")
      lastSize = size
    }
    updateViewport()
  }

  override func resetCursorRects() {
    if let remoteCursor { addCursorRect(imageRect, cursor: remoteCursor) }
  }
  private func show(_ shape: CursorShape) {
    guard canControl, let cursor = shape.cursor else { return }
    remoteCursor = cursor
    window?.invalidateCursorRects(for: self)
    guard let window, window.isKeyWindow, NSApp.isActive,
      imageRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)),
      NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        == window.windowNumber
    else { return }
    cursor.set()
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
    // Older hosts ignore the extra field and see an ordinary release.
    if session.tileRate != nil {
      send(
        Input(kind: .release, clipboard: ClipboardPacket.version, cursor: CursorShape.version))
    }
    let receiver = VideoReceiver(session: session, presenter: presenter, events: events)
    DispatchQueue.global(qos: .userInteractive).async { [weak self] in
      do {
        try receiver.receive(
          onDockReturn: { id in
            DispatchQueue.main.async { Controller.shared.handleDockReturn(id, from: session) }
          },
          onClipboardReady: {
            DispatchQueue.main.async { [weak self] in
              guard let self, Controller.shared.active === session else { return }
              Controller.shared.clipboard.begin()
              self.clipboardReady = true
              self.syncClipboard()
            }
          },
          onCursor: { shape in
            DispatchQueue.main.async { [weak self] in
              guard let self, Controller.shared.active === session else { return }
              self.show(shape)
            }
          }
        ) {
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
              Controller.shared.viewer?.refreshKeyboard()
              Controller.shared.viewerMode.restore()
              Controller.shared.restoreViewerMode()
            }
          }
        }
      } catch { report(session, error.localizedDescription) }
    }
  }

  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  // The event tap runs on the main run loop. Never read the pasteboard or
  // wait on the network in its callback. Use the same ordered input lane.
  func sendShortcut(_ input: Input) {
    guard canControl else { return }
    dockClick.observe(input)
    lane.send(input)
  }

  func send(_ input: Input) {
    guard canControl else { return }
    var m = input
    if m.kind == .up, m.button == 0, session.tileRate != nil {
      m.dockClick = UInt16.random(in: .min ... .max)
    }
    dockClick.observe(m)
    // Catch a copy made while this window was already in front.
    if [.keyDown, .flags, .down].contains(m.kind) { syncClipboard() }
    lane.send(m)
  }
  var hasKeyboard: Bool {
    guard let win = window else { return false }
    let app = Controller.shared
    return ShortcutFocus(
      control: canControl && app.active === session,
      activeApp: NSApp.isActive, keyWindow: win.isKeyWindow, activeSpace: win.isOnActiveSpace,
      visible: win.isVisible && !win.isMiniaturized && win.occlusionState.contains(.visible),
      blocked: app.waiting || app.sleeping || app.hiddenViewer || win.attachedSheet != nil
        || NSApp.modalWindow != nil || menuDepth > 0
    ).acceptsInput
  }
  // Read the clipboard only while the other Mac's desktop has the keyboard.
  func syncClipboard() {
    guard clipboardReady, hasKeyboard,
      let next = Controller.shared.clipboard.next()
    else { return }
    lane.send(next.content) {
      DispatchQueue.main.async { Controller.shared.clipboard.sent(next.change) }
    }
  }
  private func place(_ m: inout Input, at p: CGPoint) {
    m.x = min(1, max(0, (p.x - imageRect.minX) / imageRect.width))
    m.y = min(1, max(0, 1 - (p.y - imageRect.minY) / imageRect.height))
  }
  func input(_ e: NSEvent) -> NSEvent? {
    guard canControl, let window else { return e }
    let keyboard = e.type == .keyDown || e.type == .keyUp || e.type == .flagsChanged
    // Key equivalents may arrive without a window. Never claim a key from
    // Settings, a local dialog or another app.
    guard e.window == window || (keyboard && e.window == nil) else { return e }
    var m = Input(kind: .move)
    switch e.type {
    case .keyDown, .keyUp, .flagsChanged:
      guard hasKeyboard else { return e }
      m.kind = e.type == .flagsChanged ? .flags : (e.type == .keyDown ? .keyDown : .keyUp)
      m.key = e.keyCode
      if e.type == .keyDown { m.repeated = e.isARepeat }
      if m.kind != .flags {
        let flags = CGEventFlags(rawValue: UInt64(e.modifierFlags.rawValue))
        guard
          appKitKeys.claim(
            m.kind, key: m.key, repeated: m.repeated,
            start: !Appearance.isSettingsShortcut(e)
              && ShortcutRoute.route(
                key: m.key, flags: flags, enabled: Controller.shared.forwardShortcuts) != .local
          )
        else {
          // Drop a repeat that began on another desktop. Unclaimed presses
          // and their releases belong to the local app.
          return m.repeated ? nil : e
        }
      }
    case .mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
      .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .otherMouseDragged,
      .scrollWheel:
      let p = convert(e.locationInWindow, from: nil)
      guard imageRect.width > 0, imageRect.height > 0 else { return e }
      let scrolling = e.type == .scrollWheel
      let button = scrolling ? 0 : e.buttonNumber
      guard imageRect.contains(p) || buttons.contains(button) else { return e }
      place(&m, at: p)
      // These events stop here, so AppKit can miss a change of pointer.
      if let remoteCursor, NSCursor.current !== remoteCursor { remoteCursor.set() }
      m.button = UInt32(clamping: button)
      if scrolling {
        m.readScroll(e)
      } else {
        m.dx = e.deltaX
        m.dy = e.deltaY
        switch e.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
          // The monitor consumes this click before AppKit can activate
          // a windowed viewer that was behind another application.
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
    case .magnify:
      let p = convert(e.locationInWindow, from: nil)
      guard imageRect.contains(p), m.readPinch(e) else { return e }
      place(&m, at: p)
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
  private var hadKeyboard = false
  private lazy var shortcuts = ShortcutTap(
    active: { [weak self] in
      Controller.shared.forwardShortcuts && self?.surface.hasKeyboard == true
    },
    forward: { [weak self] in self?.surface.sendShortcut($0) })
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
    win.title = control ? "Direct Screen Sharing" : "Direct Screen Sharing — View Only"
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
    monitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [weak self] e in
      guard let self else { return e }
      return self.surface.input(e)
    }
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(menuOpened), name: NSMenu.didBeginTrackingNotification, object: nil)
    center.addObserver(
      self, selector: #selector(menuClosed), name: NSMenu.didEndTrackingNotification, object: nil)
    surface.start()
    // A window kept through a reconnect can already have the keyboard.
    refreshKeyboard()
  }

  @objc private func menuOpened() {
    surface.menuDepth += 1
    resignKeyboard()
  }
  @objc private func menuClosed() {
    surface.menuDepth = max(0, surface.menuDepth - 1)
    refreshKeyboard()
  }

  // A Space switch or a permission change need not change the key window.
  // The controller also refreshes this from its existing session timer.
  func refreshKeyboard() {
    guard surface.hasKeyboard else {
      resignKeyboard()
      return
    }
    if !hadKeyboard {
      hadKeyboard = true
      win.makeFirstResponder(surface)
      surface.syncClipboard()
    }
    shortcuts.refresh()
  }
  func resignKeyboard() {
    shortcuts.stop()
    guard hadKeyboard || !surface.buttons.isEmpty else { return }
    hadKeyboard = false
    surface.appKitKeys.reset()
    surface.buttons.removeAll()
    surface.send(Input(kind: .release))
  }
  func windowDidBecomeKey(_ note: Notification) { refreshKeyboard() }
  func windowDidResignKey(_ note: Notification) { resignKeyboard() }
  func windowDidChangeOcclusionState(_ note: Notification) { refreshKeyboard() }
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
    refreshKeyboard()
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
    NotificationCenter.default.removeObserver(self)
    shortcuts.stop()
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
