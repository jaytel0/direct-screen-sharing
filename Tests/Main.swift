import AppKit
import CryptoKit
import Foundation

func rejects(_ test: () throws -> Void) {
  do {
    try test()
    fatalError("Expected rejection")
  } catch {}
}
func pair(_ wrong: Bool = false) throws {
  var fds: [Int32] = [-1, -1]
  precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
  let a = Wire(fd: fds[0])
  let b = Wire(fd: fds[1])
  let first = Curve25519.KeyAgreement.PrivateKey()
  let second = Curve25519.KeyAgreement.PrivateKey()
  let fake = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
  let done = DispatchSemaphore(value: 0)
  DispatchQueue.global().async {
    defer { done.signal() }
    do {
      let peer = try Session(
        a, identity: first, peer: wrong ? fake : second.publicKey.rawRepresentation, host: true)
      precondition(!wrong)
      let msg = try peer.receive(limit: 128)
      precondition(msg == Data([1, 2, 3]))
      try peer.send(Data([4, 5]))
      try a.send(Data([0, 0, 0, 29]) + randomData(29))
    } catch { precondition(wrong) }
  }
  if wrong {
    rejects { _ = try Session(b, identity: second, peer: fake, host: false) }
  } else {
    let peer = try Session(
      b, identity: second, peer: first.publicKey.rawRepresentation, host: false)
    try peer.send(Data([1, 2, 3]))
    let response = try peer.receive(limit: 2)
    precondition(response == Data([4, 5]))
    rejects { _ = try peer.receive(limit: 20) }
    a.stop()
    rejects { _ = try peer.receive(limit: 10) }
  }
  precondition(done.wait(timeout: .now() + 3) == .success)
}
func inputs() throws {
  let bounds = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
  for kind: Input.Kind in [.down, .up, .move, .drag, .scroll, .keyUp, .keyDown, .flags] {
    let before = Input(kind: kind, x: 0.5, y: 0.25, dx: 7, dy: -22, phase: 2, momentum: 1)
    let after = try JSONDecoder().decode(Input.self, from: JSONEncoder().encode(before))
    let event = after.event(in: bounds)!
    if kind == .scroll {
      precondition(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -22)
      precondition(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 7)
      precondition(event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 1)
      precondition(event.getIntegerValueField(.scrollWheelEventScrollPhase) == 2)
    }
    if kind == .down || kind == .scroll {
      precondition(event.location == CGPoint(x: -1280, y: 360))
    }
  }
  precondition(!Input(kind: .down, x: 2).valid && !Input(kind: .scroll, dy: .infinity).valid)
  precondition(Input(kind: .down, button: 1).event(in: bounds)?.type == .rightMouseDown)
  precondition(Input(kind: .drag, button: 0).event(in: bounds)?.type == .leftMouseDragged)
  // AppKit to wire to AppKit. No event is posted to the desktop.
  for (x, y, phase, momentum): (Int32, Int32, Int64, Int64) in [
    (1, 0, 1, 0), (-13, 0, 2, 0), (3, -20, 2, 0), (0, 0, 4, 0),
    (0, -40, 0, 1), (0, -12, 0, 2), (0, 0, 0, 3), (0, 0, 8, 0),
  ] {
    let wheel = CGEvent(
      scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0)!
    wheel.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    wheel.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    wheel.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    let source = NSEvent(cgEvent: wheel)!
    var input = Input(kind: .move)
    input.readScroll(source)
    let received = try JSONDecoder().decode(Input.self, from: JSONEncoder().encode(input))
    let result = NSEvent(cgEvent: received.event(in: bounds)!)!
    precondition(received.phase == phase && received.momentum == momentum)
    precondition(result.hasPreciseScrollingDeltas && result.scrollingDeltaX == CGFloat(x))
    precondition(result.scrollingDeltaY == CGFloat(y))
    precondition(source.phase == result.phase && source.momentumPhase == result.momentumPhase)
  }
}
func pixels(_ desktop: Desktop = .standard) throws {
  let frameBytes = desktop.bytes
  let bands = desktop.stripCount
  let bandBytes = desktop.stripBytes
  let frame = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
  let out = UnsafeMutableRawPointer.allocate(byteCount: frameBytes, alignment: 64)
  defer {
    frame.deallocate()
    out.deallocate()
  }
  let enc = Encoder(desktop)
  let dec = Decoder(desktop)
  rejects { try dec.decode(Data(count: 4 * bands), into: out) }
  memset(frame, 0x2f, frameBytes)
  for i in 0..<6 {
    if i == 2 { arc4random_buf(frame + bandBytes, bandBytes) }
    if i == 3 { arc4random_buf(frame, frameBytes) }
    if i == 4 { memset(frame + frameBytes - 1, 143, 1) }
    let packet = enc.encode(frame)
    if i == 1 || i == 5 { precondition(packet.count == bands * 4) }
    try dec.decode(packet, into: out)
    precondition(memcmp(frame, out, frameBytes) == 0)
    rejects { try dec.decode(packet.dropLast(), into: out) }
  }
  rejects { try dec.decode(Data(repeating: 255, count: 100), into: out) }
}
@main struct Tests {
  @MainActor static func main() throws {
    try appearanceTests()
    try testDesktop()
    signal(SIGPIPE, SIG_IGN)
    precondition(
      !Beacon(
        role: .main, ready: true, service: "DSS4", name: "", model: "desktopcomputer", key: Data()
      ).valid)
    precondition(
      !Beacon(
        role: .main, ready: true, service: "DSS4", name: "Example", model: "unknown",
        key: randomData(32)
      ).valid)
    precondition(Role.main.canView(.secondary))
    precondition(
      !Role.secondary.canView(.main) && !Role.main.canView(.main)
        && !Role.secondary.canView(.secondary))
    for video in [false, true] {
      for ax in [false, true] {
        for viewOnly in [false, true] {
          func resolve(_ role: Role?) -> SetupStep {
            SetupStep.resolve(role: role, viewOnly: viewOnly, screen: video, input: ax)
          }
          precondition(resolve(nil) == .choose)
          precondition(resolve(.main) == .main)
          let expected: SetupStep = !video ? .screen : (ax || viewOnly ? .ready : .input)
          precondition(resolve(.secondary) == expected)
        }
      }
    }
    print("PASS 24 combinations of launch role, view-only, screen and input permissions")
    let remote = randomData(32)
    let paired = Pairing(role: .main, privateKey: randomData(32), remoteKey: remote, control: true)
    let saved = try JSONDecoder().decode(Pairing.self, from: JSONEncoder().encode(paired))
    func candidate(_ key: Data, ready: Bool = true) -> Peer {
      Peer(
        ip: "127.0.0.1",
        info: Beacon(
          role: .secondary, ready: ready, service: "DSS4", name: "Mac", model: "desktopcomputer",
          key: key))
    }
    var recovery = Recovery()
    let now = Date()
    let valid = candidate(remote)
    precondition(recovery.shouldResume(pair: saved, peer: valid, at: now))
    precondition(!recovery.shouldResume(pair: saved, peer: candidate(randomData(32)), at: now))
    precondition(
      !recovery.shouldResume(pair: saved, peer: candidate(remote, ready: false), at: now))
    precondition(!recovery.shouldResume(pair: saved, peer: nil, at: now))
    precondition(!recovery.shouldResume(pair: nil, peer: valid, at: now))
    recovery.retry(after: now)
    precondition(!recovery.shouldResume(pair: saved, peer: valid, at: now))
    precondition(recovery.shouldResume(pair: saved, peer: valid, at: now.addingTimeInterval(2)))
    recovery.connected()
    recovery.paused = true
    precondition(!recovery.shouldResume(pair: saved, peer: valid, at: now))
    print("PASS pairing round trip, wrong peer, missing cable, permissions, retry and pause")
    try pair()
    try pair(true)
    print("PASS discovery validation, roles, mutual authentication, corruption, disconnect")
    try inputs()
    print("PASS pointer, key, drag, scroll axes, phases, momentum, invalid ranges")
    try streamingTests()
    maintenanceTests()
    try tileTests()
    try pixels()
    print("PASS lossless 5K, reuse, noise, last pixel, truncation and invalid lengths")
  }
}
