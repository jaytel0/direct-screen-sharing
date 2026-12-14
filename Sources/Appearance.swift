import AppKit
import Observation

enum DockIcon: String, CaseIterable {
  case original = "App"
  case studioDisplay = "StudioDisplay"
  case macMini = "MacMini"
  case iMac
  case macBook = "MacBook"

  var title: String {
    switch self {
    case .original: NSLocalizedString("Original", comment: "")
    case .studioDisplay: "Studio Display"
    case .macMini: "Mac mini"
    case .iMac, .macBook: rawValue
    }
  }

  // Always load the original from the signed bundle. The running app's
  // applicationIconImage may already be one of the alternate designs.
  var image: NSImage? { NSImage(named: rawValue) }
}

// Appearance belongs to this Mac, independently of its role or paired device.
@MainActor @Observable final class Appearance {
  private let defaults: UserDefaults
  @ObservationIgnored var didChange: (() -> Void)?

  var showInDock: Bool {
    didSet {
      guard showInDock != oldValue else { return }
      defaults.set(showInDock, forKey: "showInDock")
      didChange?()
    }
  }
  var showInMenuBar: Bool {
    didSet {
      guard showInMenuBar != oldValue else { return }
      defaults.set(showInMenuBar, forKey: "showInMenuBar")
      didChange?()
    }
  }
  // A missing preference means Automatic. Explicit choices from 0.4.0
  // remain pinned, including a deliberate choice of the original icon.
  var icon: DockIcon? {
    didSet {
      guard icon != oldValue else { return }
      defaults.set(icon?.rawValue, forKey: "dockIcon")
      didChange?()
    }
  }
  private var pairedFamily: MacFamily?

  var automatic: Bool {
    get { icon == nil }
    set { icon = newValue ? nil : resolvedIcon }
  }

  var resolvedIcon: DockIcon {
    if let icon { return icon }
    switch pairedFamily {
    case .macMini: return .macMini
    case .macBook: return .macBook
    case .iMac: return .iMac
    case .other, nil: return .original
    }
  }

  var bothHidden: Bool { !showInDock && !showInMenuBar }

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    showInDock = defaults.object(forKey: "showInDock") as? Bool ?? true
    showInMenuBar = defaults.object(forKey: "showInMenuBar") as? Bool ?? true
    icon = defaults.string(forKey: "dockIcon").flatMap(DockIcon.init(rawValue:))
    pairedFamily = defaults.string(forKey: "pairedMacFamily").flatMap(MacFamily.init(rawValue:))
  }

  // Called only after session authentication and approval. Discovery alone
  // must never change the Dock. Keep this choice through sleep and unplugging.
  func connected(to peer: Beacon, pairing: Pairing?) {
    guard let pairing, peer.valid, pairing.role != peer.role, pairing.remoteKey == peer.key else {
      return
    }
    remember(peer.macFamily)
  }

  func forgetPairedMac() { remember(nil) }

  private func remember(_ family: MacFamily?) {
    guard pairedFamily != family else { return }
    pairedFamily = family
    defaults.set(family?.rawValue, forKey: "pairedMacFamily")
    if automatic { didChange?() }
  }

  static func isSettingsShortcut(_ event: NSEvent) -> Bool {
    (event.type == .keyDown || event.type == .keyUp)
      && event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command
      && event.charactersIgnoringModifiers == ","
  }
}
