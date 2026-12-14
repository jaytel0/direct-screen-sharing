import Foundation

// A session owns immutable dimensions. The tile codec always uses its original
// 5K grid. Other sizes use the lossless strip codec with aligned Metal rows.
struct Desktop: Equatable {
  let pixelsWide: Int
  let pixelsHigh: Int
  static let standard = Desktop(pixelsWide: 5120, pixelsHigh: 2880)
  var pitch: Int { (pixelsWide * 4 + 255) & ~255 }
  var bytes: Int { pitch * pixelsHigh }
  var stripCount: Int { self == .standard ? 48 : 32 }
  var stripBytes: Int { bytes / stripCount }

  private init(pixelsWide: Int, pixelsHigh: Int) {
    self.pixelsWide = pixelsWide
    self.pixelsHigh = pixelsHigh
  }

  static func fit(_ w: Int, _ h: Int) -> Desktop {
    guard w > 0, h > 0 else { return .standard }
    let scale = min(1, 6144 / Double(max(w, h)), sqrt(16_777_216 / (Double(w) * Double(h))))
    let result = Desktop(
      pixelsWide: Int(Double(w) * scale / 2) * 2,
      pixelsHigh: Int(Double(h) * scale / 2) * 2)
    return result.valid ? result : .standard
  }

  private var valid: Bool {
    (960...6144).contains(pixelsWide) && (960...6144).contains(pixelsHigh)
      && pixelsWide.isMultiple(of: 2) && pixelsHigh.isMultiple(of: 2)
      && pixelsWide * pixelsHigh <= 16_777_216
  }

  var payload: Data {
    Data([
      UInt8(pixelsWide >> 8), UInt8(pixelsWide & 255),
      UInt8(pixelsHigh >> 8), UInt8(pixelsHigh & 255),
    ])
  }

  init(payload: Data) throws {
    let p = Array(payload)
    guard p.count == 4 else { throw Fault.invalid }
    self.init(pixelsWide: Int(p[0]) * 256 + Int(p[1]), pixelsHigh: Int(p[2]) * 256 + Int(p[3]))
    guard valid else { throw Fault.invalid }
  }
}
