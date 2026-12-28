import CoreGraphics
import CryptoKit
import Foundation

func streamingTests() throws {
  let start = CGRect(x: 127.75, y: 63.5, width: 0.5, height: 1)
  let end = CGRect(x: 5119, y: 2879, width: 1, height: 1)
  let bits = Damage(rects: [start])
  precondition(bits.rows.prefix(2).allSatisfy { $0 == 3 })
  precondition(Damage(rects: []).rows == Damage.full.rows)
  precondition(Damage(rects: [.infinite]).rows == Damage.full.rows)
  precondition(Damage(rects: [CGRect(x: -2, y: 5, width: 10, height: 10)]).rows == Damage.full.rows)
  precondition(Damage(rects: [end]).rows.last == 1 << 39)
  let rects = [start, end]
  let attachments = NSMutableArray(array: rects.map { $0.dictionaryRepresentation })
  let expected = Damage(rects: rects).rows
  precondition(Damage(screenCaptureRects: attachments).rows == expected)
  precondition(Damage(screenCaptureRects: rects).rows == expected)
  precondition(Damage(screenCaptureRects: nil).rows == Damage.full.rows)
  let large = Array(repeating: start.dictionaryRepresentation, count: 257)
  precondition(Damage(screenCaptureRects: large).rows == Damage.full.rows)
  attachments.add(["X": 200, "Y": 500, "Width": 30])
  precondition(Damage(screenCaptureRects: attachments).rows == Damage.full.rows)
  precondition(Damage(rects: [CGRect(x: 2, y: 2, width: -1, height: 1)]).rows == Damage.full.rows)
  precondition(
    Damage(rects: [CGRect(x: CGFloat.nan, y: 2, width: 1, height: 1)]).rows == Damage.full.rows)
  print("PASS ScreenCaptureKit rectangle dictionaries, bridged values and conservative fallback")

  let box = CaptureMailbox<Int>(limited: true)
  precondition(!box.stalled(at: 1000))
  rejects { _ = try box.acknowledge() }
  precondition(box.offer(1, damage: bits, capturedAt: 999.9))
  precondition(box.take(at: 1000)?.image == 1)
  precondition(!box.stalled(at: 1012) && box.stalled(at: 1013))
  precondition(!box.offer(2, damage: bits, capturedAt: 1001))
  precondition(box.take()?.image == 2)
  precondition(box.take() == nil)
  for i in 3...300 {
    let r = CGRect(x: i % 2 == 0 ? 2000 : 4000, y: 100, width: 8, height: 8)
    precondition(!box.offer(i, damage: Damage(rects: [r]), capturedAt: 1001 + Double(i) / 100))
  }
  let restarted = try box.acknowledge(at: 1011)
  precondition(restarted.resume && restarted.capturedAt == 999.9 && !box.stalled(at: 1013))
  let last = box.take()!
  precondition(last.image == 300 && last.damage.rows[1] == (1 << 15) | (1 << 31))
  precondition(box.take() == nil)
  let secondAck = try box.acknowledge(at: 1012)
  let finalAck = try box.acknowledge(at: 1013)
  precondition(secondAck.capturedAt == 1001 && finalAck.capturedAt == 1004 && !finalAck.resume)
  precondition(!box.stalled(at: 9000))
  box.stop()
  precondition(!box.offer(301, damage: bits))
  print("PASS bounded capture, damage union and final frame after 298 queued updates")

  let quiet = CaptureMailbox<Int>(limited: true)
  rejects { try quiet.discardUnchanged() }
  precondition(quiet.offer(1, damage: bits, capturedAt: 1))
  precondition(quiet.take(at: 1)?.image == 1)
  for i in 2...50 {
    precondition(!quiet.offer(i, damage: bits))
    precondition(quiet.take()?.image == i)
    try quiet.discardUnchanged()
  }
  let original = try quiet.acknowledge()
  precondition(original.capturedAt == 1)
  precondition(!quiet.offer(51, damage: bits))
  precondition(quiet.take()?.image == 51)
  try quiet.discardUnchanged()
  precondition(quiet.take() == nil && !quiet.stalled(at: .greatestFiniteMagnitude))
  rejects { _ = try quiet.acknowledge() }
  precondition(quiet.offer(52, damage: bits))
  precondition(quiet.take()?.image == 52)
  precondition(!quiet.offer(53, damage: bits))
  precondition(quiet.take()?.image == 53)
  // The previous frame's reply can arrive during the duplicate comparison.
  let early = try quiet.acknowledge()
  precondition(!early.resume)
  precondition(!quiet.offer(54, damage: bits))
  try quiet.discardUnchanged()
  precondition(quiet.take()?.image == 54)
  try quiet.discardUnchanged()
  precondition(quiet.take() == nil && !quiet.stalled(at: .greatestFiniteMagnitude))
  print("PASS duplicate captures preserve earlier replies and never exhaust send slots")

  precondition(CaptureRate.preferred(for: 60) == 120)
  precondition(CaptureRate.preferred(for: 120) == 144)
  precondition(CaptureRate.preferred(for: 144) > 144)
  precondition(CaptureRate.preferred(for: .max) == 240)
  precondition(CaptureRate.preferred(for: .min) == 120)
  // A v1 peer must continue to see tiles == 1. Old advertisements have
  // no tileVersion and can only select the original packet format.
  struct V1Advertisement: Codable {
    let tiles: Int?
  }
  let beacon = Beacon.local(randomData(32), role: .main, ready: true)
  let current = try JSONEncoder().encode(beacon)
  let legacyView = try JSONDecoder().decode(V1Advertisement.self, from: current)
  precondition(legacyView.tiles == 1 && beacon.tileVersion == 2)
  var old = beacon
  old.tileVersion = nil
  let oldPacket = try JSONEncoder().encode(old)
  let oldPeer = try JSONDecoder().decode(Beacon.self, from: oldPacket)
  precondition(oldPeer.tiles == 1 && oldPeer.tileVersion == nil)
  for (a, b, hostV2, viewerV2, want): (Int?, Int?, Bool, Bool, Int?) in [
    (120, 60, false, false, 60), (120, 120, false, false, 120),
    (nil, 120, false, false, nil), (120, nil, false, false, nil), (144, 90, false, false, 90),
    (240, 144, true, true, 144), (480, 300, true, true, 240),
    (240, 144, true, false, 120), (144, 180, false, true, 120),
    (nil, 144, false, true, nil), (144, nil, true, false, nil),
  ] {
    var fds: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let one = Wire(fd: fds[0])
    let two = Wire(fd: fds[1])
    let first = Curve25519.KeyAgreement.PrivateKey()
    let second = Curve25519.KeyAgreement.PrivateKey()
    let done = DispatchSemaphore(value: 0)
    let returned = DispatchSemaphore(value: 0)
    let sizes = [
      4, Session.chunkBytes - 1, Session.chunkBytes, Session.chunkBytes + 1,
      // Even a final three-byte chunk starting with 0x52 belongs to the frame.
      Session.chunkBytes + 3, Session.chunkBytes * 5 + 1,
    ]
    DispatchQueue.global().async {
      defer { done.signal() }
      do {
        let host = try Session(
          one, identity: first, peer: second.publicKey.rawRepresentation, host: true, offerRate: a,
          offerResiduals: hostV2)
        precondition(host.tileRate == want)
        precondition(host.residuals == (hostV2 && viewerV2 && want != nil))
        if want != nil {
          // Nothing else is being sent on an idle desktop. The viewer must
          // process a return without waiting for another frame or replying.
          try host.sendDockReturn(0xffff)
          precondition(returned.wait(timeout: .now() + 3) == .success)
          for (i, n) in sizes.enumerated() {
            try host.sendDockReturn(UInt16(i))
            try Data(repeating: 0x52, count: n).withUnsafeBytes {
              try host.sendFrame($0)
            }
            let ack = try host.receive(limit: 1)
            precondition(ack == Session.decoded)
          }
          try host.send(Data([1, 2, 3]))
        } else {
          rejects { try host.sendDockReturn(1) }
          rejects { try host.sendClipboardReady() }
        }
      } catch { fatalError("Test host failed: \(error)") }
    }
    let viewer = try Session(
      two, identity: second, peer: first.publicKey.rawRepresentation, host: false, offerRate: b,
      offerResiduals: viewerV2)
    precondition(viewer.tileRate == want)
    precondition(viewer.residuals == (hostV2 && viewerV2 && want != nil))
    if want != nil {
      var clicks: [UInt16] = []
      for (i, n) in sizes.enumerated() {
        let data = try viewer.receiveFrame { id in
          if id == 0xffff { returned.signal() }
          clicks.append(id)
        }
        precondition(clicks == [UInt16.max] + (0...i).map(UInt16.init))
        precondition(data == Data(repeating: 0x52, count: n))
        try viewer.send(Session.decoded)
      }
      rejects { _ = try viewer.receiveFrame { _ in fatalError("Unknown Dock return") } }
    }
    precondition(done.wait(timeout: .now() + 5) == .success)
  }
  print(
    "PASS 60–240 Hz, mixed versions, legacy fallback, chunk boundaries, replies and Dock returns")
}

func tileTests() throws {
  let pitch = strideBytes + 128
  let a = UnsafeMutableRawPointer.allocate(byteCount: pitch * height, alignment: 64)
  let b = UnsafeMutableRawPointer.allocate(byteCount: pitch * height, alignment: 64)
  let slots = (0..<4).map { _ in
    UnsafeMutableRawBufferPointer.allocate(byteCount: frameBytes, alignment: 64)
  }
  defer {
    a.deallocate()
    b.deallocate()
    for slot in slots { slot.deallocate() }
  }
  let encoder = try TileEncoder()
  let decoder = try TileDecoder(buffers: slots)
  let blank = Data(count: 4)
  rejects { try decoder.decode(blank, into: 0) }
  rejects { try decoder.decode(blank, into: 5) }
  rejects { _ = try TileDecoder(buffers: [slots[0], slots[0]]) }
  var current = a
  var reference = b
  memset(a, 13, pitch * height)
  memset(b, 0, pitch * height)
  for i in 0..<42 {
    var damage = Damage.full
    if i > 0 { memcpy(current, reference, pitch * height) }
    switch i {
    case 0, 1: break
    case 2: arc4random_buf(current, pitch * height)
    case 3:
      // Exercise all color packings and the opaque raw path.
      for y in 0..<height {
        let row = (current + y * pitch).assumingMemoryBound(to: UInt32.self)
        for x in 0..<width {
          let v = row[x] & 15
          switch y % 4 {
          case 0: row[x] |= 0xff00_0000
          case 1: row[x] = 0xff70_7070 + v * 0x010101
          case 2: row[x] = 0xff80_9070 + v
          default: row[x] = 0xff80_8080 + (row[x] & 0x000f_0f0f)
          }
        }
      }
    case 4, 5, 6, 7:
      // Diagonal drag in both directions with the source crossing tile boundaries.
      let (dx, dy) = [(209, 171), (-235, 114), (317, -133), (-135, -153)][i - 4]
      for y in 240..<2550 {
        memcpy(
          current + (y + dy) * pitch + (470 + dx) * 4, reference + y * pitch + 470 * 4, 3940 * 4)
      }
    case 8:
      for y in 0..<(height - 37) {
        memcpy(current + y * pitch, reference + (y + 37) * pitch, strideBytes)
      }
    case 9: memset(current, 255, pitch * height)
    case 10:
      for y in 0..<height {
        let p = current + y * pitch
        for x in stride(from: 0, to: width, by: 32) { memset(p + x * 4, Int32(y % 255), 44) }
      }
    default:
      let x = i == 11 ? width - 1 : i * 1019 % width
      let y = i == 11 ? height - 1 : i * 607 % height
      let w = min(i * 17 % 600 + 1, width - x)
      let h = min(181, height - y)
      for r in y..<(y + h) { arc4random_buf(current + r * pitch + x * 4, w * 4) }
      damage = Damage(rects: [CGRect(x: x, y: y, width: w, height: h)])
    }
    let prior = i == 0 ? nil : DSSImage(pixels: reference, pitch: pitch)
    let packet = Data(
      try encoder.encode(DSSImage(pixels: current, pitch: pitch), previous: prior, damage: damage))
    if i == 1 { precondition(packet == blank) }
    if i == 11 { precondition(packet.count == 16) }
    if i == 0 { rejects { try decoder.decode(packet.dropLast(), into: 0) } }
    let slot = i % 4
    try decoder.decode(packet, into: slot)
    for y in 0..<height {
      precondition(
        memcmp(current + y * pitch, slots[slot].baseAddress! + y * strideBytes, strideBytes) == 0,
        "Mismatch in frame \(i) row \(y)")
    }
    swap(&current, &reference)
  }
  let copy: [UInt8] = [0, 0, 0, 0, 0, 0, 128, 64]
  for invalid in [
    [], [0, 0, 0], [0, 0, 0, 0, 0],
    [255, 255, 0, 0] + copy,  // source column -1
    [0, 0, 0, 0] + copy + copy,  // duplicate destination
    [0, 0, 0, 0, 0, 0, 0, 0, 127, 0, 2, 1],
    [0, 0, 0, 0, 255, 255, 0, 0, 0, 0, 1, 1],
    [0, 0, 0, 0, 0, 0, 255, 255, 0, 0, 1, 1, 42],
    [0, 0, 0, 0, 0, 0, 1, 128, 0, 0, 16, 1, 255],
    [0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 32, 6, 255],
  ] as [[UInt8]] { rejects { try decoder.decode(Data(invalid), into: 2) } }
  print(
    "PASS 42 byte-exact 5K frames, padded stride, large window moves, scrolling, slot recovery and malformed tiles"
  )

  // Repeated diagonal gradients can match at many nearby offsets. Move a
  // patterned window across a plain desktop and check both cost and pixels.
  let windowWidth = 2880
  let windowHeight = 1760
  var colors = [UInt32](repeating: 0xfffa_fafa, count: windowWidth * windowHeight)
  for y in 0..<windowHeight {
    for x in 0..<windowWidth {
      let u = x % 352
      let v = y % 432
      let dither = UInt32(((x & 31) * 17 + (y & 31) * 23) % 4)
      if u < 312 && v < 352 {
        let hue = UInt32((x / 352 + 7 * (y / 432)) * 9)
        let shade = UInt32((u + 352 - v) / 4) + dither
        colors[y * windowWidth + x] = 0xff00_0040 | (hue << 16) | (shade << 8) | dither
      } else {
        colors[y * windowWidth + x] += dither * 0x010101
      }
    }
  }
  let offsets = [
    (0, 0), (74, 0), (148, 0), (222, 0), (396, 128), (322, 128),
    (248, 128), (332, 214), (680, 302), (1250, 724), (2240, 1120), (2166, 1120),
  ]
  var reused = 0
  for (i, point) in offsets.enumerated() {
    memset(current, 0, pitch * height)
    colors.withUnsafeBytes { source in
      for row in 0..<windowHeight {
        memcpy(
          current + (point.1 + row) * pitch + point.0 * 4,
          source.baseAddress! + row * windowWidth * 4, windowWidth * 4)
      }
    }
    let packet = Data(
      try encoder.encode(
        DSSImage(pixels: current, pitch: pitch),
        previous: i == 0 ? nil : DSSImage(pixels: reference, pitch: pitch), damage: .full))
    if i > 0 && packet.count < 250_000 { reused += 1 }
    let slot = (i + 2) % slots.count
    try decoder.decode(packet, into: slot)
    for row in 0..<height {
      precondition(
        memcmp(current + row * pitch, slots[slot].baseAddress! + row * strideBytes, strideBytes)
          == 0)
    }
    swap(&current, &reference)
  }
  print("Gradient moves below 250 KB", reused, "of", offsets.count - 1)
  precondition(reused >= 9)
  print("PASS repeated gradients across the 5K desktop, including all four edges")
}
