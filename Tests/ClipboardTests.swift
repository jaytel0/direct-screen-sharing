import AppKit
import CryptoKit
import Foundation

// These tests use private pasteboards. They never read or change the general
// clipboard of the Mac they run on.
private typealias Part = ClipboardContent.Part
private final class Log { var packets: [Data] = [] }

private func text(_ value: String) -> Part { Part(format: .text, data: Data(value.utf8)) }
private func settle(_ queue: DispatchQueue) { for _ in 0..<20 { queue.sync {} } }

func clipboardTests() throws {
  try formatTests()
  try inboxTests()
  pasteboardTests()
  sourceTests()
  try laneTests()
  try sessionTests()
}

private func formatTests() throws {
  let image = Part(format: .png, data: randomData(ClipboardPacket.pieceBytes * 2 + 17))
  for parts in [[text("Olá, 世界 👋\n")], [image], [text("caption"), image]] {
    let content = ClipboardContent(parts: parts)
    let decoded = try ClipboardContent(decoding: content.encoded())
    precondition(decoded == content)
  }
  for invalid in [
    [], [1, 0, 0, 0, 0], [1, 0, 0, 0, 2, 65],
    [9, 0, 0, 0, 1, 65],  // unknown format
    [1, 0, 0, 0, 1, 255],  // not UTF-8
    [1, 0, 0, 0, 1, 65, 1, 0, 0, 0, 1, 66],  // text twice
    [2, 255, 255, 255, 255, 1], [1, 0, 0, 0, 1, 65, 2],
  ] as [[UInt8]] { rejects { _ = try ClipboardContent(decoding: Data(invalid)) } }
  print("PASS clipboard text and image bytes, Unicode and malformed contents")
}

private func inboxTests() throws {
  var inbox = ClipboardInbox()
  let content = ClipboardContent(parts: [text("A")])
  let data = content.encoded()
  let start = ClipboardPacket.start(data.count)

  // An older viewer never offers clipboard packets.
  precondition(inbox.packetLimit == 2048 && !inbox.owns(start))
  rejects { _ = try inbox.receive(start) }
  precondition(!inbox.enable(for: Input(kind: .release)))
  precondition(inbox.packetLimit == 2048)

  let hello = Input(kind: .release, clipboard: ClipboardPacket.version)
  let wire = try JSONEncoder().encode(hello)
  let received = try JSONDecoder().decode(Input.self, from: wire)
  precondition(received.valid && !Input(kind: .up, clipboard: 1).valid)
  // An older host sees an ordinary release.
  struct OldInput: Decodable { let kind: Input.Kind }
  let old = try JSONDecoder().decode(OldInput.self, from: wire)
  precondition(old.kind == .release)

  precondition(inbox.enable(for: received))
  precondition(!inbox.enable(for: received))
  precondition(inbox.packetLimit == ClipboardPacket.limit && inbox.owns(start))
  for other in [Session.decoded, ViewerActivity.busy, ViewerActivity.away, wire] {
    precondition(!inbox.owns(other))
  }

  rejects { _ = try inbox.receive(ClipboardPacket.piece(data)) }
  for size in [0, ClipboardContent.limit + 1] {
    rejects { _ = try inbox.receive(ClipboardPacket.start(size)) }
  }
  rejects { _ = try inbox.receive(Data([ClipboardPacket.marker, 9, 1])) }
  rejects { _ = try inbox.receive(Data([ClipboardPacket.marker, ClipboardPacket.pieceCode])) }
  let opened = try inbox.receive(start)
  precondition(opened == nil)
  rejects { _ = try inbox.receive(ClipboardPacket.piece(data + Data([0]))) }

  // A new start replaces an unfinished one.
  _ = try inbox.receive(start)
  _ = try inbox.receive(ClipboardPacket.piece(data.prefix(2)))
  _ = try inbox.receive(start)
  let partial = try inbox.receive(ClipboardPacket.piece(data.prefix(4)))
  let complete = try inbox.receive(ClipboardPacket.piece(data.dropFirst(4)))
  precondition(partial == nil && complete == content)
  rejects { _ = try inbox.receive(ClipboardPacket.piece(data)) }
  print("PASS clipboard negotiation, older peers, packet limits and interrupted transfers")
}

private func pasteboardTests() {
  func check(_ values: [(NSPasteboard.PasteboardType, Data)], _ expected: [Part]?) {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let item = NSPasteboardItem()
    for (type, data) in values { item.setData(data, forType: type) }
    board.clearContents()
    precondition(board.writeObjects([item]))
    precondition(ClipboardContent.read(from: board)?.parts == expected, "\(values.map { $0.0 })")
  }
  let words = Data("words".utf8)
  let image = randomData(300)
  let other = randomData(400)
  let jpeg = ClipboardContent.Format.jpeg.type
  let icon = NSPasteboard.PasteboardType("com.apple.icns")
  let file = Data("file:///tmp/example.png".utf8)

  check([(.string, words)], [Part(format: .text, data: words)])
  check(
    [(.string, words), (.tiff, other), (.png, image)],
    [Part(format: .text, data: words), Part(format: .png, data: image)])
  check([(.tiff, other)], [Part(format: .tiff, data: other)])
  check([(jpeg, other)], [Part(format: .jpeg, data: other)])
  check([(NSPasteboard.PasteboardType("com.example.private"), other)], nil)
  // A file copied in Finder isn't an image. A screenshot saved to a file is.
  check([(.fileURL, file), (.string, words), (icon, other), (.tiff, other)], nil)
  check([(.fileURL, file), (.string, words), (.png, image)], [Part(format: .png, data: image)])
  for name in [
    "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
    "com.apple.is-remote-clipboard",
  ] {
    check([(.string, words), (NSPasteboard.PasteboardType(name), Data([1]))], nil)
  }

  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  let content = ClipboardContent(parts: [
    Part(format: .text, data: words), Part(format: .png, data: image),
  ])
  content.write(to: board)
  precondition(board.string(forType: .string) == "words" && board.data(forType: .png) == image)
  precondition(ClipboardContent.read(from: board) == content)
  print("PASS clipboard formats, copied files, passwords, Handoff and exact image bytes")
}

private func sourceTests() {
  let board = NSPasteboard.withUniqueName()
  defer { board.releaseGlobally() }
  func copy(_ value: String) {
    board.clearContents()
    board.setString(value, forType: .string)
  }
  let source = ClipboardSource(board: board)
  source.begin()
  copy("one")
  let first = source.next()
  precondition(first?.content.parts == [text("one")])
  precondition(source.next() == nil)

  // The cable came out before the copy arrived. Offer it again.
  source.begin()
  let again = source.next()
  precondition(again != nil && again?.change == first?.change)
  source.sent(again!.change)
  // After a complete copy, a reconnect leaves the other clipboard alone.
  source.begin()
  precondition(source.next() == nil)

  copy("two")
  let second = source.next()
  precondition(second?.content.parts == [text("two")])
  source.sent(second!.change)

  // Don't mistake an app that is still writing for an empty copy.
  board.clearContents()
  precondition(source.next() == nil)
  board.setString("three", forType: .string)
  precondition(source.next()?.content.parts == [text("three")])

  // Never retry a password after a reconnect.
  let secret = NSPasteboardItem()
  secret.setString("secret", forType: .string)
  secret.setData(Data([1]), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
  board.clearContents()
  precondition(board.writeObjects([secret]))
  precondition(source.next() == nil)
  source.begin()
  precondition(source.next() == nil)
  print("PASS one offer per copy, interrupted sends, reconnects and partly written clipboards")
}

private func laneTests() throws {
  // Three full pieces and a remainder, including the format header.
  let content = ClipboardContent(parts: [
    Part(format: .png, data: randomData(ClipboardPacket.pieceBytes * 3 + 5))
  ])
  let before = Input(kind: .keyDown, key: 1)
  let paste = Input(kind: .keyDown, key: 9, flags: CGEventFlags.maskCommand.rawValue)

  let queue = DispatchQueue(label: "test.lane")
  let log = Log()
  let finished = Log()
  let lane = InputLane(
    queue: queue, write: { log.packets.append($0) }, failed: { fatalError("\($0)") })
  queue.suspend()
  lane.send(before)
  lane.send(content) { finished.packets = log.packets }
  lane.send(paste)
  queue.async { log.packets.append(Session.decoded) }
  queue.resume()
  settle(queue)

  let packets = log.packets
  precondition(packets.count == 8)
  // A video reply passes a large image. Later input doesn't.
  precondition(packets[3] == Session.decoded)
  precondition(finished.packets == Array(packets.prefix(7)))
  let first = try JSONDecoder().decode(Input.self, from: packets[0])
  let last = try JSONDecoder().decode(Input.self, from: packets[7])
  precondition(first.key == 1 && last.key == 9)
  var inbox = ClipboardInbox()
  precondition(inbox.enable(for: Input(kind: .release, clipboard: 1)))
  var result: ClipboardContent?
  for packet in packets[1...6] where packet != Session.decoded {
    precondition(packet.count <= inbox.packetLimit && result == nil)
    result = try inbox.receive(packet)
  }
  precondition(result == content)

  // A lost connection reports once and drops everything behind it.
  let failures = Log()
  let attempts = Log()
  let broken = InputLane(
    queue: queue,
    write: {
      attempts.packets.append($0)
      if attempts.packets.count == 3 { throw Fault.closed }
    }, failed: { _ in failures.packets.append(Data()) })
  broken.send(content) { fatalError("An interrupted copy can't finish") }
  broken.send(paste)
  settle(queue)
  broken.send(paste)
  settle(queue)
  precondition(attempts.packets.count == 3 && failures.packets.count == 1)
  print("PASS paste after its data, video replies during an image and disconnected transfers")
}

// The complete exchange over an encrypted session: offer, answer between
// frames, image, then the paste that needs it.
private func sessionTests() throws {
  var fds: [Int32] = [-1, -1]
  precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
  let one = Wire(fd: fds[0])
  let two = Wire(fd: fds[1])
  let first = Curve25519.KeyAgreement.PrivateKey()
  let second = Curve25519.KeyAgreement.PrivateKey()
  let content = ClipboardContent(parts: [
    text("caption"), Part(format: .tiff, data: randomData(ClipboardPacket.pieceBytes * 9 + 1)),
  ])
  let frame = Data(repeating: 0x43, count: 8)
  let done = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    defer { done.signal() }
    do {
      let host = try Session(
        one, identity: first, peer: second.publicKey.rawRepresentation, host: true, offerRate: 120,
        offerResiduals: true)
      var inbox = ClipboardInbox()
      var copied: ClipboardContent?
      while true {
        let packet = try host.receive(limit: inbox.packetLimit)
        if inbox.owns(packet) {
          if let value = try inbox.receive(packet) { copied = value }
          continue
        }
        let input = try JSONDecoder().decode(Input.self, from: packet)
        if inbox.enable(for: input) {
          try host.sendClipboardReady()
          try frame.withUnsafeBytes { try host.sendFrame($0) }
          continue
        }
        precondition(input.key == 9 && copied == content)
        return
      }
    } catch { fatalError("Test host failed: \(error)") }
  }
  let viewer = try Session(
    two, identity: second, peer: first.publicKey.rawRepresentation, host: false, offerRate: 120,
    offerResiduals: true)
  let lane = InputLane(
    queue: DispatchQueue(label: "test.viewer"), write: { try viewer.send($0) },
    failed: { fatalError("\($0)") })
  lane.send(Input(kind: .release, clipboard: ClipboardPacket.version))
  var answers = 0
  let received = try viewer.receiveFrame(
    onDockReturn: { _ in fatalError("Unexpected Dock return") }, onClipboardReady: { answers += 1 })
  precondition(answers == 1 && received == frame)
  lane.send(content) {}
  lane.send(Input(kind: .keyDown, key: 9))
  precondition(done.wait(timeout: .now() + 5) == .success)
  print("PASS encrypted clipboard offer, answer, image and paste")
}
