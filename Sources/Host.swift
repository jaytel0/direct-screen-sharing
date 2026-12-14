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
  private var width: Int { session.desktop.pixelsWide }
  private var height: Int { session.desktop.pixelsHigh }
  private lazy var legacy = Encoder(session.desktop)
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
  private let roundTrip = FrameRate("Capture to decode reply")
  let captureQueue = DispatchQueue(label: "capture", qos: .userInteractive)
  private var packed: UnsafeMutableRawPointer?
  init(session: Session, control: Bool) {
    self.session = session
    controlEnabled = control
    mailbox = CaptureMailbox(limited: session.tileRate != nil)
    display = makeDisplay(
      UInt32(session.refreshRate), UInt32(session.desktop.pixelsWide),
      UInt32(session.desktop.pixelsHigh))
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
          session,
          "The requested Retina mode is unavailable. Close other virtual displays and try again.")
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
      "Display capture active at \(hz, privacy: .public) Hz, tiles \(self.session.tileRate != nil,privacy:.public)"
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
    let displayTime = (a[.displayTime] as? UInt64).map {
      CMClockMakeHostTimeFromSystemUnits($0).seconds
    }
    let origin = displayTime.flatMap { $0 > 0 && $0 <= now ? $0 : nil } ?? now
    captureRate.mark(at: now, started: origin)
    let damage: Damage
    if compareAll || now - lastScan >= 1 {
      damage = .full
      lastScan = now
      compareAll = false
    } else {
      damage = Damage(rects: a[.dirtyRects] as? [CGRect])
    }
    if mailbox.offer(b, damage: damage, capturedAt: origin) { scheduleSend() }
  }

  private func scheduleSend() {
    sender.async { [weak self] in
      guard let self else { return }
      do {
        while let update = self.mailbox.take() {
          try autoreleasepool { try self.transmit(update) }
        }
      } catch {
        self.mailbox.stop()
        report(self.session, error.localizedDescription)
      }
    }
  }

  private func transmit(_ update: CaptureMailbox<CVPixelBuffer>.Update) throws {
    let start = FrameRate.time
    let image = update.image
    guard session.tileRate != nil else {
      let packet = try image.withPixels { src -> Data in
        guard let base = src.pixels else { throw Fault.invalid }
        let strideBytes = session.desktop.pitch
        let frameBytes = session.desktop.bytes
        let visible = width * 4
        if src.pitch == strideBytes && visible == strideBytes { return legacy.encode(base) }
        let buffer = packed ?? .allocate(byteCount: frameBytes, alignment: 64)
        // Never transmit IOSurface padding, even when the pitches match.
        if packed == nil { memset(buffer, 0, frameBytes) }
        packed = buffer
        for y in 0..<height {
          memcpy(buffer + y * strideBytes, base + y * src.pitch, visible)
        }
        return legacy.encode(buffer)
      }
      try session.send(packet)
      transmitRate.mark(size: packet.count, started: start)
      return
    }
    if tiles == nil { tiles = try TileEncoder() }
    guard let tiles else { throw Fault.unavailable }
    let packet = try image.withPixels { src in
      guard let reference else {
        return try tiles.encode(src, previous: nil, damage: .full)
      }
      return try reference.withPixels { old in
        try tiles.encode(src, previous: old, damage: update.damage)
      }
    }
    // Unlock both IOSurfaces before any blocking I/O. Only successfully
    // encoded images become references. A send error tears down the session.
    reference = image
    try session.sendFrame(packet)
    transmitRate.mark(size: packet.count, started: start)
  }
  func inputs() {
    do {
      while true {
        let packet = try session.receive(limit: 2048)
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
        let m = try JSONDecoder().decode(Input.self, from: packet)
        guard m.valid else { throw Fault.invalid }
        DispatchQueue.main.sync {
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
    session.wire.stop()
    if display != 0 { control.release(CGDisplayBounds(display)) }
    stream?.stopCapture(completionHandler: nil)
    if !keepDisplay { releaseDisplay() }
  }
}

extension CVPixelBuffer {
  fileprivate func withPixels<Result>(_ body: (DSSImage) throws -> Result) throws -> Result {
    guard CVPixelBufferLockBaseAddress(self, .readOnly) == kCVReturnSuccess else {
      throw Fault.unavailable
    }
    defer { CVPixelBufferUnlockBaseAddress(self, .readOnly) }
    let pitch = CVPixelBufferGetBytesPerRow(self)
    guard let p = CVPixelBufferGetBaseAddress(self), pitch >= CVPixelBufferGetWidth(self) * 4,
      CVPixelBufferGetDataSize(self) >= pitch * CVPixelBufferGetHeight(self)
    else { throw Fault.invalid }
    return try body(DSSImage(pixels: p, pitch: pitch))
  }
}
