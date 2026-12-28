import AppKit

// Text and one image from the Main Mac's clipboard, with their original bytes.
// Files, rich text and private app formats stay on the Mac that copied them.
struct ClipboardContent: Equatable {
  enum Format: UInt8 {
    case text = 1, png, tiff, jpeg
    var type: NSPasteboard.PasteboardType {
      switch self {
      case .text: .string
      case .png: .png
      case .tiff: .tiff
      case .jpeg: NSPasteboard.PasteboardType("public.jpeg")
      }
    }
  }
  struct Part: Equatable {
    let format: Format
    let data: Data
  }
  // An uncompressed 6K image is about 80 MB.
  static let limit = 128 * 1024 * 1024
  static let partHeader = 5
  let parts: [Part]

  // Password managers mark secrets and temporary values. A Handoff clipboard
  // came from another device, which could be the Secondary Mac itself.
  private static let skipped = Set(
    [
      "org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
      "com.apple.is-remote-clipboard",
    ].map { NSPasteboard.PasteboardType($0) })
  private static let finderIcon = NSPasteboard.PasteboardType("com.apple.icns")

  static func read(from board: NSPasteboard) -> ClipboardContent? {
    let types = Set(board.types ?? [])
    guard types.isDisjoint(with: skipped) else { return nil }
    // Finder describes a copied file with its name and icon. A screenshot app
    // can attach a file to a real image. Only the image is useful here.
    let file = types.contains(.fileURL)
    if file && types.contains(finderIcon) { return nil }
    var parts: [Part] = []
    var room = limit
    func add(_ format: Format, _ data: Data?) -> Bool {
      guard let data, !data.isEmpty, data.count + partHeader <= room else { return false }
      parts.append(Part(format: format, data: data))
      room -= data.count + partHeader
      return true
    }
    if !file { _ = add(.text, board.string(forType: .string).map { Data($0.utf8) }) }
    for format in [Format.png, .tiff, .jpeg] where types.contains(format.type) {
      if add(format, board.data(forType: format.type)) { break }
    }
    return parts.isEmpty ? nil : ClipboardContent(parts: parts)
  }

  func write(to board: NSPasteboard) {
    let item = NSPasteboardItem()
    for part in parts { item.setData(part.data, forType: part.format.type) }
    // Universal Clipboard could otherwise send this copy back and replace the
    // richer original on the Main Mac.
    board.prepareForNewContents(with: .currentHostOnly)
    board.writeObjects([item])
  }
}

extension ClipboardContent {
  func encoded() -> Data {
    var data = Data()
    data.reserveCapacity(parts.reduce(0) { $0 + $1.data.count + Self.partHeader })
    for part in parts {
      data.append(part.format.rawValue)
      data.append(ClipboardPacket.bytes(part.data.count))
      data.append(part.data)
    }
    return data
  }

  init(decoding data: Data) throws {
    var parts: [Part] = []
    var offset = data.startIndex
    while offset < data.endIndex {
      guard data.endIndex - offset > Self.partHeader, let format = Format(rawValue: data[offset]),
        !parts.contains(where: { $0.format == format })
      else { throw Fault.invalid }
      let count = ClipboardPacket.integer(data[(offset + 1)..<(offset + Self.partHeader)])
      offset += Self.partHeader
      guard count > 0, count <= data.endIndex - offset else { throw Fault.invalid }
      let bytes = data.subdata(in: offset..<(offset + count))
      if format == .text && String(data: bytes, encoding: .utf8) == nil { throw Fault.invalid }
      parts.append(Part(format: format, data: bytes))
      offset += count
    }
    guard !parts.isEmpty else { throw Fault.invalid }
    self.init(parts: parts)
  }
}

// Clipboard packets share the viewer's input stream. The marker can't start an
// Input, which is JSON, or match a one-byte video reply.
enum ClipboardPacket {
  static let version: UInt8 = 1
  static let marker: UInt8 = 0x43
  static let startCode: UInt8 = 1
  static let pieceCode: UInt8 = 2
  static let pieceBytes = 128 * 1024
  static let limit = pieceBytes + 2

  static func start(_ count: Int) -> Data { Data([marker, startCode]) + bytes(count) }
  static func piece(_ data: Data) -> Data { Data([marker, pieceCode]) + data }
  static func bytes(_ value: Int) -> Data {
    withUnsafeBytes(of: UInt32(value).bigEndian) { Data($0) }
  }
  static func integer(_ data: Data) -> Int { data.reduce(0) { $0 << 8 | Int($1) } }
}

// The Secondary Mac's side. Nothing changes until the viewer says it supports
// clipboard packets, so older viewers keep the original packet limit.
struct ClipboardInbox {
  static let inputLimit = 2048
  private(set) var enabled = false
  private var expected = 0
  private var received = Data()
  var packetLimit: Int { enabled ? ClipboardPacket.limit : Self.inputLimit }

  // Returns true once, when the viewer is waiting for an answer.
  mutating func enable(for input: Input) -> Bool {
    guard !enabled, let version = input.clipboard, version >= 1 else { return false }
    enabled = true
    return true
  }

  func owns(_ packet: Data) -> Bool { enabled && packet.first == ClipboardPacket.marker }

  mutating func receive(_ packet: Data) throws -> ClipboardContent? {
    guard owns(packet), packet.count > 2 else { throw Fault.invalid }
    let body = packet.dropFirst(2)
    switch packet[packet.startIndex + 1] {
    case ClipboardPacket.startCode:
      guard body.count == 4 else { throw Fault.invalid }
      let count = ClipboardPacket.integer(body)
      guard (1...ClipboardContent.limit).contains(count) else { throw Fault.invalid }
      expected = count
      received = Data()
      return nil
    case ClipboardPacket.pieceCode:
      guard body.count <= expected - received.count else { throw Fault.invalid }
      received.append(body)
      guard received.count == expected else { return nil }
      defer {
        expected = 0
        received = Data()
      }
      return try ClipboardContent(decoding: received)
    default: throw Fault.invalid
    }
  }
}

// The Main Mac's side. Offer each copy once. A reconnect must not replace
// something copied on the Secondary Mac with an older clipboard.
final class ClipboardSource {
  private let board: NSPasteboard
  private var offered: Int?
  private var finished: Int?
  init(board: NSPasteboard = .general) { self.board = board }

  // A copy that was interrupted by a disconnect is offered again.
  func begin() { offered = finished }

  func next() -> (content: ClipboardContent, change: Int)? {
    let change = board.changeCount
    // An app clears the clipboard before filling it. Look again next time.
    guard change != offered, board.types?.isEmpty == false else { return nil }
    offered = change
    guard let content = ClipboardContent.read(from: board) else {
      finished = change
      return nil
    }
    return (content, change)
  }

  func sent(_ change: Int) { finished = change }
}

// Input, video replies and clipboard data leave the viewer on one queue. Send
// a large image in pieces so replies keep flowing, and hold later input so a
// paste can't overtake the data it needs.
final class InputLane {
  private enum Work {
    case input(Input)
    case clipboard(ClipboardContent, sent: () -> Void)
  }
  private struct Transfer {
    let data: Data
    let sent: () -> Void
    var offset = 0
  }
  private let queue: DispatchQueue
  private let write: (Data) throws -> Void
  private let failed: (Error) -> Void
  // Used only on the queue.
  private var waiting: [Work] = []
  private var transfer: Transfer?
  private var closed = false

  init(
    queue: DispatchQueue, write: @escaping (Data) throws -> Void,
    failed: @escaping (Error) -> Void
  ) {
    self.queue = queue
    self.write = write
    self.failed = failed
  }

  func send(_ input: Input) { add(.input(input)) }
  func send(_ content: ClipboardContent, sent: @escaping () -> Void) {
    add(.clipboard(content, sent: sent))
  }

  private func add(_ next: Work) {
    queue.async {
      guard !self.closed else { return }
      self.waiting.append(next)
      if self.transfer == nil { self.attempt { try self.drain() } }
    }
  }

  private func attempt(_ work: () throws -> Void) {
    do { try work() } catch {
      closed = true
      waiting = []
      transfer = nil
      failed(error)
    }
  }

  private func drain() throws {
    while transfer == nil, !waiting.isEmpty {
      switch waiting.removeFirst() {
      case .input(let input): try write(JSONEncoder().encode(input))
      case .clipboard(let content, let sent):
        let data = content.encoded()
        try write(ClipboardPacket.start(data.count))
        transfer = Transfer(data: data, sent: sent)
        try sendPiece()
      }
    }
  }

  private func sendPiece() throws {
    guard let current = transfer else { return }
    let end = min(current.offset + ClipboardPacket.pieceBytes, current.data.count)
    try write(ClipboardPacket.piece(current.data.subdata(in: current.offset..<end)))
    if end == current.data.count {
      transfer = nil
      current.sent()
      return
    }
    transfer?.offset = end
    queue.async {
      self.attempt {
        try self.sendPiece()
        try self.drain()
      }
    }
  }
}
