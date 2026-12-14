import AppKit

enum Role: String, Codable {
  case main, secondary
  var title: String {
    self == .main
      ? NSLocalizedString("Main Mac", comment: "") : NSLocalizedString("Secondary Mac", comment: "")
  }
  var explanation: String {
    self == .main
      ? NSLocalizedString("I’ll use this Mac to control the other one.", comment: "")
      : NSLocalizedString("I’ll control this Mac from my main Mac.", comment: "")
  }
  var symbol: String { self == .main ? "laptopcomputer" : "macmini" }
  func canView(_ other: Role) -> Bool { self == .main && other == .secondary }
}

final class RoleButton: NSButton {
  let role: Role
  private var hover = false
  private var tracking: NSTrackingArea?
  init(_ role: Role, target: AnyObject, action: Selector) {
    self.role = role
    super.init(frame: .zero)
    self.target = target
    self.action = action
    title = role.title
    isBordered = false
    setButtonType(.momentaryChange)
    setAccessibilityLabel(role.title + NSLocalizedString(". ", comment: "") + role.explanation)
    widthAnchor.constraint(equalToConstant: 380).isActive = true
    heightAnchor.constraint(equalToConstant: 84).isActive = true
  }
  required init?(coder: NSCoder) { nil }
  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let tracking { removeTrackingArea(tracking) }
    let t = NSTrackingArea(
      rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInActiveApp],
      owner: self, userInfo: nil)
    addTrackingArea(t)
    tracking = t
  }
  override func mouseEntered(with e: NSEvent) {
    hover = true
    needsDisplay = true
  }
  override func mouseExited(with e: NSEvent) {
    hover = false
    needsDisplay = true
  }
  override func draw(_ dirtyRect: NSRect) {
    let bg = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 17, yRadius: 17)
    let accent = NSColor.controlAccentColor
    (isHighlighted
      ? accent.withAlphaComponent(0.20)
      : hover ? accent.withAlphaComponent(0.10) : NSColor.labelColor.withAlphaComponent(0.045))
      .setFill()
    bg.fill()
    (hover ? accent.withAlphaComponent(0.6) : NSColor.separatorColor.withAlphaComponent(0.14))
      .setStroke()
    bg.stroke()
    func icon(_ name: String, _ rect: NSRect, _ color: NSColor) {
      guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) else {
        return
      }
      let conf = NSImage.SymbolConfiguration(pointSize: rect.height, weight: .medium).applying(
        .init(paletteColors: [color]))
      let configured = image.withSymbolConfiguration(conf) ?? image
      let factor = min(rect.width / configured.size.width, rect.height / configured.size.height)
      let w = configured.size.width * factor
      let h = configured.size.height * factor
      configured.draw(
        in: CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h), from: .zero,
        operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
    icon(role.symbol, CGRect(x: 18, y: 23, width: 42, height: 38), accent)
    icon("chevron.right", CGRect(x: 349, y: 34, width: 10, height: 16), .tertiaryLabelColor)
    (role.title as NSString).draw(
      at: NSPoint(x: 76, y: 20),
      withAttributes: [
        .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
        .foregroundColor: NSColor.labelColor,
      ])
    (role.explanation as NSString).draw(
      at: NSPoint(x: 76, y: 45),
      withAttributes: [
        .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.secondaryLabelColor,
      ])
  }
}

// Read effective grants from macOS each time setup resumes.
enum SetupStep: String {
  case choose, main, screen, input, ready
  static func resolve(role: Role?, viewOnly: Bool, screen: Bool, input: Bool) -> SetupStep {
    guard let role else { return .choose }
    if role == .main { return .main }
    guard screen else { return .screen }
    if !viewOnly && !input { return .input }
    return .ready
  }
}
