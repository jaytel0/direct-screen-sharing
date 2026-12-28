import AppKit
import CoreMedia
import Metal
import QuartzCore
import ScreenCaptureKit

// Measure decoded-frame handoff to the compositor independently of the
// encoder and cable. Only the generated window is included in the stream.
private let colors: [UInt32] = [0xffdb_4833, 0xff13_bc6e, 0xff10_4deb, 0xffe4_b738]
private let markerRows = [height / 16, height / 2, height * 15 / 16]
private let viewport = MTLViewport(
  originX: 0, originY: 0, width: Double(width), height: Double(height), znear: 0, zfar: 1)

private func paint(_ p: UnsafeMutableRawPointer, number: Int) {
  if number == 0 {
    for i in colors.indices {
      var value = colors[i]
      memset_pattern4(p + i * frameBytes / 4, &value, frameBytes / 4)
    }
  }
  for row in markerRows {
    let line = p + strideBytes * (row - 32)
    for bit in 0..<16 {
      var value: UInt32 = number & (1 << bit) == 0 ? 0xff18_1818 : 0xffda_dada
      memset_pattern4(line + bit * strideBytes / 16, &value, strideBytes / 16)
    }
    for y in 1..<64 { memcpy(line + y * strideBytes, line, strideBytes) }
  }
}

// The only writer is this background task. The normal presenter and
// WindowServer can hold several of the preceding frames at once.
private func play(_ presenter: Presenter, rate: Int) throws -> [Double] {
  let buffers = try presenter.makeBuffers()
  for b in buffers { try b.write { paint(b.pixels.baseAddress!, number: 0) } }
  let start = CACurrentMediaTime()
  var sent = [start]
  var available = DisplaySlots(buffers)
  var previous: Int?
  for number in 1...(rate * 5) {
    let slot = try available.next(excluding: previous)
    let b = buffers[slot]
    try b.write { paint(b.pixels.baseAddress!, number: number) }
    previous = slot
    let due = start + Double(number) / Double(rate)
    mach_wait_until(
      CMClockConvertHostTimeToSystemUnits(CMTime(seconds: due, preferredTimescale: 1_000_000_000)))
    sent.append(CACurrentMediaTime())
    presenter.submit(DisplayFrame(b))
  }
  // Lose visibility just before the final change, then restore without
  // sending any more frames. The last image must still be presented.
  presenter.resize(nil)
  let slot = try available.next(excluding: previous)
  let b = buffers[slot]
  try b.write { paint(b.pixels.baseAddress!, number: sent.count) }
  sent.append(CACurrentMediaTime())
  presenter.submit(DisplayFrame(b))
  usleep(80_000)
  presenter.resize(viewport)
  return sent
}

@main
private final class DisplayTest: NSObject, NSApplicationDelegate, SCStreamDelegate,
  SCStreamOutput
{
  static let test = DisplayTest()
  private var screenID: CGDirectDisplayID = 0
  private var panel: NSPanel?
  private var reader: SCStream?
  private var presenter: Presenter?
  private var observed = [Int: Double]()
  private var last = 0
  private var maxError = 0
  private var fit: (image: CGRect, bar: CGPoint)?
  private var fitMatches = false

  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    app.delegate = test
    app.run()
  }

  private func finish(_ message: String, success: Bool = false) -> Never {
    presenter?.stop()
    reader?.stopCapture(completionHandler: nil)
    panel?.orderOut(nil)
    if screenID != 0 { releaseDisplay() }
    print(message)
    exit(success ? 0 : 1)
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { self.finish("Display test timed out") }
    Task { @MainActor in
      do { try await self.run() } catch { self.finish(error.localizedDescription) }
    }
  }

  @MainActor private func run() async throws {
    guard let hz = Int(CommandLine.arguments.last ?? ""), (60...240).contains(hz) else {
      finish("Choose a refresh rate between 60 and 240 Hz.")
    }
    guard CGPreflightScreenCaptureAccess() else {
      finish("Run from a terminal with Screen Recording access.")
    }
    guard !NSScreen.screens.contains(where: { $0.localizedName == "Direct 5K" }) else {
      finish("A Direct 5K virtual display is already active on this Mac.")
    }
    screenID = makeDisplay(UInt32(hz))
    guard screenID != 0 else { finish("An independent virtual display is unavailable.") }
    func target() -> NSScreen? {
      // WindowServer can report an unknown mirror state during setup.
      guard screenID != CGMainDisplayID(), CGDisplayIsInMirrorSet(screenID) == 0 else { return nil }
      return NSScreen.screens.first {
        $0.deviceDescription[.init("NSScreenNumber")] as? UInt32 == screenID
          && $0.frame.size == CGSize(width: 2560, height: 1440) && $0.backingScaleFactor == 2
      }
    }
    for _ in 0..<60 {
      if target() != nil { break }
      try await Task.sleep(nanoseconds: 50_000_000)
    }
    guard let screen = target(), screen.maximumFramesPerSecond == hz else {
      finish("The requested 5K refresh rate is unavailable.")
    }
    if CommandLine.arguments.contains("capture") {
      try await CaptureBenchmark().run(on: screen, id: screenID)
      finish("PASS every reconstructed 5K frame matched the capture byte for byte", success: true)
    }
    let output = try Presenter(refreshRate: hz)
    presenter = output
    let window = NSPanel(
      contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel = window
    window.isOpaque = true
    // Before the first Metal drawable, a light panel looks like frame 65535.
    window.backgroundColor = .black
    window.hasShadow = false
    window.hidesOnDeactivate = false
    window.ignoresMouseEvents = true
    window.level = .floating
    let view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
    window.contentView = view
    view.wantsLayer = true
    view.layer = output.layer
    window.orderFrontRegardless()
    output.layout(size: CGSize(width: width, height: height), scale: 2)
    output.resize(viewport)
    try await Task.sleep(nanoseconds: 200_000_000)
    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    guard let own = content.windows.first(where: { $0.windowID == window.windowNumber }),
      let display = content.displays.first(where: { $0.displayID == screenID })
    else { finish("The generated window could not be located.") }
    let configuration = SCStreamConfiguration()
    configuration.width = 320
    configuration.height = 180
    configuration.colorSpaceName = CGColorSpace.displayP3
    configuration.pixelFormat = kCVPixelFormatType_32BGRA
    configuration.minimumFrameInterval = .zero
    configuration.showsCursor = false
    let stream = SCStream(
      filter: SCContentFilter(display: display, including: [own]), configuration: configuration,
      delegate: self)
    reader = stream
    try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
    try await stream.startCapture()
    let rate = CaptureRate.preferred(for: hz)
    let sent = try await Task.detached(priority: .high) { try play(output, rate: rate) }.value
    try await Task.sleep(nanoseconds: 400_000_000)
    let ids = observed.keys.filter { $0 > rate / 2 && $0 < sent.count - 1 }.sorted()
    let stamps = Set(ids.map { observed[$0]! }).sorted()
    guard let a = stamps.first, let b = stamps.last, b > a, last == sent.count - 1 else {
      finish("Missing numbered frames or final image (last \(last) of \(sent.count - 1)).")
    }
    let times = ids.map { (observed[$0]! - sent[$0]) * 1000 }.sorted()
    let fps = Double(stamps.count - 1) / (b - a)
    print("5K \(hz) Hz, \(rate) source updates/s, \(stamps.count) distinct display timestamps")
    print(
      String(
        format: "%.2f observed fps, handoff to display median %.2f ms, p95 %.2f ms",
        fps, times[times.count / 2], times[(times.count - 1) * 95 / 100]))
    guard maxError <= 3 else { finish("Unexpected Display P3 channel error of \(maxError).") }
    // Resize without submitting a new frame. Both viewer paths must keep the
    // same centered image and black bars as the pointer mapping in Surface.
    for size in [CGSize(width: 1440, height: 1440), CGSize(width: 2560, height: 900)] {
      output.resize(nil)
      let origin = CGPoint(
        x: screen.frame.midX - size.width / 2, y: screen.frame.midY - size.height / 2)
      window.setFrame(CGRect(origin: origin, size: size), display: true)
      let scale = min(size.width * 2 / CGFloat(width), size.height * 2 / CGFloat(height))
      let w = CGFloat(width) * scale
      let h = CGFloat(height) * scale
      // The test stream downsamples the 5120 x 2880 display to 320 x 180.
      let area = CGRect(x: 160 - w / 32, y: 90 - h / 32, width: w / 16, height: h / 16)
      fit = (area, size.width == 1440 ? CGPoint(x: 160, y: 20) : CGPoint(x: 28, y: 90))
      fitMatches = false
      output.layout(size: CGSize(width: size.width * 2, height: size.height * 2), scale: 2)
      output.resize(
        MTLViewport(
          originX: size.width - w / 2, originY: size.height - h / 2,
          width: w, height: h, znear: 0, zfar: 1))
      for _ in 0..<50 {
        try await Task.sleep(nanoseconds: 30_000_000)
        if fitMatches { break }
      }
      guard fitMatches else { finish("Incorrect aspect fit after resize to \(size).") }
    }
    finish(
      "PASS ordered frames, orientation, P3 color samples, restore and aspect fit", success: true)
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    finish(error.localizedDescription)
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard
      let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        as? [[SCStreamFrameInfo: Any]], let info = list.first,
      info[.status] as? Int == SCFrameStatus.complete.rawValue,
      let stamp = info[.displayTime] as? UInt64, let pixel = sample.imageBuffer,
      CVPixelBufferGetWidth(pixel) == 320, CVPixelBufferGetHeight(pixel) == 180,
      CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess
    else { return }
    defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
    guard let p = CVPixelBufferGetBaseAddress(pixel) else { return }
    let pitch = CVPixelBufferGetBytesPerRow(pixel)
    if let (image, bar) = fit {
      func matches(_ x: CGFloat, _ y: CGFloat, _ color: UInt32) -> Bool {
        let v = p.load(fromByteOffset: Int(y) * pitch + Int(x) * 4, as: UInt32.self)
        return [0, 8, 16].allSatisfy { abs(Int((v >> $0) & 255) - Int((color >> $0) & 255)) <= 3 }
      }
      fitMatches =
        matches(bar.x, bar.y, 0)
        && colors.indices.allSatisfy { i in
          matches(image.midX, image.minY + image.height * (CGFloat(i) + 0.5) / 4, colors[i])
        }
      return
    }
    // Reusing a slot that is still being read could mix two updates within
    // a single frame even when the center marker stays in order.
    func marker(at row: Int) -> Int {
      var value = 0
      for bit in 0..<16 {
        if p.load(fromByteOffset: pitch * (row / 16) + 4 * (bit * 20 + 10), as: UInt8.self) > 100 {
          value |= 1 << bit
        }
      }
      return value
    }
    let number = marker(at: markerRows[1])
    guard number == marker(at: markerRows[0]), number == marker(at: markerRows[2]) else {
      finish("Different frame numbers in the same display update.")
    }
    guard number > 0 else { return }
    if number < last { finish("Out-of-order display update.") }
    guard number > last else { return }
    last = number
    observed[number] = CMClockMakeHostTimeFromSystemUnits(stamp).seconds
    for i in colors.indices {
      for channel in 0...2 {
        let read = p.load(fromByteOffset: pitch * (22 + i * 45) + 640 + channel, as: UInt8.self)
        let expected = UInt8(truncatingIfNeeded: colors[i] >> (channel * 8))
        maxError = max(maxError, abs(Int(expected) - Int(read)))
      }
    }
  }
}
