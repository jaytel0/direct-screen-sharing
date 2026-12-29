import AppKit

extension Controller {
  // Keep both ends in place while Thunderbolt renegotiates its link and
  // self-assigned address. A real cable interruption can exceed a minute.
  static let reconnectGrace: TimeInterval = 120

  @objc func screenAsleep() {
    sleeping = true
    viewer?.surface.releaseInput()
  }
  @objc func screenAwake() { sleeping = false }

  func restoreViewerMode() {
    guard let viewer, !waiting, !sleeping, !hiddenViewer, settingsWindow?.isKeyWindow != true
    else { return }
    let window = viewer.win
    let available =
      window.isVisible && !window.isMiniaturized && window.screen != nil
      && !viewer.changingMode
    if viewerMode.shouldEnter(
      at: ProcessInfo.processInfo.systemUptime, available: available,
      alreadyFull: window.styleMask.contains(.fullScreen))
    {
      window.toggleFullScreen(nil)
    }
  }

  var viewerAway: Bool {
    guard let viewer, !waiting, viewer.surface.buttons.isEmpty else { return false }
    if sleeping || hiddenViewer || viewer.win.isMiniaturized { return true }
    return !viewer.win.isOnActiveSpace || !viewer.win.occlusionState.contains(.visible)
  }

  var safeToRestart: Bool {
    guard !waiting, !blocked, !choosing, !configuring, reconnectWindow == nil,
      !window.isKeyWindow, settingsWindow?.isKeyWindow != true, NSEvent.pressedMouseButtons == 0
    else { return false }
    if let host {
      return host.control.keys.isEmpty && host.control.buttons.isEmpty
        && host.viewerActivity.isAway(at: ProcessInfo.processInfo.systemUptime)
    }
    if let viewer {
      guard viewerAway else { return false }
      if hiddenViewer || viewer.win.isMiniaturized || sleeping { return true }
      // Recreating a full-screen Space can switch desktops. Leave the
      // main Mac alone while the user is working in another app.
      let events: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel]
      return events.allSatisfy {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) > 120
      }
    }
    return idle
  }

  func prepareForUpdate() {
    let win = viewer?.win ?? reconnectWindow
    RelaunchState(
      time: Date(), hidden: hiddenViewer || win?.isMiniaturized == true,
      fullscreen: viewerMode.fullscreen,
      background: !NSApp.isActive
    ).save()
  }

  // Keep the viewer's existing Space during a brief restart of the host.
  // Cover the last desktop and remove the input monitor immediately.
  func keepWindow(_ old: Viewer) {
    let win = old.win
    old.stop(keepingWindow: true)
    let cover = NSView(frame: win.contentLayoutRect)
    cover.wantsLayer = true
    cover.layer?.backgroundColor = NSColor.black.cgColor
    let label = NSTextField(labelWithString: String(localized: "Reconnecting…"))
    label.textColor = .lightGray
    label.font = .systemFont(ofSize: 17, weight: .medium)
    label.translatesAutoresizingMaskIntoConstraints = false
    cover.addSubview(label)
    NSLayoutConstraint.activate([
      label.centerXAnchor.constraint(equalTo: cover.centerXAnchor),
      label.centerYAnchor.constraint(equalTo: cover.centerYAnchor),
    ])
    win.contentView = cover
    win.delegate = self
    reconnectWindow = win
    reconnectDeadline = ProcessInfo.processInfo.systemUptime + Self.reconnectGrace
  }

  func expireReconnectState() {
    let now = ProcessInfo.processInfo.systemUptime
    if let deadline = reconnectDeadline, now >= deadline {
      releaseWindow()
    }
    if let deadline = displayDeadline, now >= deadline {
      releaseDisplay()
      displayDeadline = nil
    }
  }

  private func releaseWindow() {
    reconnectWindow?.delegate = nil
    reconnectWindow?.close()
    reconnectWindow = nil
    reconnectDeadline = nil
  }

  func discardReconnectState() {
    releaseWindow()
    if displayDeadline != nil {
      releaseDisplay()
      displayDeadline = nil
    }
  }
}
