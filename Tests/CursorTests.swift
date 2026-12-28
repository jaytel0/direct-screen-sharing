import AppKit
import CryptoKit
import Foundation

func cursorTests() throws {
  // The standard pointers have no image before the app object exists.
  _ = NSApplication.shared
  try shapeTests()
  watchTests()
  try cursorSessionTests()
}

private func shapeTests() throws {
  guard let arrow = CursorShape(.arrow), let text = CursorShape(.iBeam) else {
    preconditionFailure("The standard pointers have no image")
  }
  precondition(arrow != text && arrow.pixels.contains { $0 != 0 })
  for (shape, original) in [(arrow, NSCursor.arrow), (text, NSCursor.iBeam)] {
    precondition(shape.packet.count <= CursorShape.limit)
    let copy = try CursorShape(decoding: shape.packet)
    precondition(copy == shape)
    guard let cursor = copy.cursor else { preconditionFailure() }
    precondition(abs(cursor.image.size.width - original.image.size.width) <= 0.5)
    precondition(abs(cursor.image.size.height - original.image.size.height) <= 0.5)
    precondition(abs(cursor.hotSpot.x - original.hotSpot.x) <= 0.5)
    precondition(abs(cursor.hotSpot.y - original.hotSpot.y) <= 0.5)
    // Drawing it again must not flip, tint or blur it.
    precondition(CursorShape(cursor) == shape)
  }
  let good = arrow.packet
  rejects { _ = try CursorShape(decoding: Data()) }
  rejects { _ = try CursorShape(decoding: good.dropLast()) }
  rejects { _ = try CursorShape(decoding: good + Data([0])) }
  // Version, a zero and an oversized side, and a hot spot outside the image.
  for (index, value): (Int, UInt8) in [(0, 2), (1, 2), (3, 2), (5, 1), (7, 1)] {
    var bad = good
    bad[index] = value
    rejects { _ = try CursorShape(decoding: bad) }
  }
  var empty = good
  empty[1] = 0
  empty[2] = 0
  rejects { _ = try CursorShape(decoding: empty) }
  let huge = NSCursor(image: NSImage(size: NSSize(width: 200, height: 20)), hotSpot: .zero)
  precondition(CursorShape(huge) == nil)

  precondition(Input(kind: .release, cursor: CursorShape.version).valid)
  precondition(!Input(kind: .move, cursor: CursorShape.version).valid)
  print("PASS pointer shape round trip, orientation, hot spot and invalid data")
}

private func watchTests() {
  guard let arrow = CursorShape(.arrow), let text = CursorShape(.iBeam) else {
    preconditionFailure()
  }
  var count: Int32 = 1
  var current: CursorShape? = arrow
  var reads = 0
  var sent: [CursorShape] = []
  let watch = CursorWatch(
    counter: { count },
    read: {
      reads += 1
      return current
    }, send: { sent.append($0) })
  watch.check()
  watch.check()
  precondition(reads == 1 && sent == [arrow])
  // The counter can move without a new shape, and a read can fail.
  count += 1
  watch.check()
  current = nil
  count += 1
  watch.check()
  precondition(reads == 3 && sent == [arrow])
  current = text
  count += 1
  watch.check()
  precondition(reads == 4 && sent == [arrow, text])
  print("PASS pointer reads only after a change and sends each shape once")
}

private func cursorSessionTests() throws {
  var fds: [Int32] = [-1, -1]
  precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
  let one = Wire(fd: fds[0])
  let two = Wire(fd: fds[1])
  let first = Curve25519.KeyAgreement.PrivateKey()
  let second = Curve25519.KeyAgreement.PrivateKey()
  guard let text = CursorShape(.iBeam) else { preconditionFailure() }
  let frame = Data(repeating: 0x50, count: 8)
  let done = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    defer { done.signal() }
    do {
      let host = try Session(
        one, identity: first, peer: second.publicKey.rawRepresentation, host: true, offerRate: 120,
        offerResiduals: true)
      let offer = try JSONDecoder().decode(
        Input.self, from: host.receive(limit: ClipboardInbox.inputLimit))
      precondition(offer.valid && offer.cursor == CursorShape.version)
      try host.sendCursor(text)
      try frame.withUnsafeBytes { try host.sendFrame($0) }
    } catch { fatalError("Test host failed: \(error)") }
  }
  let viewer = try Session(
    two, identity: second, peer: first.publicKey.rawRepresentation, host: false, offerRate: 120,
    offerResiduals: true)
  try viewer.send(
    JSONEncoder().encode(
      Input(kind: .release, clipboard: ClipboardPacket.version, cursor: CursorShape.version)))
  var shapes: [CursorShape] = []
  let received = try viewer.receiveFrame(
    onDockReturn: { _ in fatalError("Unexpected Dock return") }, onCursor: { shapes.append($0) })
  precondition(shapes == [text] && received == frame)
  precondition(done.wait(timeout: .now() + 5) == .success)
  print("PASS encrypted pointer offer, shape and following frame")
}
