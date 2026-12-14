import CryptoKit
import Foundation

func testDesktop() throws {
  for (w, h) in [(6016, 2538), (3440, 1440), (1920, 1080), (2160, 3840), (5120, 2880)] {
    let desktop = Desktop.fit(w, h)
    precondition(desktop.pixelsWide == w && desktop.pixelsHigh == h)
    let decoded = try Desktop(payload: desktop.payload)
    precondition(decoded == desktop && desktop.bytes == desktop.stripBytes * desktop.stripCount)
  }
  let large = Desktop.fit(7680, 4320)
  precondition(large.pixelsWide * large.pixelsHigh <= 16_777_216)
  precondition(Desktop.fit(0, 0) == .standard)
  for bad in [Data(), Data([0, 0, 0, 0]), Data([255, 255, 255, 255]), Data([8, 1, 8, 0])] {
    rejects { _ = try Desktop(payload: bad) }
  }
  for desktop in [Desktop.fit(6016, 2538), Desktop.fit(3440, 1440)] { try pixels(desktop) }
  for (hostSupport, viewerSupport, rate) in [
    (true, true, 100), (true, true, 144), (true, true, 50), (false, true, 90), (true, false, 90),
  ] {
    var sockets: [Int32] = [-1, -1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
    let a = Wire(fd: sockets[0])
    let b = Wire(fd: sockets[1])
    let first = Curve25519.KeyAgreement.PrivateKey()
    let second = Curve25519.KeyAgreement.PrivateKey()
    let done = DispatchSemaphore(value: 0)
    let wide = Desktop.fit(6016, 2538)
    let expected: Desktop = hostSupport && viewerSupport ? wide : .standard
    DispatchQueue.global().async {
      defer { done.signal() }
      let host = try! Session(
        a, identity: first, peer: second.publicKey.rawRepresentation, host: true, offerRate: 120,
        desktopOffer: hostSupport ? .standard : nil)
      precondition(host.desktop == expected && host.refreshRate == min(rate, 120))
      try! host.send(Data([42]))
    }
    let viewer = try Session(
      b, identity: second, peer: first.publicKey.rawRepresentation, host: false, offerRate: rate,
      desktopOffer: viewerSupport ? wide : nil)
    precondition(viewer.desktop == expected && viewer.refreshRate == min(rate, 120))
    precondition((viewer.tileRate != nil) == (expected == .standard))
    let msg = try viewer.receive(limit: 1)
    precondition(msg == Data([42]) && done.wait(timeout: .now() + 3) == .success)
  }
  print(
    "PASS desktop bounds, ultrawide lossless frames, negotiated size, refresh cap and mixed capabilities"
  )
}
