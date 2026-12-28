import AppKit
import CoreMedia
import OSLog
import ScreenCaptureKit

final class Host: NSObject, SCStreamOutput, SCStreamDelegate {
  let session: Session
  let controlEnabled: Bool
  let control = Control()
  var viewerActivity = ViewerActivity()
  let display: CGDirectDisplayID
  var stream: SCStream?
  private lazy var legacy = Encoder()
  private var tiles: TileEncoder?
  private var reference: CVPixelBuffer?
  private let mailbox: CaptureMailbox<CVPixelBuffer>
  var stalled: Bool { mailbox.stalled() }
  private let sender = DispatchQueue(label: "display.send", qos: .userInteractive)
  // Written exclusively on the serial capture callback queue.
  private var compareAll = true
  private var lastScan = 0.0
  private let captureRate = FrameRate("Capture")
  private let transmitRate = FrameRate("Encode and send")
  private let encodeRate = FrameRate("Encode")
  private let roundTrip = FrameRate("Capture callback to decode reply")
  let captureQueue = DispatchQueue(label: "capture", qos: .userInteractive)
  private var packed: UnsafeMutableRawPointer?
  private let cursorLock = NSLock()
  private var cursor: CursorWatch?
  private var stopped = false
  init(session: Session, control: Bool) {
    self.session = session
    controlEnabled = control
    mailbox = CaptureMailbox(limited: session.tileRate != nil)
    display = makeDisplay(UInt32(session.tileRate ?? 60))
    super.init()
  }
  deinit { packed?.deallocate() }
  func run() {
    guard display != 0 else {
      report(self.session, "macOS could not create the virtual display.")
      return
    }
    Task { @MainActor in
      do {
        guard let screen = try await self.readyScreen() else { return }
        try await self.start(screen)
      } catch {
        report(self.session, error.localizedDescription)
      }
    }
    DispatchQueue.global(qos: .userInteractive).async { self.inputs() }
  }
  // A retained display can be captured immediately. On first use, wait for
  // the new Retina mode to be visible to both WindowServer and ScreenCaptureKit.
  @MainActor private func readyScreen() async throws -> SCDisplay? {
    let deadline = FrameRate.time + 3
    while Controller.shared.active === session {
      if let m = CGDisplayCopyDisplayMode(display), m.pixelWidth == width,
        m.pixelHeight == height, m.width == width / 2, m.height == height / 2
      {
        let content = try await SCShareableContent.excludingDesktopWindows(
          false, onScreenWindowsOnly: true)
        guard Controller.shared.active === session else { return nil }
        if let screen = content.displays.first(where: { $0.displayID == display }) {
          return screen
        }
      }
      guard FrameRate.time < deadline else {
        report(
          session, "The 5K Retina mode is unavailable. Close other virtual displays and try again.")
        return nil
      }
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    return nil
  }
  @MainActor private func start(_ screen: SCDisplay) async throws {
    let filter = SCContentFilter(display: screen, excludingWindows: [])
    let c = SCStreamConfiguration()
    c.width = width
    c.height = height
    c.pixelFormat = kCVPixelFormatType_32BGRA
    c.colorSpaceName = CGColorSpace.displayP3
    c.showsCursor = !controlEnabled
    // Use the actual virtual display cadence. The two extra surfaces cover
    // our immutable reference and the one waiting capture.
    c.minimumFrameInterval = .zero
    c.queueDepth = session.tileRate == nil ? 3 : 5
    let stream = SCStream(filter: filter, configuration: c, delegate: self)
    self.stream = stream
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
    try await stream.startCapture()
    let hz = CGDisplayCopyDisplayMode(display)?.refreshRate ?? 0
    Logger().notice(
      "5K capture active at \(hz, privacy: .public) Hz, tiles \(self.session.tileRate != nil,privacy:.public)"
    )
  }
  func stream(_ stream: SCStream, didStopWithError error: Error) {
    if (error as NSError).domain == SCStreamErrorDomain,
      (error as NSError).code == SCStreamError.Code.userStopped.rawValue
    {
      DispatchQueue.main.async {
        let app = Controller.shared
        guard app.active === self.session else { return }
        app.setPaused(true)
        app.end(nil)
      }
      return
    }
    report(self.session, "Stream stopped: \(error)")
  }
  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard
      let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]], let a = arr.first, let status = a[.status] as? Int
    else {
      compareAll = true
      return
    }
    if status == SCFrameStatus.idle.rawValue { return }
    if status == SCFrameStatus.stopped.rawValue {
      // Let the delegate distinguish an intentional stop from an interruption.
      DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [session] in
        report(session, "Screen capture stopped.")
      }
      return
    }
    guard status == SCFrameStatus.complete.rawValue, let b = sample.imageBuffer,
      CVPixelBufferGetWidth(b) == width, CVPixelBufferGetHeight(b) == height,
      CVPixelBufferGetPixelFormatType(b) == kCVPixelFormatType_32BGRA
    else {
      compareAll = true
      return
    }

    let now = FrameRate.time
    // On a virtual display the WindowServer display time can still be
    // in the future. Use the callback for a consistent, local start time.
    captureRate.mark(at: now)
    let damage: Damage
    if compareAll || now - lastScan >= 1 {
      damage = .full
      lastScan = now
      compareAll = false
    } else {
      damage = Damage(screenCaptureRects: a[.dirtyRects])
    }
    if mailbox.offer(b, damage: damage, capturedAt: now) { scheduleSend() }
  }

  private func scheduleSend(dockReturn: UInt16? = nil) {
    sender.async { [weak self] in
      guard let self else { return }
      do {
        if let dockReturn {
          try self.session.sendDockReturn(dockReturn)
          return
        }
        guard let update = self.mailbox.take() else { return }
        try autoreleasepool { try self.transmit(update) }
        // Yield between whole frames so a Dock return can run promptly
        // even when the desktop is changing continuously.
        self.scheduleSend()
      } catch {
        self.mailbox.stop()
        report(self.session, error.localizedDescription)
      }
    }
  }

  @MainActor func returnToMainMac() -> Bool {
    guard controlEnabled, stream != nil, session.tileRate != nil,
      let id = control.dockClick.take()
    else { return false }
    scheduleSend(dockReturn: id)
    return true
  }

  private func transmit(_ update: CaptureMailbox<CVPixelBuffer>.Update) throws {
    let start = FrameRate.time
    let image = update.image
    guard session.tileRate != nil else {
      let packet = try image.withPixels { src -> Data in
        guard let base = src.pixels else { throw Fault.invalid }
        if src.pitch == strideBytes { return legacy.encode(base) }
        let buffer = packed ?? .allocate(byteCount: frameBytes, alignment: 64)
        packed = buffer
        for y in 0..<height {
          memcpy(buffer + y * strideBytes, base + y * src.pitch, strideBytes)
        }
        return legacy.encode(buffer)
      }
      try session.send(packet)
      transmitRate.mark(size: packet.count, started: start)
      return
    }
    if tiles == nil { tiles = try TileEncoder(residuals: session.residuals) }
    guard let tiles else { throw Fault.unavailable }
    let packet = try image.withPixels(referencing: reference) { src, old in
      try tiles.encode(src, previous: old, damage: old == nil ? .full : update.damage)
    }
    // A four-byte motion header with no tile records changes no pixels.
    // Don't send a duplicate image or wait for a reply that will never come.
    if packet.count == DSSHeaderBytes, reference != nil {
      try mailbox.discardUnchanged()
      return
    }
    encodeRate.mark(size: packet.count, started: start)
    // Unlock both IOSurfaces before any blocking I/O. Only successfully
    // encoded images become references. A send error tears down the session.
    reference = image
    try session.sendFrame(packet)
    transmitRate.mark(size: packet.count, started: start)
  }
  // The viewer asked to draw the pointer shape this Mac would show.
  private func startCursor() {
    guard let counter = CursorWatch.systemCounter else { return }
    cursorLock.lock()
    defer { cursorLock.unlock() }
    guard cursor == nil, !stopped else { return }
    let watch = CursorWatch(counter: counter) { [weak self] shape in
      self?.sender.async { [weak self] in
        guard let self else { return }
        do { try self.session.sendCursor(shape) } catch {
          self.mailbox.stop()
          report(self.session, error.localizedDescription)
        }
      }
    }
    cursor = watch
    watch.start()
  }
  private func stopCursor() {
    cursorLock.lock()
    defer { cursorLock.unlock() }
    stopped = true
    cursor?.stop()
    cursor = nil
  }
  private func acceptClipboard() {
    sender.async { [weak self] in
      guard let self else { return }
      do { try self.session.sendClipboardReady() } catch {
        self.mailbox.stop()
        report(self.session, error.localizedDescription)
      }
    }
  }
  func inputs() {
    var clipboard = ClipboardInbox()
    let delivery = InputDelivery()
    let decoder = JSONDecoder()
    do {
      while true {
        let packet = try session.receive(limit: clipboard.packetLimit)
        if session.tileRate != nil, packet == Session.decoded {
          let now = FrameRate.time
          let ack = try mailbox.acknowledge(at: now)
          if ack.resume { scheduleSend() }
          roundTrip.mark(at: now, started: ack.capturedAt)
          continue
        }
        if session.tileRate != nil, packet == ViewerActivity.busy || packet == ViewerActivity.away {
          let now = ProcessInfo.processInfo.systemUptime
          DispatchQueue.main.async {
            _ = self.viewerActivity.receive(packet, at: now)
          }
          continue
        }
        guard controlEnabled else { continue }
        if clipboard.owns(packet) {
          // Finish writing before reading the next input, which may be a paste.
          if let content = try clipboard.receive(packet) {
            DispatchQueue.main.sync {
              guard Controller.shared.active === self.session else { return }
              content.write(to: .general)
            }
          }
          continue
        }
        guard packet.count <= ClipboardInbox.inputLimit else { throw Fault.invalid }
        let m = try decoder.decode(Input.self, from: packet)
        guard m.valid else { throw Fault.invalid }
        if session.tileRate != nil, clipboard.enable(for: m) { acceptClipboard() }
        if session.tileRate != nil, let version = m.cursor, version >= 1 { startCursor() }
        delivery.enqueue {
          guard Controller.shared.active === self.session, self.stream != nil, AXIsProcessTrusted(),
            CGDisplayIsActive(self.display) != 0
          else { return }
          self.control.apply(m, to: CGDisplayBounds(self.display))
        }
      }
    } catch { report(self.session, error.localizedDescription) }
  }
  func stop(keepDisplay: Bool = false) {
    mailbox.stop()
    stopCursor()
    session.wire.stop()
    if display != 0 { control.release(CGDisplayBounds(display)) }
    stream?.stopCapture(completionHandler: nil)
    if !keepDisplay { releaseDisplay() }
  }
}
