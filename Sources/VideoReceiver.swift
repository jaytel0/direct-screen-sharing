import Foundation

// This is the only video reader on the authenticated session. Decode all
// deltas in order, even when presentation skips intermediate states.
final class VideoReceiver {
  private let session: Session
  private let presenter: Presenter
  private let events: DispatchQueue

  init(session: Session, presenter: Presenter, events: DispatchQueue) {
    self.session = session
    self.presenter = presenter
    self.events = events
  }

  func receive(
    onDockReturn: (UInt16) -> Void, onClipboardReady: () -> Void,
    onCursor: (CursorShape) -> Void, firstImage: @escaping () -> Void
  ) throws {
    let buffers = try presenter.makeBuffers()
    defer { withExtendedLifetime(buffers) {} }
    let slots = buffers.map { $0.pixels }
    let tiles =
      session.tileRate != nil ? try TileDecoder(buffers: slots, residuals: session.residuals) : nil
    let legacy = tiles == nil ? Decoder() : nil
    var first = true
    var available = DisplaySlots(buffers)
    var previous: Int?
    let decodeRate = FrameRate("Decode")
    while true {
      try autoreleasepool {
        let packet =
          try tiles == nil
          ? session.receive(limit: frameBytes + bands * 4)
          : session.receiveFrame(
            onDockReturn: onDockReturn, onClipboardReady: onClipboardReady, onCursor: onCursor)
        let start = FrameRate.time
        let slot = try available.next(excluding: previous)
        let buffer = buffers[slot]
        try buffer.write(referencing: previous.map { buffers[$0] }) {
          if let tiles {
            try tiles.decode(packet, into: slot)
          } else if let legacy {
            try legacy.decode(packet, into: slots[slot].baseAddress!)
          }
        }
        previous = slot
        decodeRate.mark(size: packet.count, started: start)
        presenter.submit(DisplayFrame(buffer))
        if tiles != nil {
          events.async { [session] in
            do { try session.send(Session.decoded) } catch {
              report(session, error.localizedDescription)
            }
          }
        }
        if first {
          first = false
          firstImage()
        }
      }
    }
  }
}
