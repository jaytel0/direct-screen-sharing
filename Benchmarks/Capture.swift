import AppKit
import CoreMedia
import ScreenCaptureKit

// Exercise the actual ScreenCaptureKit attachment bridge. The only window
// included in the stream is a small colored rectangle created by this test.
final class CaptureBenchmark: NSObject, SCStreamOutput, SCStreamDelegate {
  private let samples = AsyncThrowingStream<CMSampleBuffer, Error>.makeStream()

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    samples.continuation.finish(throwing: error)
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    samples.continuation.yield(sample)
  }

  @MainActor func run(on screen: NSScreen, id: CGDirectDisplayID) async throws {
    let panel = NSPanel(
      contentRect: CGRect(x: 0, y: 0, width: 4, height: 24),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.backgroundColor = .cyan
    panel.isOpaque = true
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    panel.level = .floating
    var step = 0
    func move() -> Int {
      let x = 64 + (step * 37) % 2400
      let y = 42 + (step * 23) % 1320
      panel.setFrameOrigin(
        CGPoint(
          x: screen.frame.minX + CGFloat(x),
          y: screen.frame.maxY - CGFloat(y + 24)))
      return (y * 2 + 24) * strideBytes + (x * 2 + 4) * 4
    }
    var center = move()
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    try await Task.sleep(nanoseconds: 200_000_000)
    let content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    guard let window = content.windows.first(where: { $0.windowID == panel.windowNumber }),
      let display = content.displays.first(where: { $0.displayID == id })
    else { throw Fault.unavailable }
    let c = SCStreamConfiguration()
    c.width = width
    c.height = height
    c.pixelFormat = kCVPixelFormatType_32BGRA
    c.colorSpaceName = CGColorSpace.displayP3
    c.showsCursor = false
    c.minimumFrameInterval = .zero
    c.queueDepth = 5
    let reader = SCStream(
      filter: SCContentFilter(display: display, including: [window]), configuration: c,
      delegate: self)
    try reader.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
    let slots = (0..<2).map { _ in
      UnsafeMutableRawBufferPointer.allocate(byteCount: frameBytes, alignment: 64)
    }
    defer { for slot in slots { slot.deallocate() } }
    let decoder = try TileDecoder(buffers: slots, residuals: true)
    let masked = try TileEncoder(residuals: true)
    let full = try TileEncoder(residuals: true)
    var previous: CVPixelBuffer?
    var times = [Double]()
    var controls = [Double]()
    var counts = [Int]()
    var slot = 0
    try await reader.startCapture()
    defer { reader.stopCapture(completionHandler: nil) }
    for try await sample in samples.stream {
      guard
        let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
          as? [[SCStreamFrameInfo: Any]], let info = list.first,
        info[.status] as? Int == SCFrameStatus.complete.rawValue, let image = sample.imageBuffer
      else { continue }
      // Use the same two locked buffers for both encodes. Alternate which
      // one runs first. Keep the decoder and byte comparison outside timing.
      guard CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height,
        CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA
      else { throw Fault.invalid }
      let arrived = try image.withPixels(referencing: previous) { src, old in
        func encodeAll() throws -> Double {
          let start = FrameRate.time
          _ = try full.encode(src, previous: old, damage: .full)
          return (FrameRate.time - start) * 1000
        }
        let control = step.isMultiple(of: 2) ? try encodeAll() : nil
        let start = FrameRate.time
        let mask = Damage(screenCaptureRects: info[.dirtyRects])
        let bytes = try masked.encode(src, previous: old, damage: mask)
        let elapsed = FrameRate.time - start
        let whole = try control ?? encodeAll()
        try decoder.decode(Data(bytes), into: slot)
        let result = slots[slot].baseAddress!
        for row in 0..<height {
          guard
            memcmp(result + row * strideBytes, src.pixels! + row * src.pitch, strideBytes) == 0
          else { throw Fault.invalid }
        }
        // Verify intermediate samples too, but time only the first sample
        // containing each new position, after five warm-up moves.
        let color = slots[slot].load(fromByteOffset: center, as: UInt32.self)
        guard color & 255 > 185, (color >> 8) & 255 > 185, (color >> 16) & 255 < 165
        else { return false }
        if step > 4 {
          times.append(elapsed * 1000)
          controls.append(whole)
          let columns = (UInt64(1) << Int(DSSColumns)) - 1
          counts.append(mask.rows.reduce(0) { $0 + ($1 & columns).nonzeroBitCount })
        }
        return true
      }
      previous = image
      slot ^= 1
      guard arrived else { continue }
      step += 1
      if step == 105 { break }
      center = move()
    }
    guard step == 105, times.count == 100 else { throw Fault.invalid }
    func summary(_ values: [Double]) -> String {
      let s = values.sorted()
      return String(format: "%.3f / %.3f ms", s[s.count / 2], s[(s.count - 1) * 95 / 100])
    }
    print(
      "\(times.count) updates, median \(counts.sorted()[counts.count / 2]) of \(DSSColumns * DSSRows) tiles"
    )
    print("Median / p95, full scan \(summary(controls)), changed regions \(summary(times))")
    if counts.min() == DSSColumns * DSSRows {
      print("Warning — no usable partial damage was reported. Full-screen fallback active.")
    }
  }
}
