import CoreGraphics
import CoreVideo
import Foundation

// The remote and local display clocks run independently. On a 60 Hz screen
// two capture opportunities per refresh reduce the wait for the next image.
// At high refresh rates a smaller margin covers jitter without doubling work.
enum CaptureRate {
  static func preferred(for displayHz: Int) -> Int {
    let hz = min(240, max(60, displayHz))
    return min(240, max(120, (hz * 6 + 4) / 5))
  }
}

// ScreenCaptureKit reports damage in physical pixels. If its metadata is
// missing or questionable, compare the whole screen. Never suppress a frame
// on the basis of an empty or malformed rectangle list.
struct Damage {
  static let rowCount = Int(DSSRows)
  static let full = Damage(rows: Array(repeating: UInt64.max, count: rowCount))
  private(set) var rows: [UInt64]

  private init(rows: [UInt64]) { self.rows = rows }

  // ScreenCaptureKit supplies an NSArray of CG rectangle dictionaries.
  // A direct cast of that array to [CGRect] silently discards all damage.
  init(screenCaptureRects value: Any?) {
    guard let array = value as? NSArray, (1...256).contains(array.count) else {
      self = .full
      return
    }
    if let dictionaries = array as? [NSDictionary] {
      var rects = [CGRect]()
      rects.reserveCapacity(dictionaries.count)
      for dictionary in dictionaries {
        guard let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else {
          self = .full
          return
        }
        rects.append(rect)
      }
      self.init(rects: rects)
    } else {
      self.init(rects: array as? [CGRect])
    }
  }

  init(rects: [CGRect]?) {
    guard let rects, !rects.isEmpty, rects.count <= 256 else {
      self = .full
      return
    }
    var bits = [UInt64](repeating: 0, count: Self.rowCount)
    for r in rects {
      guard r.size.width > 0, r.size.height > 0, r.minX >= 0, r.minY >= 0,
        r.maxX <= CGFloat(width), r.maxY <= CGFloat(height),
        r.maxX > r.minX, r.maxY > r.minY
      else {
        self = .full
        return
      }
      let left = Int(r.minX) / Int(DSSTileWidth)
      let right = (Int(ceil(r.maxX)) - 1) / Int(DSSTileWidth)
      let first = Int(r.minY) / Int(DSSTileHeight)
      let last = (Int(ceil(r.maxY)) - 1) / Int(DSSTileHeight)
      let mask = ((UInt64(1) << (right - left + 1)) - 1) << left
      for row in first...last { bits[row] |= mask }
    }
    rows = bits
  }

  mutating func include(_ earlier: Damage) {
    for i in rows.indices { rows[i] |= earlier.rows[i] }
  }
}

extension CVPixelBuffer {
  func withPixels<Result>(_ body: (DSSImage) throws -> Result) throws -> Result {
    guard CVPixelBufferLockBaseAddress(self, .readOnly) == kCVReturnSuccess else {
      throw Fault.unavailable
    }
    defer { CVPixelBufferUnlockBaseAddress(self, .readOnly) }
    let pitch = CVPixelBufferGetBytesPerRow(self)
    guard let p = CVPixelBufferGetBaseAddress(self), pitch >= strideBytes,
      CVPixelBufferGetDataSize(self) >= pitch * height
    else { throw Fault.invalid }
    return try body(DSSImage(pixels: p, pitch: pitch))
  }

  func withPixels<Result>(
    referencing previous: CVPixelBuffer?,
    _ body: (DSSImage, DSSImage?) throws -> Result
  ) throws -> Result {
    try withPixels { current in
      guard let previous else { return try body(current, nil) }
      return try previous.withPixels { try body(current, $0) }
    }
  }
}

// The encoder borrows two locked, immutable surfaces only while computing a
// delta. The result is borrowed from the encoder until the next encode.
final class TileEncoder {
  private let state: OpaquePointer
  init(residuals: Bool = false) throws {
    guard let state = DSSCreateTiles(residuals) else { throw Fault.unavailable }
    self.state = state
  }
  deinit { DSSFreeTiles(state) }

  func encode(_ image: DSSImage, previous: DSSImage?, damage: Damage) throws
    -> UnsafeRawBufferPointer
  {
    let old = previous ?? DSSImage(pixels: nil, pitch: 0)
    var bytes: UnsafeRawPointer?
    let count = DSSEncode(state, image, old, damage.rows, &bytes)
    guard let bytes, count > 0, count <= DSSPacketLimit else { throw Fault.invalid }
    return UnsafeRawBufferPointer(start: bytes, count: count)
  }
}

// Each slot has its own history. Repair only stale tiles when rotating through
// display buffers. A skipped presentation still advances the decode reference.
final class TileDecoder {
  private var stale: [[UInt64]]
  private var changed = [UInt64](repeating: 0, count: Damage.rowCount)
  private var previous: Int?
  private let buffers: [UnsafeMutableRawBufferPointer]
  private let residuals: Bool

  // The caller owns the storage and keeps it alive throughout decode.
  init(buffers: [UnsafeMutableRawBufferPointer], residuals: Bool = false) throws {
    guard buffers.count >= 2,
      buffers.allSatisfy({ $0.count >= frameBytes && $0.baseAddress != nil }),
      Set(buffers.map { $0.baseAddress }).count == buffers.count
    else { throw Fault.invalid }
    self.buffers = buffers
    self.residuals = residuals
    stale = Array(repeating: Damage.full.rows, count: buffers.count)
  }

  func decode(_ packet: Data, into slot: Int) throws {
    guard buffers.indices.contains(slot), slot != previous else { throw Fault.invalid }
    let reference = previous.flatMap { buffers[$0].baseAddress }
    let valid = packet.withUnsafeBytes {
      DSSDecode(
        $0.baseAddress, $0.count, buffers[slot].baseAddress, reference, stale[slot], &changed,
        residuals)
    }
    guard valid else {
      stale[slot] = Damage.full.rows
      throw Fault.invalid
    }
    for i in buffers.indices {
      for j in changed.indices {
        if i == slot { stale[i][j] = 0 } else { stale[i][j] |= changed[j] }
      }
    }
    previous = slot
  }
}

// A single waiting capture. Coalesce damage, not encoded deltas. The sender
// has at most two unacknowledged frames on the wire, even if the receiver
// stalls. Keep the last update when the screen stops moving.
final class CaptureMailbox<Image> {
  struct Update {
    let image: Image
    var damage: Damage
    let capturedAt: TimeInterval
  }
  struct Acknowledgement {
    let capturedAt: TimeInterval
    let resume: Bool
  }
  private let lock = NSLock()
  private var pending: Update?
  private var stopped = false
  private var running = false
  // Remember only timestamps, never the surfaces already on the wire.
  private var outstanding: [TimeInterval] = []
  private var lastProgress: TimeInterval = 0
  private let limited: Bool
  init(limited: Bool) { self.limited = limited }
  private func schedule() -> Bool {
    guard !running, !stopped, pending != nil, outstanding.count < 2 else { return false }
    running = true
    return true
  }
  func offer(
    _ image: Image, damage: Damage,
    capturedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped else { return false }
    var update = Update(image: image, damage: damage, capturedAt: capturedAt)
    if let old = pending { update.damage.include(old.damage) }
    pending = update
    return schedule()
  }
  func take(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Update? {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped, let update = pending, outstanding.count < 2 else {
      running = false
      return nil
    }
    pending = nil
    if limited {
      if outstanding.isEmpty { lastProgress = now }
      outstanding.append(update.capturedAt)
    }
    return update
  }
  func acknowledge(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws
    -> Acknowledgement
  {
    lock.lock()
    defer { lock.unlock() }
    guard limited && !outstanding.isEmpty else { throw Fault.invalid }
    let capturedAt = outstanding.removeFirst()
    lastProgress = now
    return Acknowledgement(capturedAt: capturedAt, resume: schedule())
  }
  // Only the serial sender calls this, before writing any bytes. Replies
  // for older frames consume the front of the queue, never this reservation.
  func discardUnchanged() throws {
    lock.lock()
    defer { lock.unlock() }
    guard limited, running, outstanding.popLast() != nil else { throw Fault.invalid }
  }
  // A quiet desktop never expires. Recover when TCP is still alive but
  // the peer has stopped decoding an outstanding frame.
  func stalled(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return !stopped && !outstanding.isEmpty && now - lastProgress > 12
  }
  func stop() {
    lock.lock()
    defer { lock.unlock() }
    stopped = true
    pending = nil
  }
}
