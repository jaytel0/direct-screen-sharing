import AppKit
import SwiftUI

@MainActor final class SettingsWindow: NSWindow {
  init(appearance: Appearance, openWindow: @escaping () -> Void) {
    let settings = SettingsView(appearance: appearance, openWindow: openWindow)
    let content = NSHostingController(rootView: settings)
    super.init(
      contentRect: NSRect(origin: .zero, size: content.view.fittingSize),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    title = NSLocalizedString("Settings", comment: "")
    contentViewController = content
    collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    isReleasedWhenClosed = false
    isRestorable = false
    center()
  }

  override func cancelOperation(_ sender: Any?) { performClose(sender) }
}

private struct SettingsView: View {
  @Bindable var appearance: Appearance
  let openWindow: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 20) {
      VStack(spacing: 10) {
        visibility(
          NSLocalizedString("Show in Dock", comment: ""), symbol: "dock.rectangle",
          isOn: $appearance.showInDock)
        Divider()
        visibility(
          NSLocalizedString("Show in menu bar", comment: ""), symbol: "menubar.rectangle",
          isOn: $appearance.showInMenuBar)
      }
      .padding(.horizontal, 14)
      .padding(.vertical, 12)
      .background(.background, in: RoundedRectangle(cornerRadius: 12))
      .overlay(RoundedRectangle(cornerRadius: 12).stroke(.separator, lineWidth: 0.5))

      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Text(NSLocalizedString("Dock Icon", comment: "")).font(.headline)
          Spacer()
          Toggle(NSLocalizedString("Match paired Mac", comment: ""), isOn: $appearance.automatic)
            .toggleStyle(.checkbox)
            .help(
              NSLocalizedString(
                "Use the other Mac’s icon automatically. Choose any icon below to keep it fixed.",
                comment: ""))
        }
        .frame(minHeight: 20)
        HStack(spacing: 6) {
          ForEach(DockIcon.allCases, id: \.self) { icon in
            IconButton(icon: icon, selected: icon == appearance.resolvedIcon) {
              appearance.icon = icon
            }
          }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(NSLocalizedString("Dock Icon", comment: ""))
      }

      if appearance.bothHidden {
        HStack {
          Text(
            NSLocalizedString(
              "Reopen Direct Screen Sharing from Finder or Spotlight to return to Settings.",
              comment: "")
          )
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          Spacer(minLength: 14)
          Button(NSLocalizedString("Show Window", comment: ""), action: openWindow)
        }
      } else if !appearance.showInDock {
        Text(NSLocalizedString("Your icon will appear when you turn on Show in Dock.", comment: ""))
          .font(.callout).foregroundStyle(.secondary)
      }
    }
    .padding(20)
    .frame(width: 544)
    .fixedSize(horizontal: false, vertical: true)
  }

  private func visibility(_ title: String, symbol: String, isOn: Binding<Bool>) -> some View {
    Toggle(isOn: isOn) {
      HStack(spacing: 10) {
        Image(systemName: symbol).font(.system(size: 16)).foregroundStyle(.secondary)
          .frame(width: 22).accessibilityHidden(true)
        Text(title)
        Spacer()
      }
    }
    .toggleStyle(.switch)
    .accessibilityLabel(title)
  }
}

private struct IconButton: View {
  let icon: DockIcon
  let selected: Bool
  let select: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: select) {
      VStack(spacing: 6) {
        ZStack {
          let tile = RoundedRectangle(cornerRadius: 15, style: .continuous)
          tile.fill(
            selected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(hovering ? 0.06 : 0))
          if selected { tile.strokeBorder(Color.accentColor, lineWidth: 2) }
          if let image = icon.image {
            Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
              .frame(width: 76, height: 76).accessibilityHidden(true)
          }
        }
        .frame(width: 90, height: 86)
        .overlay(alignment: .bottomTrailing) {
          if selected {
            Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
              .foregroundStyle(.white, Color.accentColor).font(.system(size: 17, weight: .semibold))
              .background(Circle().fill(.background).padding(-1))
              .offset(x: 2, y: 2).accessibilityHidden(true)
          }
        }
        Text(icon.title).font(.system(size: 12, weight: selected ? .medium : .regular))
          .lineLimit(1).foregroundStyle(selected ? .primary : .secondary)
      }
      .frame(maxWidth: .infinity)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .accessibilityLabel(icon.title)
    .accessibilityAddTraits(selected ? [.isSelected] : [])
  }
}
