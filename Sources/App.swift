import AppKit
import CryptoKit
import OSLog
import ServiceManagement

func log(_ text: String) { NSLog("%@", text) }
func report(_ session: Session, _ message: String) {
  DispatchQueue.main.async {
    let c = Controller.shared
    if c.active === session { c.end(message) }
  }
}

// A restrained diagram of the two endpoints, with system colors for light and dark.
final class Devices: NSView {
  let model: String
  let linked: Bool
  init(_ model: String, linked: Bool) {
    self.model = model
    self.linked = linked
    super.init(frame: .zero)
    for (x, symbol) in [(CGFloat(2), MacFamily.current.symbol), (CGFloat(132), model)] {
      let v = NSImageView(frame: NSRect(x: x, y: 8, width: 76, height: 64))
      v.image =
        NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        ?? NSImage(systemSymbolName: "desktopcomputer", accessibilityDescription: nil)
      v.symbolConfiguration = .init(pointSize: 46, weight: .light)
      v.contentTintColor = .labelColor
      v.imageScaling = .scaleProportionallyDown
      addSubview(v)
    }
  }
  required init?(coder: NSCoder) { nil }
  override var intrinsicContentSize: NSSize { NSSize(width: 210, height: 82) }
  override func draw(_ dirtyRect: NSRect) {
    let tint = linked ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor
    let line = NSBezierPath()
    line.move(to: NSPoint(x: 79, y: 35))
    line.line(to: NSPoint(x: 131, y: 35))
    line.lineWidth = 2
    tint.withAlphaComponent(0.42).setStroke()
    line.stroke()
    let dot = NSBezierPath(ovalIn: NSRect(x: 91, y: 21, width: 28, height: 28))
    tint.setFill()
    dot.fill()
    let bolt = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)!
      .withSymbolConfiguration(.init(paletteColors: [.white]))
    bolt?.draw(in: NSRect(x: 99, y: 26, width: 12, height: 18))
  }
}

final class Controller: NSObject, NSApplicationDelegate, NSWindowDelegate {
  static let shared = Controller()
  let window = NSWindow(
    contentRect: NSRect(x: 0, y: 0, width: 462, height: 402),
    styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered,
    defer: false)
  let stack = NSStackView()
  let discovery = Discovery()
  var role = UserDefaults.standard.string(forKey: "role").flatMap(Role.init(rawValue:))
  var choosing = false
  var viewOnly = UserDefaults.standard.bool(forKey: "viewOnly") {
    didSet { UserDefaults.standard.set(viewOnly, forKey: "viewOnly") }
  }
  var lastStep: SetupStep?
  var permissionAttempt: SetupStep?
  var checkedAt = Date.distantPast
  var setupStep: SetupStep {
    guard role == .secondary else { return role == nil ? .choose : .main }
    let screen = CGPreflightScreenCaptureAccess()
    return SetupStep.resolve(
      role: role, viewOnly: viewOnly, screen: screen,
      input: screen && !viewOnly && AXIsProcessTrusted())
  }
  var active: Session?
  var viewer: Viewer?
  var host: Host?
  var generation = 0
  var idle = true
  var previous: Peer?
  var hadLink = false
  var request: Peer?
  let store = PairStore()
  var pairing: Pairing?
  var blocked = false
  var recovery = Recovery()
  @MainActor lazy var appearance = Appearance()
  var settingsWindow: SettingsWindow?
  var statusItem: NSStatusItem?
  var updates: Updates?
  var relaunch = RelaunchState.consume()
  var sleeping = false
  var reconnectWindow: NSWindow?
  var reconnectDeadline: TimeInterval?
  var displayDeadline: TimeInterval?
  var sessionActivity: NSObjectProtocol?
  var hiddenViewer = false
  var viewerMode = ViewerMode()
  private var lastLocalApp: NSRunningApplication?
  var control = NSButton(
    checkboxWithTitle: String(localized: "Allow keyboard and mouse"), target: nil, action: nil)
  var alertText: String?
  var configuring = false

  var started = Date()
  var waiting = false
  func applicationWillFinishLaunching(_ notification: Notification) {
    rememberLocalApp(NSWorkspace.shared.frontmostApplication)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(appActivated), name: NSWorkspace.didActivateApplicationNotification,
      object: nil)
    // Start as an agent so Launch Services never adds a hidden Dock icon
    // back on reopen. Promote to a normal app by default.
    if appearance.showInDock { NSApp.setActivationPolicy(.regular) }
  }
  func applicationDidFinishLaunching(_ notification: Notification) {
    let bar = NSMenu()
    func submenu(_ title: String) -> NSMenu {
      let menu = NSMenu(title: title)
      let root = NSMenuItem()
      root.submenu = menu
      bar.addItem(root)
      return menu
    }
    let main = submenu("Direct Screen Sharing")
    main.addItem(
      withTitle: String(localized: "Settings…"), action: #selector(showSettings),
      keyEquivalent: ","
    )
    .target = self
    main.addItem(.separator())
    updates = Updates(
      canRestart: { [weak self] in self?.safeToRestart ?? false },
      saveState: { [weak self] in self?.prepareForUpdate() })
    updates?.addItems(to: main)
    if updates != nil { main.addItem(.separator()) }
    main.addItem(
      withTitle: String(localized: "Change Mac Role…"), action: #selector(choose),
      keyEquivalent: ""
    ).target = self
    main.addItem(
      withTitle: String(localized: "Forget Mac…"), action: #selector(forget),
      keyEquivalent: ""
    )
    .target = self
    main.addItem(.separator())
    main.addItem(
      withTitle: String(localized: "Quit Direct Screen Sharing"),
      action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q")
    let view = submenu(String(localized: "Window"))
    view.addItem(
      withTitle: String(localized: "Toggle Full Screen"),
      action: #selector(NSWindow.toggleFullScreen(_:)),
      keyEquivalent: "f"
    ).keyEquivalentModifierMask = [.command, .control]
    view.addItem(
      withTitle: String(localized: "Close"),
      action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
    NSApp.mainMenu = bar
    window.title = "Direct Screen Sharing"
    window.isRestorable = false
    window.titleVisibility = .hidden
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.center()
    window.isMovableByWindowBackground = true
    stack.orientation = .vertical
    stack.alignment = .centerX
    stack.spacing = 14
    stack.translatesAutoresizingMaskIntoConstraints = false
    let content = window.contentView!
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      stack.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: 5),
      stack.widthAnchor.constraint(equalToConstant: 402),
    ])
    appearance.didChange = { [weak self] in self?.applyAppearance() }
    applyAppearance()
    restorePairing()
    if pairing != nil {
      hiddenViewer = relaunch?.hidden ?? false
      viewerMode = ViewerMode(restoring: relaunch?.fullscreen)
    }
    if CommandLine.arguments.contains("--window") { viewerMode = ViewerMode(restoring: false) }
    if !blocked {
      registerLogin()
      if role == nil { choose() } else { home() }
      if appearance.bothHidden && relaunch == nil && !configuring && userOpenedApp {
        showSettings()
      } else if pairing == nil || configuring || (relaunch == nil && NSApp.isActive) {
        showApp()
      }
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(screenAsleep), name: NSWorkspace.screensDidSleepNotification,
      object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(screenAwake), name: NSWorkspace.screensDidWakeNotification,
      object: nil)
    NSWorkspace.shared.notificationCenter.addObserver(
      self, selector: #selector(sessionAvailable),
      name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
    let timer = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in self?.tick() }
    RunLoop.main.add(timer, forMode: .common)

  }
  func reset() {
    window.defaultButtonCell = nil
    for v in stack.arrangedSubviews {
      stack.removeArrangedSubview(v)
      v.removeFromSuperview()
    }
  }
  func label(_ text: String, size: CGFloat = 14, bold: Bool = false) -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: text)
    field.preferredMaxLayoutWidth = 360
    field.alignment = .center
    field.font = .systemFont(ofSize: size, weight: bold ? .semibold : .regular)
    field.textColor = bold ? .labelColor : .secondaryLabelColor
    field.widthAnchor.constraint(equalToConstant: 360).isActive = true
    stack.addArrangedSubview(field)
    return field
  }
  func heading(_ title: String, _ detail: String, model: String? = nil, linked: Bool = true) {
    reset()
    if let model { stack.addArrangedSubview(Devices(model, linked: linked)) }
    let h = label(title, size: 25, bold: true)
    h.maximumNumberOfLines = 2
    h.lineBreakMode = .byTruncatingTail
    stack.setCustomSpacing(7, after: h)
    let info = label(detail)
    stack.setCustomSpacing(22, after: info)
  }
  @discardableResult func button(_ title: String, _ action: Selector, primary: Bool = false)
    -> NSButton
  {
    let b = NSButton(title: title, target: self, action: action)
    b.bezelStyle = .rounded
    b.controlSize = .large
    if primary {
      b.keyEquivalent = "\r"
      b.widthAnchor.constraint(greaterThanOrEqualToConstant: 172).isActive = true
    }
    return b
  }
  func row(_ buttons: [NSButton]) {
    let r = NSStackView(views: buttons)
    r.spacing = 10
    stack.addArrangedSubview(r)
  }
  func link(_ title: String, _ action: Selector) {
    let b = button(title, action)
    b.isBordered = false
    b.contentTintColor = .linkColor
    b.font = .systemFont(ofSize: 13)
    stack.addArrangedSubview(b)
  }
  @MainActor @objc func choose() {
    guard idle else { return }
    if pairing != nil {
      forget()
      guard pairing == nil else { return }
    }
    showRoleChoice()
  }
  private func showRoleChoice() {
    permissionAttempt = nil
    discovery.reset()
    choosing = true
    configuring = false
    heading(
      String(localized: "Which Mac is this?"),
      String(localized: "The app opens at login and reconnects automatically.")
    )
    stack.addArrangedSubview(RoleButton(.main, target: self, action: #selector(selectRole(_:))))
    stack.addArrangedSubview(
      RoleButton(.secondary, target: self, action: #selector(selectRole(_:))))
  }
  @objc func selectRole(_ sender: RoleButton) {
    role = sender.role
    viewOnly = false
    UserDefaults.standard.set(sender.role.rawValue, forKey: "role")
    UserDefaults.standard.synchronize()
    registerLogin()
    home()
  }
  @objc func home() {
    idle = true
    configuring = false
    alertText = nil
    waiting = false
    choosing = false
    guard let role else {
      showRoleChoice()
      return
    }
    previous = discovery.peer
    hadLink = discovery.available
    let step = setupStep
    lastStep = step
    Logger().notice("Setup step: \(step.rawValue,privacy:.public)")
    if step == .screen || step == .input {
      configuring = true
      drawPermissions(step)
      return
    }
    permissionAttempt = nil
    if let pairing {
      if recovery.paused {
        heading(
          String(localized: "Sharing paused"),
          String(localized: "This Mac is still paired."),
          model: previous?.info.model ?? "desktopcomputer", linked: false)
        row([
          button(String(localized: "Resume"), #selector(togglePause), primary: true)
        ])
      } else if let peer = previous, peer.info.key != pairing.remoteKey {
        heading(
          String(localized: "Different Mac detected"),
          String(
            localized:
              "The connected Mac doesn’t match the saved pairing. To switch Macs, forget the old pairing first."
          ),
          model: peer.info.model, linked: false)
      } else {
        heading(
          previous?.info.name ?? String(localized: "Waiting for your Mac"),
          previous == nil
            ? String(localized: "Sharing resumes automatically when the two Macs are connected.")
            : role == .main
              ? (previous?.info.ready == true
                ? String(localized: "Reconnecting over Thunderbolt…")
                : String(localized: "Waiting for the Secondary Mac…"))
              : String(localized: "Paired. This Mac is ready to share."),
          model: previous?.info.model ?? "desktopcomputer", linked: previous != nil)
        row([button(String(localized: "Pause"), #selector(togglePause))])
      }
      link(String(localized: "Forget Mac…"), #selector(forget))
      return
    }
    if let peer = previous, peer.info.role == role {
      heading(
        String(localized: "Both Macs are set as \(role.title)"),
        String(localized: "Change the role on one Mac. The Main Mac controls the Secondary Mac."),
        model: peer.info.model)
    } else if role == .main {
      if let peer = previous {
        if peer.info.ready {
          heading(
            peer.info.name,
            String(localized: "Pair once to connect automatically over Thunderbolt."),
            model: peer.info.model)
          row([button(String(localized: "Connect"), #selector(join), primary: true)])
        } else {
          heading(
            String(localized: "Finish setup on the other Mac"),
            String(
              localized:
                "Allow screen sharing on \(peer.info.name). This window will update automatically."),
            model: peer.info.model)
        }
      } else {
        heading(
          hadLink
            ? String(localized: "Looking for your other Mac…")
            : String(localized: "Connect your Macs"),
          hadLink
            ? String(
              localized: "Open Direct Screen Sharing on the other Mac and choose Secondary Mac.")
            : String(localized: "Connect both Macs with a Thunderbolt cable."),
          model: "desktopcomputer", linked: false
        )
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        stack.addArrangedSubview(spinner)
      }
    } else {
      let detail: String
      if let peer = previous {
        detail = String(localized: "Click Connect on \(peer.info.name) to view this screen.")
      } else {
        detail = String(
          localized: "Open Direct Screen Sharing on the other Mac and choose Main Mac.")
      }
      heading(
        String(localized: "Ready to share"), detail,
        model: previous?.info.model ?? "laptopcomputer", linked: previous != nil)

      if viewOnly {
        link(String(localized: "Enable keyboard and mouse"), #selector(enableControl))
      }
    }
    link(String(localized: "\(role.title)  ·  Change Role…"), #selector(choose))
  }
  @objc func enableControl() {
    viewOnly = false
    home()
  }
  @objc func onlyView() {
    viewOnly = true
    home()
  }
  func drawPermissions(_ step: SetupStep) {
    let isScreen = step == .screen
    let attempted = permissionAttempt == step
    let headingText =
      isScreen
      ? String(localized: "Share this screen")
      : String(localized: "Use your keyboard and mouse")
    let detail =
      isScreen
      ? String(localized: "Allow Screen Recording so your Main Mac can see this desktop.")
      : String(
        localized: "Allow Accessibility so you can click, scroll and type from your Main Mac.")
    let symbol = isScreen ? "rectangle.on.rectangle" : "keyboard"
    reset()
    let image = NSImageView()
    image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    image.symbolConfiguration = .init(pointSize: 42, weight: .regular)
    image.contentTintColor = .controlAccentColor
    stack.addArrangedSubview(image)
    _ = label(headingText, size: 22, bold: true)
    let help = label(
      attempted
        ? String(
          localized:
            "Turn on Direct Screen Sharing in System Settings. If macOS asks, choose Quit & Reopen. We’ll pick up here."
        )
        : detail)
    stack.setCustomSpacing(20, after: help)
    let title =
      attempted
      ? String(localized: "Open System Settings")
      : (isScreen
        ? String(localized: "Allow Screen Recording")
        : String(localized: "Allow Accessibility"))
    row([button(title, #selector(requestPermission), primary: true)])
    if !isScreen && pairing == nil {
      link(String(localized: "View only instead"), #selector(onlyView))
    }
    link(String(localized: "\(Role.secondary.title)  ·  Change Role…"), #selector(choose))
  }
  @objc func requestPermission() {
    let step = setupStep
    guard configuring, step == .screen || step == .input else {
      home()
      return
    }
    if permissionAttempt == step {
      let pane = step == .screen ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
      NSWorkspace.shared.open(
        URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)!)
      return
    }
    permissionAttempt = step
    drawPermissions(step)
    // Let macOS show its consent dialog. Opening another pane at the same
    // time can cover that dialog on a headless Mac.
    if step == .screen {
      _ = CGRequestScreenCaptureAccess()
    } else {
      _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
    refreshAccess()
  }
  func refreshAccess() {
    guard !blocked, idle, !choosing, role == .secondary else { return }
    checkedAt = Date()
    let current = setupStep
    if current != lastStep {
      permissionAttempt = nil
      home()
      if configuring && pairing != nil { window.makeKeyAndOrderFront(nil) }
    }
  }
  func applicationDidBecomeActive(_ note: Notification) {
    refreshAccess()
    viewer?.restoreKeyboardFocus()
  }
  func applicationDidResignActive(_ note: Notification) { viewer?.surface.releaseInput() }
  // A manual launch is also the way back into Settings with both icons hidden.
  // Keep login and update launches quiet.
  @MainActor private var userOpenedApp: Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
      event.eventID == kAEOpenApplication
    else { return false }
    let reason = event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
    return reason != keyAELaunchedAsLogInItem && reason != keyAELaunchedAsServiceItem
  }

  // Finder and Spotlight can also reopen a running app. Only the Dock
  // should turn a forwarded click into a request to switch desktops.
  @MainActor private var reopenedFromDock: Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
      let pid = event.attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value, pid > 0
    else { return false }
    return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.dock"
  }

  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    if appearance.bothHidden {
      showSettings()
    } else if appearance.showInDock, !waiting, let host, reopenedFromDock,
      host.returnToMainMac()
    {
      // Don't leave our own app focused on the shared desktop.
      DispatchQueue.main.async { self.restoreLocalApp() }
    } else {
      showApp()
    }
    return false
  }

  @MainActor @objc private func appActivated(_ notification: Notification) {
    rememberLocalApp(
      notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
  }

  @MainActor private func rememberLocalApp(_ app: NSRunningApplication?) {
    guard let app, app.activationPolicy == .regular, app != .current else { return }
    lastLocalApp = app
  }

  @MainActor private func restoreLocalApp() {
    guard NSApp.isActive else { return }
    if let target = lastLocalApp, !target.isTerminated, !target.isHidden {
      NSApp.yieldActivation(to: target)
      if target.activate(from: .current, options: []) { return }
    }
    // The previous app may have quit while the viewer was in front.
    NSApp.hide(nil)
  }

  @MainActor func handleDockReturn(_ id: UInt16, from session: Session) {
    guard active === session, let viewer, viewer.surface.session === session,
      viewer.surface.canControl, viewer.surface.dockClick.take(matching: id) != nil,
      !waiting, !sleeping, !hiddenViewer, !viewer.changingMode,
      viewer.win.isKeyWindow, viewer.win.isOnActiveSpace, viewer.surface.buttons.isEmpty,
      NSApp.modalWindow == nil
    else { return }
    restoreLocalApp()
  }

  @objc func showApp() {
    NSApp.activate(ignoringOtherApps: true)
    relaunch = nil
    hiddenViewer = false
    if let viewer, !waiting {
      if viewer.win.isMiniaturized { viewer.win.deminiaturize(nil) }
      viewer.win.makeKeyAndOrderFront(nil)
      viewer.win.makeFirstResponder(viewer.surface)
      viewer.surface.needsLayout = true
      viewer.surface.layoutSubtreeIfNeeded()
      viewerMode.restore()
      restoreViewerMode()
    } else if let reconnectWindow {
      reconnectWindow.makeKeyAndOrderFront(nil)
    } else {
      refreshAccess()
      window.makeKeyAndOrderFront(nil)
    }
  }
  @MainActor @objc func sessionAvailable() {
    if blocked { retryKey() } else { refreshAccess() }
  }
  @MainActor @objc func wake() {
    discovery.reset()
    if blocked {
      retryKey()
      return
    }
    if !idle { end(nil) }
    recovery.connected()
  }
  func tick() {
    expireReconnectState()
    guard !blocked, !choosing, let role else { return }
    if Date().timeIntervalSince(checkedAt) > 0.75 { refreshAccess() }
    do { try discovery.poll(role, ready: !configuring && !recovery.paused) } catch {
      discovery.reset()
      if !idle {
        end(String(localized: "Thunderbolt disconnected."))
        return
      }
    }
    if !idle {
      restoreViewerMode()
      viewer?.reportActivity(away: viewerAway)
      // TCP keepalives detect a lost cable even when the desktop is still.
      // Discovery packets can be delayed while either app is in the background.
      if host?.stalled == true {
        end(String(localized: "The viewer stopped responding."))
        return
      }
      if waiting && Date().timeIntervalSince(started) > (pairing == nil ? 120 : 20) {
        end(String(localized: "The request timed out."))
      }
      return
    }
    if configuring || recovery.paused {
      _ = discovery.incoming()
      return
    }
    if role == .secondary, let (wire, peer) = discovery.incoming(), peer.info.role == .main {
      if let pairing, !pairing.matches(peer.info.key, role: role) {
        wire.stop()
        return
      }
      begin(peer, incoming: wire)
      return
    }
    if role == .main, recovery.shouldResume(pair: pairing, peer: discovery.peer, at: Date()),
      let current = discovery.peer
    {
      begin(current, incoming: nil)
      return
    }
    if alertText == nil && (previous != discovery.peer || hadLink != discovery.available) { home() }
  }
  @objc func join() {
    guard idle, pairing == nil, let peer = discovery.peer, role?.canView(peer.info.role) == true,
      peer.info.ready
    else {
      home()
      return
    }
    begin(peer, incoming: nil)
  }
  func begin(_ peer: Peer, incoming: Wire?) {
    idle = false
    waiting = true
    started = Date()
    sessionActivity = ProcessInfo.processInfo.beginActivity(
      options: .userInitiatedAllowingIdleSystemSleep, reason: "Direct screen sharing session")
    request = peer
    generation += 1
    let token = generation
    let identity = discovery.identity
    let endpoint = discovery.endpoint
    let v2 = peer.info.tileVersion == 2
    let rate: Int
    if incoming == nil {
      let screen = reconnectWindow?.screen ?? Viewer.targetScreen
      let hz = screen?.maximumFramesPerSecond ?? 60
      rate = v2 ? CaptureRate.preferred(for: hz) : hz
    } else {
      rate = v2 ? 240 : 120
    }
    let offer = peer.info.tiles == 1 ? rate : nil
    if incoming == nil {
      heading(String(localized: "Connecting…"), peer.info.name, model: peer.info.model)
      row([button(String(localized: "Cancel"), #selector(cancel))])
    }
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let wire = try incoming ?? Wire.connect(on: endpoint, to: peer.ip)
        let session = try Session(
          wire, identity: identity, peer: peer.info.key, host: incoming != nil, offerRate: offer,
          offerResiduals: v2)
        DispatchQueue.main.async {
          guard self.generation == token else {
            wire.stop()
            return
          }
          self.active = session
          if incoming != nil {
            self.ask(peer, session)
          } else {
            self.waitForApproval(peer, session)
          }
        }
      } catch {
        DispatchQueue.main.async {
          if self.generation == token {
            self.end(String(localized: "Couldn’t verify the other Mac. Try again."))
          }
        }
      }
    }
  }
  @MainActor func ask(_ peer: Peer, _ session: Session) {
    if let pairing {
      guard pairing.matches(peer.info.key, role: .secondary), CGPreflightScreenCaptureAccess(),
        !pairing.control || (!viewOnly && AXIsProcessTrusted())
      else {
        end(nil)
        return
      }
      startSharing(session, with: peer, control: pairing.control)
      return
    }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    heading(
      String(localized: "Pair with this Mac?"),
      String(
        localized:
          "\(peer.info.name) will be able to reconnect and access this Mac automatically whenever both apps are running over Thunderbolt.",
        comment: "Explain persistent access to the Mac requesting pairing.")
    )
    control.state = viewOnly ? .off : .on
    control.isEnabled = !viewOnly
    stack.addArrangedSubview(control)
    row([
      button(String(localized: "Decline"), #selector(cancel)),
      button(String(localized: "Pair & Allow"), #selector(allow)),
    ])
  }
  @MainActor @objc func allow() {
    guard let session = active, let peer = request, waiting else { return }
    let enabled = control.state == .on
    guard CGPreflightScreenCaptureAccess(), !enabled || AXIsProcessTrusted() else {
      end(String(localized: "Set up permissions on this Mac, then reconnect."))
      home()
      return
    }
    guard savePair(peer, control: enabled) else { return }
    if !enabled { viewOnly = true }
    startSharing(session, with: peer, control: enabled)
  }
  @MainActor func startSharing(_ session: Session, with peer: Peer, control: Bool) {
    waiting = false
    recovery.connected()
    heading(
      control
        ? String(localized: "Sharing with control")
        : String(localized: "Sharing for viewing"),
      String(localized: "The other Mac is connected over Thunderbolt."),
      model: peer.info.model)
    row([button(String(localized: "Pause Sharing"), #selector(togglePause))])
    window.orderOut(nil)
    do { try session.send(Data([control ? 1 : 0])) } catch {
      end(String(localized: "The viewer disconnected."))
      return
    }
    appearance.connected(to: peer.info, pairing: pairing)
    displayDeadline = nil
    host = Host(session: session, control: control)
    updateStatusIcon()
    host?.run()
  }
  func waitForApproval(_ peer: Peer, _ session: Session) {
    heading(
      pairing == nil
        ? String(localized: "Waiting for approval")
        : String(localized: "Reconnecting…"),
      pairing == nil
        ? String(localized: "Click Pair & Allow on \(peer.info.name).") : peer.info.name,
      model: peer.info.model)
    row([button(String(localized: "Cancel"), #selector(cancel))])
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let answer = try session.receive(limit: 1)
        guard answer == Data([0]) || answer == Data([1]) else { throw Fault.invalid }
        DispatchQueue.main.async {
          guard self.active === session else { return }
          guard self.savePair(peer, control: answer == Data([1])) else { return }
          self.appearance.connected(to: peer.info, pairing: self.pairing)
          self.heading(
            String(localized: "Opening display…"), peer.info.name,
            model: peer.info.model)
          self.row([self.button(String(localized: "Cancel"), #selector(self.cancel))])
          do {
            self.viewer = try Viewer(
              session, control: answer == Data([1]), reusing: self.reconnectWindow)
            self.reconnectWindow = nil
            self.reconnectDeadline = nil
          } catch {
            self.end(error.localizedDescription)
          }
        }
      } catch {
        report(
          session,
          String(
            localized: "The other Mac ended the request. Check sharing permissions and try again."))
      }
    }
  }
  @objc func cancel() {
    if pairing != nil { setPaused(true) }
    end(nil)
  }
  func end(_ message: String?) {
    generation += 1
    if let sessionActivity { ProcessInfo.processInfo.endActivity(sessionActivity) }
    sessionActivity = nil
    let old = active
    active = nil
    old?.wire.stop()
    let reconnecting = pairing != nil && !recovery.paused
    if let host {
      host.stop(keepDisplay: reconnecting)
      if reconnecting {
        displayDeadline = ProcessInfo.processInfo.systemUptime + Self.reconnectGrace
      }
    }
    host = nil
    if let viewer, reconnecting, viewer.win.isVisible, !hiddenViewer {
      keepWindow(viewer)
    } else {
      viewer?.stop()
    }
    viewer = nil
    request = nil
    updateStatusIcon()
    if pairing != nil {
      recovery.retry(after: Date())
      home()
      if configuring { window.makeKeyAndOrderFront(nil) }
      return
    }
    home()
    if let message {
      alertText = message
      heading(
        String(localized: "Disconnected"), message, model: "desktopcomputer",
        linked: false)
      row([button(String(localized: "Done"), #selector(home), primary: true)])
    }
    window.makeKeyAndOrderFront(nil)
  }
  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if sender === reconnectWindow {
      hiddenViewer = true
    }
    if waiting && pairing == nil { cancel() }
    sender.orderOut(nil)
    return false
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
  func applicationWillTerminate(_ note: Notification) {
    generation += 1
    active?.wire.stop()
    host?.stop()
    viewer?.stop()
    discardReconnectState()
  }
}
@main struct App {
  static func main() {
    let app = NSApplication.shared
    app.delegate = Controller.shared
    app.run()
  }
}
