import Metal
import OSLog
import QuartzCore

let shader = """
  #include <metal_stdlib>
  using namespace metal;
  struct Raster { float4 position [[position]]; float2 uv; };
  vertex Raster vs(uint index [[vertex_id]]) {
   float2 uv=float2((index<<1)&2,index&2);
   return {float4(uv*float2(2,-2)+float2(-1,1),0,1),uv};
  }
  fragment float4 fs(Raster r [[stage_in]],texture2d<float> source [[texture(0)]]) {
   constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
   return float4(source.sample(s,r.uv).rgb,1);
  }
  """

// A slot cannot be overwritten while it is cached for a resize or referenced
// by an unfinished GPU command. Superseded frames return their slot immediately.
final class DisplayFrame {
  let texture: MTLTexture
  let number: Int
  let ready = CACurrentMediaTime()
  private let gate: DispatchSemaphore
  init(_ texture: MTLTexture, number: Int, gate: DispatchSemaphore) {
    self.texture = texture
    self.number = number
    self.gate = gate
  }
  deinit { gate.signal() }
}

// AppKit only publishes layout changes. Neither a busy main thread nor a
// blocking nextDrawable() should back up the other, or delay input events.
final class Presenter {
  let layer = CAMetalLayer()
  let gpu: MTLDevice
  private let pipeline: MTLRenderPipelineState
  private let commands: MTLCommandQueue
  private let rendering = DispatchQueue(label: "display.render", qos: .userInteractive)
  private let lock = NSLock()
  private var latest: DisplayFrame?
  private var viewport: MTLViewport?
  private var scheduled = false
  private var stopped = false
  private let displayRate = FrameRate("Present")
  private let presented: (Int, Double) -> Void

  init(presented: @escaping (Int, Double) -> Void) throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
    else { throw Fault.unavailable }
    gpu = device
    commands = queue
    self.presented = presented
    layer.device = gpu
    layer.pixelFormat = .bgra8Unorm
    layer.colorspace = CGColorSpace(name: CGColorSpace.displayP3)
    layer.maximumDrawableCount = 2
    layer.displaySyncEnabled = true
    layer.isOpaque = true
    let library = try gpu.makeLibrary(source: shader, options: nil)
    let descriptor = MTLRenderPipelineDescriptor()
    descriptor.vertexFunction = library.makeFunction(name: "vs")
    descriptor.fragmentFunction = library.makeFunction(name: "fs")
    descriptor.colorAttachments[0].pixelFormat = layer.pixelFormat
    pipeline = try gpu.makeRenderPipelineState(descriptor: descriptor)
  }

  func resize(_ viewport: MTLViewport?) {
    lock.lock()
    defer { lock.unlock() }
    self.viewport = viewport
    scheduleIfNeeded()
  }

  func submit(_ frame: DisplayFrame) {
    lock.lock()
    defer { lock.unlock() }
    guard !stopped else { return }
    latest = frame
    scheduleIfNeeded()
  }

  func stop() {
    lock.lock()
    defer { lock.unlock() }
    stopped = true
    latest = nil
  }

  private func scheduleIfNeeded() {
    guard !scheduled, !stopped, latest != nil, viewport != nil else { return }
    scheduled = true
    rendering.async { [weak self] in autoreleasepool { self?.draw() } }
  }

  private func draw() {
    let drawable = layer.nextDrawable()
    // Pick the freshest frame *after* waiting for the display, not before.
    lock.lock()
    scheduled = false
    guard let frame = latest, let viewport, !stopped else {
      lock.unlock()
      return
    }
    lock.unlock()
    guard let drawable, let cmd = commands.makeCommandBuffer() else {
      // A timeout during a Space transition must not lose the final update.
      rendering.asyncAfter(deadline: .now() + 0.02) { [weak self] in
        guard let self else { return }
        self.lock.lock()
        self.scheduleIfNeeded()
        self.lock.unlock()
      }
      return
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
    enc.setViewport(viewport)
    enc.setRenderPipelineState(pipeline)
    enc.setFragmentTexture(frame.texture, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
    cmd.addCompletedHandler { [frame] _ in withExtendedLifetime(frame) {} }
    let number = frame.number
    let ready = frame.ready
    drawable.addPresentedHandler { [presented, displayRate] d in
      if d.presentedTime > 0 {
        displayRate.mark(at: d.presentedTime, started: ready)
        presented(number, d.presentedTime)
      }
    }
    cmd.present(drawable)
    cmd.commit()
  }
}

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

  func receive(firstImage: @escaping () -> Void) throws {
    let width = session.desktop.pixelsWide
    let height = session.desktop.pixelsHigh
    let strideBytes = session.desktop.pitch
    let frameBytes = session.desktop.bytes
    let bands = session.desktop.stripCount
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = .shaderRead
    let gpu = presenter.gpu
    let buffers = try (0..<4).map { _ -> MTLBuffer in
      guard let buffer = gpu.makeBuffer(length: frameBytes, options: .storageModeShared)
      else { throw Fault.unavailable }
      return buffer
    }
    defer { withExtendedLifetime(buffers) {} }
    let textures = try buffers.map { buffer -> MTLTexture in
      guard
        let texture = buffer.makeTexture(
          descriptor: descriptor, offset: 0, bytesPerRow: strideBytes)
      else { throw Fault.unavailable }
      return texture
    }
    let slots = buffers.map {
      UnsafeMutableRawBufferPointer(start: $0.contents(), count: $0.length)
    }
    let tiles = session.tileRate != nil ? try TileDecoder(buffers: slots) : nil
    let legacy = tiles == nil ? Decoder(session.desktop) : nil
    let permits = buffers.map { _ in DispatchSemaphore(value: 1) }
    var number = 0
    let decodeRate = FrameRate("Decode")
    while true {
      try autoreleasepool {
        let packet =
          try tiles == nil ? session.receive(limit: frameBytes + bands * 4) : session.receiveFrame()
        let slot = number % buffers.count
        let start = FrameRate.time
        let gate = permits[slot]
        gate.wait()
        if let tiles {
          try tiles.decode(packet, into: slot)
          events.async { [session] in
            do { try session.send(Session.decoded) } catch {
              report(session, error.localizedDescription)
            }
          }
        } else if let legacy {
          try legacy.decode(packet, into: buffers[slot].contents())
        }
        let frame = DisplayFrame(textures[slot], number: number, gate: gate)
        decodeRate.mark(size: packet.count, started: start)
        presenter.submit(frame)
        if number == 0 { firstImage() }
        number += 1
      }
    }
  }
}
