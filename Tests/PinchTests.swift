import AppKit

// AppKit to wire to AppKit. No event is posted to the desktop.
func pinchTests() throws {
  let bounds = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
  let encoder = JSONEncoder()
  let decoder = JSONDecoder()
  for (phase, amount, expected): (Int64, Double, NSEvent.Phase) in [
    (1, 0, .began), (2, 0.125, .changed), (2, -0.25, .changed), (4, 0, .ended), (8, 0, .cancelled),
  ] {
    let input = Input(kind: .move, x: 0.5, y: 0.25, phase: phase, zoom: amount)
    let wire = try encoder.encode(input)
    let received = try decoder.decode(Input.self, from: wire)
    precondition(received.valid && received.zoom == amount && received.phase == phase)
    let event = received.event(in: bounds)!
    precondition(event.type.rawValue == 29 && event.location == CGPoint(x: -1280, y: 360))
    precondition(event.getIntegerValueField(CGEventField(rawValue: 110)!) == 8)

    // The other Mac's apps must see an ordinary pinch.
    let pinch = NSEvent(cgEvent: event)!
    precondition(pinch.type == .magnify && pinch.phase == expected)
    precondition(abs(pinch.magnification - amount) < 0.0001)
    var again = Input(kind: .move)
    precondition(again.readPinch(pinch) && again.phase == phase && again.kind == .move)

    // An older host moves the pointer to where it already is.
    struct OldInput: Decodable {
      let kind: Input.Kind
      let x: Double
    }
    let old = try decoder.decode(OldInput.self, from: wire)
    precondition(old.kind == .move && old.x == 0.5)
  }
  precondition(Input(kind: .move).event(in: bounds)?.type == .mouseMoved)
  for invalid in [
    Input(kind: .scroll, phase: 2, zoom: 0.1), Input(kind: .move, phase: 0, zoom: 0.1),
    Input(kind: .move, phase: 2, zoom: 17), Input(kind: .move, phase: 2, zoom: .nan),
  ] {
    precondition(!invalid.valid && invalid.event(in: bounds) == nil)
  }
  print("PASS trackpad pinch amounts, phases, position, older hosts and invalid values")
}
