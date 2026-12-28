import AppKit

// The Main Mac draws the pointer itself, so it moves without waiting for
// video. Only its shape comes from the Secondary Mac.
struct CursorShape: Equatable {
  static let version: UInt8 = 1
  static let scale = 2
  static let maxSide = 256
  static let headerBytes = 9
  static let limit = headerBytes + maxSide * maxSide * 4
  // Pixels. Premultiplied sRGB, tightly packed.
  let width: Int, height: Int
  let hotX: Int, hotY: Int
  let pixels: Data

  init?(_ cursor: NSCursor) {
    let size = cursor.image.size
    let w = Int((size.width * CGFloat(Self.scale)).rounded(.up))
    let h = Int((size.height * CGFloat(Self.scale)).rounded(.up))
    guard (1...Self.maxSide).contains(w), (1...Self.maxSide).contains(h),
      let context = Self.context(nil, w, h)
    else { return nil }
    let previous = NSGraphicsContext.current
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    cursor.image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
    NSGraphicsContext.current = previous
    guard let data = context.data else { return nil }
    width = w
    height = h
    hotX = min(w - 1, max(0, Int((cursor.hotSpot.x * CGFloat(Self.scale)).rounded())))
    hotY = min(h - 1, max(0, Int((cursor.hotSpot.y * CGFloat(Self.scale)).rounded())))
    pixels = Data(bytes: data, count: w * h * 4)
  }

  init(decoding packet: Data) throws {
    let bytes = [UInt8](packet.prefix(Self.headerBytes))
    guard bytes.count == Self.headerBytes, bytes[0] == Self.version else { throw Fault.invalid }
    let values = stride(from: 1, to: Self.headerBytes, by: 2).map {
      Int(bytes[$0]) << 8 | Int(bytes[$0 + 1])
    }
    guard (1...Self.maxSide).contains(values[0]), (1...Self.maxSide).contains(values[1]),
      values[2] < values[0], values[3] < values[1],
      packet.count == Self.headerBytes + values[0] * values[1] * 4
    else { throw Fault.invalid }
    width = values[0]
    height = values[1]
    hotX = values[2]
    hotY = values[3]
    pixels = Data(packet.dropFirst(Self.headerBytes))
  }

  var packet: Data {
    var data = Data([Self.version])
    for value in [width, height, hotX, hotY] {
      data.append(contentsOf: [UInt8(value >> 8), UInt8(truncatingIfNeeded: value)])
    }
    return data + pixels
  }

  var cursor: NSCursor? {
    var copy = pixels
    let image = copy.withUnsafeMutableBytes {
      Self.context($0.baseAddress, width, height)?.makeImage()
    }
    guard let image else { return nil }
    let scale = CGFloat(Self.scale)
    let size = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
    return NSCursor(
      image: NSImage(cgImage: image, size: size),
      hotSpot: NSPoint(x: CGFloat(hotX) / scale, y: CGFloat(hotY) / scale))
  }

  private static func context(_ data: UnsafeMutableRawPointer?, _ w: Int, _ h: Int) -> CGContext? {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
    return CGContext(
      data: data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
  }
}

// Reading the system pointer can take longer than a frame. An undocumented
// counter says when it changed, for about a microsecond a look. Without the
// counter, nothing is sent and the viewer keeps its arrow.
final class CursorWatch {
  private let queue = DispatchQueue(label: "cursor", qos: .userInteractive)
  private let counter: () -> Int32
  private let read: () -> CursorShape?
  private let send: (CursorShape) -> Void
  private var timer: DispatchSourceTimer?
  private var seen: Int32?
  private var last: CursorShape?

  static let systemCounter: (() -> Int32)? = {
    typealias Counter = @convention(c) () -> Int32
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGSCurrentCursorSeed")
    else { return nil }
    return unsafeBitCast(symbol, to: Counter.self)
  }()
  static func systemShape() -> CursorShape? { NSCursor.currentSystem.flatMap(CursorShape.init) }

  init(
    counter: @escaping () -> Int32, read: @escaping () -> CursorShape? = CursorWatch.systemShape,
    send: @escaping (CursorShape) -> Void
  ) {
    self.counter = counter
    self.read = read
    self.send = send
  }

  func start() {
    queue.async { [self] in
      guard timer == nil else { return }
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now(), repeating: .milliseconds(16), leeway: .milliseconds(4))
      timer.setEventHandler { [weak self] in autoreleasepool { self?.check() } }
      self.timer = timer
      timer.resume()
    }
  }

  func stop() {
    queue.async { [self] in
      timer?.cancel()
      timer = nil
    }
  }

  // Note the counter before reading. A change during the read is caught next time.
  func check() {
    let now = counter()
    guard now != seen else { return }
    seen = now
    guard let shape = read(), shape != last else { return }
    last = shape
    send(shape)
  }
}
