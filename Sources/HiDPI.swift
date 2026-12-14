import CoreGraphics
import Foundation

struct HiDPI {
  struct Size: Equatable {
    let w, h: Int
  }
  let sizes: [Size]
  init(width: Int, height: Int) {
    // Use multiples of the reduced aspect ratio. Keep the original first.
    let w = width / 2
    let h = height / 2
    var a = w
    var b = h
    while b > 0 { (a, b) = (b, a % b) }
    var result = [Size]()
    if w > 0 && h > 0 {
      for percent in [100, 94, 85, 77, 68, 64] {
        let factor = (a * percent + 50) / 100
        let size = Size(w: w / a * factor, h: h / a * factor)
        if size != result.last && (percent == 100 || min(size.w, size.h) >= 720) {
          result.append(size)
        }
      }
    }
    sizes = result
  }
  func supports(_ size: Size, pixels: Size) -> Bool {
    sizes.contains(size) && pixels.w == size.w * 2 && pixels.h == size.h * 2
  }
  func supports(_ mode: CGDisplayMode) -> Bool {
    supports(
      Size(w: mode.width, h: mode.height),
      pixels: Size(w: mode.pixelWidth, h: mode.pixelHeight))
  }
  func modes(for display: CGDirectDisplayID) -> [CGDisplayMode] {
    let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
    let available = CGDisplayCopyAllDisplayModes(display, options) as? [CGDisplayMode] ?? []
    return available.filter { supports($0) }.sorted { $0.width > $1.width }
  }
}
