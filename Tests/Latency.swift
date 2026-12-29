import CoreGraphics
import Foundation
import IOSurface

func inputDeliveryTests() {
  // Stand in for the main queue and hold the first event while the reader
  // continues. The third must wait until one of the first two finishes.
  final class Events { var received: [Int] = [] }
  let events = Events()
  let queue = DispatchQueue(label: "test.post")
  let delivery = InputDelivery(queue: queue, limit: 2)
  let resume = DispatchSemaphore(value: 0)
  let readReply = DispatchSemaphore(value: 0)
  let thirdQueued = DispatchSemaphore(value: 0)
  let done = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    for i in 0..<64 {
      delivery.enqueue {
        if i == 0 { resume.wait() }
        events.received.append(i)
      }
      if i == 1 { readReply.signal() }
      if i == 2 { thirdQueued.signal() }
    }
    queue.async { done.signal() }
  }
  precondition(readReply.wait(timeout: .now() + 3) == .success)
  precondition(thirdQueued.wait(timeout: .now() + 0.02) == .timedOut)
  resume.signal()
  precondition(done.wait(timeout: .now() + 3) == .success)
  precondition(events.received == Array(0..<64))
  print("PASS bounded input delivery, reply progress and event ordering")
}

func displayBufferTests() throws {
  let buffers = try (0..<4).map { _ in try DisplayBuffer(device: nil) }
  guard case .surface(let surface) = buffers[1].storage else { preconditionFailure() }
  precondition(IOSurfaceCopyValue(surface, kIOSurfaceColorSpace) != nil)
  // Simulate a compositor lease after the local frame has been released.
  IOSurfaceIncrementUseCount(surface)
  var available = DisplaySlots(buffers)
  let index = try available.next(excluding: 0)
  precondition(index == 2)
  IOSurfaceDecrementUseCount(surface)
  try buffers[index].write { buffers[index].pixels[0] = 123 }
  try withExtendedLifetime(DisplayFrame(buffers[index])) {
    let next = try available.next(excluding: 1)
    precondition(next == 0)
    try buffers[next].write(referencing: buffers[index]) {
      buffers[next].pixels[0] = buffers[index].pixels[0]
      precondition(buffers[next].pixels[0] == 123)
    }
    withExtendedLifetime(DisplayFrame(buffers[next])) {
      precondition(!buffers[next].acquire() && !buffers[index].acquire())
    }
  }
  // Slot 0 was written most recently. With 0 as the reference, prefer
  // the next freshest, 2, then skip it when WindowServer is using it.
  let recent = try available.next(excluding: 0)
  precondition(recent == 2)
  withExtendedLifetime(DisplayFrame(buffers[recent])) {}
  guard case .surface(let leased) = buffers[recent].storage else { preconditionFailure() }
  IOSurfaceIncrementUseCount(leased)
  let fallback = try available.next(excluding: 0)
  precondition(fallback == 1)
  withExtendedLifetime(DisplayFrame(buffers[fallback])) {}
  IOSurfaceDecrementUseCount(leased)
  // A quiet viewer should alternate two buffers instead of needlessly
  // copying the entire first image into every spare 5K surface.
  var reference = fallback
  for _ in 0..<20 {
    let slot = try available.next(excluding: reference)
    precondition(slot != reference && (slot == recent || slot == fallback))
    withExtendedLifetime(DisplayFrame(buffers[slot])) {}
    reference = slot
  }
  for i in buffers.indices {
    precondition(buffers[i].acquire())
    withExtendedLifetime(DisplayFrame(buffers[i])) {}
  }
  print("PASS newest reusable display buffer, compositor leases and reference protection")
}

// A detailed window can move without being identical after translation.
// Change a few pixels on every row so a pure motion copy would be wrong.
func residualTests() throws {
  let pitch = strideBytes + 64
  var image = UnsafeMutableRawPointer.allocate(byteCount: pitch * height, alignment: 64)
  var previous = UnsafeMutableRawPointer.allocate(byteCount: pitch * height, alignment: 64)
  let slots = (0..<5).map { _ in
    UnsafeMutableRawBufferPointer.allocate(byteCount: frameBytes, alignment: 64)
  }
  defer {
    image.deallocate()
    previous.deallocate()
    for slot in slots { slot.deallocate() }
  }
  let encoder = try TileEncoder(residuals: true)
  let decoder = try TileDecoder(buffers: slots, residuals: true)
  let oldDecoder = try TileDecoder(buffers: Array(slots.suffix(2)))
  func encode(_ damage: Damage, first: Bool = false) throws -> Data {
    Data(
      try encoder.encode(
        DSSImage(pixels: image, pitch: pitch),
        previous: first ? nil : DSSImage(pixels: previous, pitch: pitch), damage: damage))
  }
  func check(_ slot: Int) {
    for row in 0..<height {
      precondition(
        memcmp(
          image + row * pitch, slots[slot].baseAddress! + row * strideBytes,
          strideBytes) == 0, "Changed pixels on row \(row)")
    }
  }

  memset(image, 0, pitch * height)
  var seed: UInt32 = 111_023
  for y in 0..<1792 {
    let pixels = (image + y * pitch).assumingMemoryBound(to: UInt32.self)
    for x in 0..<2944 {
      seed = seed &* 1_664_525 &+ 1_013_904_223
      pixels[x] = 0xff00_0000 | (seed >> 8)
    }
  }
  let full = try encode(.full, first: true)
  try decoder.decode(full, into: 0)
  try oldDecoder.decode(full, into: 0)
  check(0)
  memcpy(previous, image, pitch * height)
  for y in 0..<64 {
    let row = (image + y * pitch).assumingMemoryBound(to: UInt32.self)
    row[0] ^= 0x10
    row[127] ^= 0x20
  }
  let patch = try encode(Damage(rects: [CGRect(x: 0, y: 0, width: 128, height: 64)]))
  precondition(patch.count < 1024 && patch[5] == 0x80)
  rejects { try oldDecoder.decode(patch, into: 1) }
  rejects { try decoder.decode(patch.dropLast(), into: 1) }
  // Index flags, sizes, motion sources and ordering are checked before writes.
  for (index, value): (Int, UInt8) in [
    (0, 255), (2, 255), (5, 0xff), (7, 0x80), (8, 1), (9, 1), (10, 127), (11, 1),
  ] {
    var bad = patch
    bad[index] = value
    if index == 0 || index == 2 { bad[index + 1] = 255 }
    rejects { try decoder.decode(bad, into: 1) }
  }
  rejects { try decoder.decode(patch + patch.dropFirst(4), into: 1) }
  var broken = Data(patch.prefix(12))
  broken[6] = 1
  broken[7] = 0
  broken.append(0)
  rejects { try decoder.decode(broken, into: 1) }
  try decoder.decode(patch, into: 1)
  check(1)
  print("PASS lossless residual, version gate, invalid motion, truncation and recovery")

  var x = 0
  var y = 0
  var compact = 0
  // Follow neither a round-robin order nor the same count of available slots
  // every frame. WindowServer may still be holding older surfaces.
  for (frame, slot) in [4, 0, 2, 0, 1, 4, 3, 0, 3, 2, 1, 4, 2, 3, 1, 2].enumerated() {
    swap(&image, &previous)
    memset(image, 0, pitch * height)
    let nextX = (frame * 93 + 201) % 1211
    let nextY = (frame * 41 + 37) % 693
    for j in 0..<1792 {
      let row = image + (nextY + j) * pitch + nextX * 4
      memcpy(row, previous + (y + j) * pitch + x * 4, 2944 * 4)
      let pixels = row.assumingMemoryBound(to: UInt32.self)
      for i in stride(from: frame % 16, to: 2944, by: 16) {
        let edit = UInt32(1 + (j + frame) % 73)
        pixels[i] ^= frame.isMultiple(of: 2) ? edit : edit * 0x0001_0203
      }
    }
    let packet = try encode(.full)
    if packet.count < 4_000_000 { compact += 1 }
    try decoder.decode(packet, into: slot)
    check(slot)
    x = nextX
    y = nextY
  }
  print("Compact moving frames", compact, "of 16")
  precondition(compact >= 14)
  print("PASS padded 5K motion with live edits and nonsequential buffer reuse")
}

// The system often reports a whole window or screen for one typed letter. The
// result must be the same as for exact damage.
func coarseDamageTests() throws {
  let pitch = strideBytes + 64
  let image = UnsafeMutableRawPointer.allocate(byteCount: pitch * height, alignment: 64)
  let previous = UnsafeMutableRawPointer.allocate(byteCount: pitch * height, alignment: 64)
  let slots = (0..<2).map { _ in
    UnsafeMutableRawBufferPointer.allocate(byteCount: frameBytes, alignment: 64)
  }
  defer {
    image.deallocate()
    previous.deallocate()
    for slot in slots { slot.deallocate() }
  }
  memset(image, 0, pitch * height)
  for y in 0..<height {
    let row = (image + y * pitch).assumingMemoryBound(to: UInt32.self)
    for x in 0..<width {
      row[x] = 0xff00_0000 | UInt32((x / 9 &* 7919) ^ (y / 17 &* 104_729)) & 0xff_ffff
    }
  }
  memcpy(previous, image, pitch * height)
  let exact = try TileEncoder(residuals: true)
  let coarse = try TileEncoder(residuals: true)
  let decoder = try TileDecoder(buffers: slots, residuals: true)
  let now = DSSImage(pixels: image, pitch: pitch)
  let old = DSSImage(pixels: previous, pitch: pitch)
  try decoder.decode(Data(try coarse.encode(now, previous: nil, damage: .full)), into: 0)
  // Nothing changed, first and last pixel, and one letter across two tiles.
  for y in 0..<height { memset(image + y * pitch + strideBytes, 0xdd, pitch - strideBytes) }
  let still = try coarse.encode(now, previous: old, damage: .full).count
  precondition(still == DSSHeaderBytes)
  let letter = CGRect(x: 1270, y: 636, width: 18, height: 30)
  let corners = [
    CGRect(x: 0, y: 0, width: 1, height: 1),
    CGRect(x: width - 1, y: height - 1, width: 1, height: 1),
  ]
  for rect in corners + [letter] {
    for y in Int(rect.minY)..<Int(rect.maxY) {
      let row = (image + y * pitch).assumingMemoryBound(to: UInt32.self)
      for x in Int(rect.minX)..<Int(rect.maxX) { row[x] ^= 0x55_aa33 }
    }
  }
  let small = Data(
    try exact.encode(now, previous: old, damage: Damage(rects: corners + [letter])))
  let full = Data(try coarse.encode(now, previous: old, damage: .full))
  precondition(small == full && full.count < 8192)
  func verify(_ packet: Data, in slot: Int) throws {
    try decoder.decode(packet, into: slot)
    for y in 0..<height {
      precondition(
        memcmp(image + y * pitch, slots[slot].baseAddress! + y * strideBytes, strideBytes) == 0)
    }
  }
  try verify(full, in: 1)

  // A continuing scroll can skip the preliminary comparison. Keep the
  // unscrolled border intact, then stop abruptly and edit its last pixel.
  let region = CGRect(x: 256, y: 64, width: width - 512, height: height - 128)
  for frame in 0..<2 {
    memcpy(previous, image, pitch * height)
    for y in Int(region.minY)..<Int(region.maxY) {
      let offset = y * pitch + Int(region.minX) * 4
      memcpy(image + offset, previous + offset + 37 * pitch, Int(region.width) * 4)
    }
    let damage: Damage = frame == 0 ? .full : Damage(rects: [region])
    let scroll = Data(try coarse.encode(now, previous: old, damage: damage))
    try verify(scroll, in: frame)
  }
  memcpy(previous, image, pitch * height)
  let last = image + (height - 1) * pitch + (width - 1) * 4
  last.assumingMemoryBound(to: UInt32.self).pointee ^= 0x55_aa33
  let stopped = Data(try coarse.encode(now, previous: old, damage: .full))
  precondition(stopped.count == 16)
  try verify(stopped, in: 0)
  // Put the first difference on the last line of every tile, then touch
  // the top of one tile. A narrow scan must not reuse the earlier line hint.
  for (slot, line) in [(1, 63), (0, 0)] {
    memcpy(previous, image, pitch * height)
    let damage: Damage
    if slot == 1 {
      for y in stride(from: line, to: height, by: 64) {
        let row = (image + y * pitch).assumingMemoryBound(to: UInt32.self)
        for x in stride(from: 127, to: width, by: 128) { row[x] ^= 0x55_aa33 }
      }
      damage = .full
    } else {
      image.assumingMemoryBound(to: UInt32.self).pointee ^= 0x55_aa33
      damage = Damage(rects: [CGRect(x: 0, y: 0, width: 1, height: 1)])
    }
    try verify(Data(try coarse.encode(now, previous: old, damage: damage)), in: slot)
  }
  print("PASS coarse damage, padding, scrolling and first/last scanline edits")
}
