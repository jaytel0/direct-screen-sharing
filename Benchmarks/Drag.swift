import Darwin
import Foundation

// A synthetic 5K screen with a large moving window. Run every codec on
// identical pixels. Exclude drawing, encryption, networking and display.
private final class Desktop {
  private let background = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
  private let window = UnsafeMutableRawPointer.allocate(byteCount: 2880 * 1760 * 4, alignment: 64)

  init() {
    var state: UInt32 = 192990
    for y in 0..<height {
      let row = (background + y * strideBytes).assumingMemoryBound(to: UInt32.self)
      for x in 0..<width {
        state = state &* 1_664_525 &+ 1_013_904_223
        let c = UInt32((x / 20 + y / 32) % 192)
        row[x] = 0xfff8_0000 + (c << 8) + c + (state >> 30)
      }
    }
    for y in 0..<1760 {
      let row = (window + y * 2880 * 4).assumingMemoryBound(to: UInt32.self)
      for x in 0..<2880 {
        if (y > 1450 || (880..<1190).contains(y)) && x % 296 > 18 {
          state = state &* 1_664_525 &+ 1_013_904_223
          row[x] = 0xff00_0000 | (state >> 8)
        } else if x % 9 == 0 && y % 31 < 22 {
          row[x] = 0xff33_3333
        } else {
          row[x] = y < 300 ? 0xff26_2627 : 0xfffa_fafa
        }
      }
    }
  }

  func draw(_ frame: Int, into p: UnsafeMutableRawPointer, editing: Bool) {
    let x = 1080 + Int(610 * sin(Double(frame) * 0.42))
    let y = 500 + Int(386 * cos(Double(frame) * 0.57))
    memcpy(p, background, frameBytes)
    for j in 0..<1760 {
      let row = p + (y + j) * strideBytes + x * 4
      memcpy(row, window + j * 2880 * 4, 2880 * 4)
      if editing {
        // Touch all three color channels on one pixel in every 16.
        let pixels = row.assumingMemoryBound(to: UInt32.self)
        let change = UInt32((frame + j) % 73) * 0x0001_0203
        for i in stride(from: 0, to: 2880, by: 16) { pixels[i] ^= change }
      }
    }
  }

  deinit {
    background.deallocate()
    window.deallocate()
  }
}

@main struct Drag {
  private enum Format: String { case strips, tiles, residuals }

  private static func measure(_ scene: Desktop, format: Format, editing: Bool = false) throws {
    var image = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
    var old = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
    let frames = (0..<4).map { _ in
      UnsafeMutableRawBufferPointer.allocate(byteCount: frameBytes, alignment: 64)
    }
    defer {
      image.deallocate()
      old.deallocate()
      for frame in frames { frame.deallocate() }
    }
    let tiles = format != .strips
    let encoder = tiles ? try TileEncoder(residuals: format == .residuals) : nil
    let decoder =
      tiles ? try TileDecoder(buffers: frames, residuals: format == .residuals) : nil
    let strips = tiles ? nil : Encoder()
    let legacy = tiles ? nil : Decoder()
    var times = [Double]()
    var payload = 0
    for i in 0..<105 {
      try autoreleasepool {
        scene.draw(i, into: image, editing: editing)
        let slot = i % frames.count
        let out = frames[slot].baseAddress!
        let start = DispatchTime.now().uptimeNanoseconds
        let packet: Data
        if let encoder, let decoder {
          let previous = i == 0 ? nil : DSSImage(pixels: old, pitch: strideBytes)
          let bytes = try encoder.encode(
            DSSImage(pixels: image, pitch: strideBytes), previous: previous, damage: .full)
          packet = Data(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes.baseAddress!), count: bytes.count,
            deallocator: .none)
          try decoder.decode(packet, into: slot)
        } else {
          packet = strips!.encode(image)
          try legacy!.decode(packet, into: out)
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        precondition(memcmp(image, out, frameBytes) == 0)
        if i >= 5 {
          times.append(Double(elapsed) / 1e6)
          payload += packet.count
        }
        swap(&old, &image)
      }
    }
    times.sort()
    print(
      format.rawValue,
      String(
        format: "median %.2f ms, p95 %.2f ms, mean %.2f MB/frame", times[49], times[94],
        Double(payload) / 1e8))
  }
  static func main() throws {
    let screen = Desktop()
    print("100 rapid 5K drags, encode + decode only, each frame compared byte for byte")
    try measure(screen, format: .strips)
    try measure(screen, format: .tiles)
    try measure(screen, format: .residuals)
    print("Same moves with simultaneous pixel edits")
    try measure(screen, format: .tiles, editing: true)
    try measure(screen, format: .residuals, editing: true)
  }
}
