import AppKit
import CryptoKit
import OSLog
import ServiceManagement

extension Controller: NSMenuDelegate {
  @MainActor @objc func showSettings() {
    if settingsWindow == nil {
      settingsWindow = SettingsWindow(appearance: appearance) { [weak self] in
        self?.settingsWindow?.orderOut(nil)
        self?.showApp()
      }
    }
    NSApp.activate(ignoringOtherApps: true)
    settingsWindow?.makeKeyAndOrderFront(nil)
  }

  @MainActor func applyAppearance() {
    let policy: NSApplication.ActivationPolicy = appearance.showInDock ? .regular : .accessory
    if NSApp.activationPolicy() != policy {
      let wasEditing = settingsWindow?.isKeyWindow == true
      guard NSApp.setActivationPolicy(policy) else {
        appearance.showInDock = NSApp.activationPolicy() == .regular
        return
      }
      // Demoting a regular app makes macOS deactivate it asynchronously.
      // Keep Settings in front only if the user is still editing it.
      if wasEditing && policy == .accessory {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
          guard let self, !self.appearance.showInDock, !NSApp.isActive,
            self.settingsWindow?.isVisible == true
          else { return }
          self.showSettings()
        }
      }
    }
    if appearance.showInDock {
      let icon = appearance.resolvedIcon
      NSApp.applicationIconImage = icon == .original ? nil : icon.image
    }
    if appearance.showInMenuBar {
      if statusItem == nil { installMenu() }
    } else if let statusItem {
      NSStatusBar.system.removeStatusItem(statusItem)
      self.statusItem = nil
    }
  }

  func updateStatusIcon() {
    statusItem?.button?.image = NSImage(
      systemSymbolName: host == nil ? "rectangle.on.rectangle" : "rectangle.on.rectangle.fill",
      accessibilityDescription: host == nil ? "Direct Screen Sharing" : "Sharing screen")
  }

  private func installMenu() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    item.button?.toolTip = "Direct Screen Sharing"
    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu
    statusItem = item
    updateStatusIcon()
  }
  @MainActor func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
    let menu = NSMenu()
    populateMenu(menu, inDock: true)
    return menu
  }
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    populateMenu(menu, inDock: false)
  }
  @MainActor private func populateMenu(_ menu: NSMenu, inDock: Bool) {
    func add(_ title: String, _ selector: Selector) {
      menu.addItem(withTitle: title, action: selector, keyEquivalent: "").target = self
    }
    add(viewer == nil ? "Open Direct Screen Sharing" : "Show Remote Desktop", #selector(showApp))
    if pairing != nil {
      add(recovery.paused ? "Resume" : "Pause", #selector(togglePause))
      add("Forget Mac…", #selector(forget))
    }
    if role == .main, pairing?.control == true {
      add("Forward App Shortcuts", #selector(toggleShortcuts))
      menu.items.last?.state = forwardShortcuts ? .on : .off
      menu.items.last?.toolTip =
        "Send app shortcuts to the Secondary Mac while the remote desktop has keyboard focus."
      if forwardShortcuts && !AXIsProcessTrusted() {
        add("Allow Global Shortcuts…", #selector(allowShortcuts))
      }
    }
    menu.addItem(.separator())
    add("Settings…", #selector(showSettings))
    let status = SMAppService.mainApp.status
    if status == .requiresApproval {
      add("Approve Login Item…", #selector(loginSettings))
    } else {
      add("Open at Login", #selector(toggleLogin))
      menu.items.last?.state = status == .enabled ? .on : .off
    }
    if idle && !blocked { add("Change Mac Role…", #selector(choose)) }
    if let updates {
      menu.addItem(.separator())
      updates.addItems(to: menu)
    }
    if !inDock {
      menu.addItem(.separator())
      add("Quit Direct Screen Sharing", #selector(quit))
    }
  }
  @objc func toggleShortcuts() { forwardShortcuts.toggle() }

  // Ordinary key equivalents such as Command-Q work without Accessibility.
  // Ask only on request, when the user wants global hotkeys as well.
  @objc func allowShortcuts() {
    guard !AXIsProcessTrusted() else { return }
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    if let settings = URL(
      string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    {
      NSWorkspace.shared.open(settings)
    }
  }
  @objc func quit() { NSApp.terminate(nil) }
  @objc func loginSettings() { SMAppService.openSystemSettingsLoginItems() }
  func registerLogin() {
    guard role != nil, !UserDefaults.standard.bool(forKey: "loginOptOut") else { return }
    let app = SMAppService.mainApp
    if app.status == .notRegistered || app.status == .notFound {
      do { try app.register() } catch {
        Logger().error(
          "Login registration failed with code \((error as NSError).code,privacy:.public)")
      }
    }
    Logger().notice("Login item status \(app.status.rawValue,privacy:.public)")
  }
  @objc func toggleLogin() {
    let app = SMAppService.mainApp
    do {
      if app.status == .enabled {
        try app.unregister()
        UserDefaults.standard.set(true, forKey: "loginOptOut")
      } else {
        UserDefaults.standard.set(false, forKey: "loginOptOut")
        try app.register()
        if app.status == .requiresApproval { loginSettings() }
      }
    } catch { loginSettings() }
  }
  @objc func togglePause() {
    setPaused(!recovery.paused)
    if !idle { end(nil) } else { home() }
  }
  func setPaused(_ paused: Bool) {
    recovery.paused = paused
    if paused { discardReconnectState() }
    UserDefaults.standard.set(paused, forKey: "paused")
    if !paused { recovery.connected() }
  }
  @MainActor func restorePairing() {
    do {
      pairing = try store.load()
      if let pairing {
        discovery.identity = try Curve25519.KeyAgreement.PrivateKey(
          rawRepresentation: pairing.privateKey)
        role = pairing.role
        viewOnly = !pairing.control
        recovery.paused = UserDefaults.standard.bool(forKey: "paused")
      } else {
        appearance.forgetPairedMac()
      }
      blocked = false
    } catch { keychainError() }
  }
  func keychainError() {
    blocked = true
    discovery.reset()
    heading(
      "Unlock your pairing",
      "Direct Screen Sharing couldn’t access its key in the login Keychain. Unlock it, then try again."
    )
    row([button("Try Again", #selector(retryKey), primary: true)])
    window.makeKeyAndOrderFront(nil)
  }
  @MainActor @objc func retryKey() {
    restorePairing()
    if !blocked {
      registerLogin()
      home()
    }
  }
  func savePair(_ peer: Peer, control: Bool) -> Bool {
    guard let role else { return false }
    if let pairing {
      return pairing.matches(peer.info.key, role: role) && pairing.control == control
    }
    let value = Pairing(
      role: role, privateKey: discovery.identity.rawRepresentation, remoteKey: peer.info.key,
      control: control)
    do {
      try store.save(value)
      pairing = value
      return true
    } catch {
      end(nil)
      keychainError()
      return false
    }
  }
  @MainActor @objc func forget() {
    guard pairing != nil else { return }
    NSApp.activate(ignoringOtherApps: true)
    let a = NSAlert()
    a.messageText = "Forget this Mac?"
    a.informativeText =
      "Sharing will stop. Forget the pairing on both Macs before setting up again."
    a.addButton(withTitle: "Cancel")
    a.addButton(withTitle: "Forget Mac")
    guard a.runModal() == .alertSecondButtonReturn else { return }
    setPaused(true)
    if !idle { end(nil) }
    do { try store.remove() } catch {
      keychainError()
      return
    }
    pairing = nil
    appearance.forgetPairedMac()
    discovery.reset()
    discovery.identity = Curve25519.KeyAgreement.PrivateKey()
    recovery = Recovery()
    setPaused(false)
    home()
  }
}
