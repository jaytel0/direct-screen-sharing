import AppKit
import OSLog
import Sparkle

// Sparkle owns fetching, signature verification, staging and atomic replacement.
// We only choose a quiet time to run its authenticated installation handler.
@MainActor final class Updates: NSObject, SPUUpdaterDelegate, NSMenuItemValidation {
  private var controller: SPUStandardUpdaterController!
  private let canRestart: () -> Bool
  private let saveState: () -> Void
  private var pending: (() -> Void)?
  private var quiet: QuietPeriod
  private var timer: Timer?
  private var updater: SPUUpdater { controller.updater }

  init?(
    quietSeconds: TimeInterval = 30, canRestart: @escaping () -> Bool,
    saveState: @escaping () -> Void
  ) {
    // Plain source builds never replace a developer's local binary.
    guard Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil,
      Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
    else { return nil }
    self.canRestart = canRestart
    self.saveState = saveState
    quiet = QuietPeriod(seconds: quietSeconds)
    super.init()
    controller = SPUStandardUpdaterController(
      startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    do { try updater.start() } catch {
      Logger().error("Update checks unavailable, error \((error as NSError).code,privacy:.public)")
      return nil
    }
    if updater.automaticallyChecksForUpdates && updater.lastUpdateCheckDate == nil {
      updater.checkForUpdatesInBackground()
    }
  }

  func addItems(to menu: NSMenu) {
    menu.addItem(
      withTitle: NSLocalizedString("Check for Updates…", comment: ""), action: #selector(check),
      keyEquivalent: ""
    )
    .target = self
    menu.addItem(
      withTitle: NSLocalizedString("Automatically Update", comment: ""), action: #selector(toggle),
      keyEquivalent: ""
    )
    .target = self
  }

  private var automatic: Bool {
    updater.automaticallyChecksForUpdates && updater.automaticallyDownloadsUpdates
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    if item.action == #selector(toggle) {
      item.state = automatic ? .on : .off
      return pending == nil
    }
    item.title =
      pending == nil
      ? NSLocalizedString("Check for Updates…", comment: "")
      : NSLocalizedString("Restart to Update", comment: "")
    return pending != nil || updater.canCheckForUpdates
  }

  @objc private func toggle() {
    let enable = !automatic
    if enable { updater.automaticallyChecksForUpdates = true }
    updater.automaticallyDownloadsUpdates = enable
    if !enable { updater.automaticallyChecksForUpdates = false }
  }

  @objc private func check() {
    if pending != nil { install() } else { controller.checkForUpdates(nil) }
  }

  func updater(
    _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
    immediateInstallationBlock handler: @escaping () -> Void
  ) -> Bool {
    guard automatic else { return false }
    Logger().notice("Verified update ready. Waiting for a quiet session.")
    pending = handler
    timer?.invalidate()
    _ = quiet.ready(at: ProcessInfo.processInfo.systemUptime, safe: false)
    let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.considerInstall() }
    }
    RunLoop.main.add(t, forMode: .common)
    timer = t
    return true
  }

  private func considerInstall() {
    let safe = automatic && NSApp.modalWindow == nil && canRestart()
    if quiet.ready(at: ProcessInfo.processInfo.systemUptime, safe: safe) { install() }
  }

  private func install() {
    let handler = pending
    clear()
    handler?()
  }

  private func clear() {
    timer?.invalidate()
    timer = nil
    pending = nil
  }

  func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
    saveState()
  }

  func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
    clear()
    Logger().debug("Update check ended with code \((error as NSError).code,privacy:.public)")
  }
}
