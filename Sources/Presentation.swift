import CoreVideo
import IOSurface
import Metal
import QuartzCore

// The decode queue writes to one slot while the compositor or GPU reads
// earlier ones. A slot is retained locally from acquisition through the last
// draw. WindowServer may keep using an IOSurface after the commit returns.
final class DisplayBuffer {
  enum Storage {
    case surface(IOSurface)
    case metal(MTLBuffer, MTLTexture)
  }
  let storage: Storage
  fileprivate let available = DispatchSemaphore(value: 1)

  init(device: MTLDevice?) throws {
    if let device {
      let descriptor = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
      descriptor.storageMode = .shared
      descriptor.usage = .shaderRead
      guard let b = device.makeBuffer(length: frameBytes, options: .storageModeShared),
        let t = b.makeTexture(descriptor: descriptor, offset: 0, bytesPerRow: strideBytes)
      else { throw Fault.unavailable }
      storage = .metal(b, t)
    } else {
      guard
        let surface = IOSurface(properties: [
          .width: width, .height: height, .bytesPerRow: strideBytes, .bytesPerElement: 4,
          .pixelFormat: kCVPixelFormatType_32BGRA,
        ]), surface.bytesPerRow == strideBytes, surface.allocationSize >= frameBytes,
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)?.copyPropertyList()
      else { throw Fault.unavailable }
      IOSurfaceSetValue(surface, kIOSurfaceColorSpace, p3)
      storage = .surface(surface)
    }
  }

  var pixels: UnsafeMutableRawBufferPointer {
    switch storage {
    case .surface(let s): return .init(start: s.baseAddress, count: frameBytes)
    case .metal(let b, _): return .init(start: b.contents(), count: frameBytes)
    }
  }

  func acquire() -> Bool {
    guard available.wait(timeout: .now()) == .success else { return false }
    if case .surface(let s) = storage, s.isInUse {
      available.signal()
      return false
    }
    return true
  }

  func write(referencing previous: DisplayBuffer? = nil, _ body: () throws -> Void) throws {
    guard case .surface(let s) = storage else { return try body() }
    guard s.lock(options: [], seed: nil) == 0 else { throw Fault.unavailable }
    defer { s.unlock(options: [], seed: nil) }
    guard case .surface(let old)? = previous?.storage else { return try body() }
    guard old.lock(options: .readOnly, seed: nil) == 0 else { throw Fault.unavailable }
    defer { old.unlock(options: .readOnly, seed: nil) }
    try body()
  }
}

// Only the decode queue acquires buffers. A recently used slot is missing a
// subset of the changes accumulated in an older one. Try it first, but never
// wait for a particular slot or write over the current delta reference.
struct DisplaySlots {
  private let buffers: [DisplayBuffer]
  private var order: [Int]

  init(_ buffers: [DisplayBuffer]) {
    self.buffers = buffers
    order = Array(buffers.indices)
  }

  mutating func next(excluding previous: Int?) throws -> Int {
    let deadline = FrameRate.time + 2
    repeat {
      for i in order.indices {
        let slot = order[i]
        guard slot != previous, buffers[slot].acquire() else { continue }
        if i != 0 {
          order.remove(at: i)
          order.insert(slot, at: 0)
        }
        return slot
      }
      // WindowServer releases shared surfaces without a process-local signal.
      // Yield only when the entire bounded pool is busy.
      usleep(500)
    } while FrameRate.time < deadline
    throw Fault.unavailable
  }
}

final class DisplayFrame {
  let buffer: DisplayBuffer
  let ready = CACurrentMediaTime()
  init(_ buffer: DisplayBuffer) {
    self.buffer = buffer
  }
  deinit { buffer.available.signal() }
}

// On 60 Hz displays the decoded pixels are already in the format expected
// by WindowServer. Let it composite them directly instead of waiting for a
// Metal drawable and rendering another full 5K frame at every refresh.
final class Presenter {
  let layer: CALayer
  private let content = CALayer()
  private let metal: MetalOutput?
  private let rendering = DispatchQueue(label: "display.render", qos: .userInteractive)
  private let lock = NSLock()
  private var latest: DisplayFrame?
  private var viewport: MTLViewport?
  private var scheduled = false
  private var stopped = false
  private let submitted = FrameRate("Surface commit")

  init(refreshRate: Int) throws {
    if refreshRate > 60 {
      let output = try MetalOutput()
      metal = output
      layer = output.layer
    } else {
      metal = nil
      layer = CALayer()
      layer.isOpaque = true
      layer.backgroundColor = CGColor(gray: 0, alpha: 1)
      content.contentsGravity = .resizeAspect
      content.isOpaque = true
      content.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
      layer.addSublayer(content)
    }
  }

  func makeBuffers() throws -> [DisplayBuffer] {
    try (0..<(metal == nil ? 5 : 4)).map { _ in try DisplayBuffer(device: metal?.gpu) }
  }

  func layout(size: CGSize, scale: CGFloat) {
    layer.contentsScale = scale
    if let metal {
      metal.layer.drawableSize = size
    } else {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      content.frame = layer.bounds
      CATransaction.commit()
    }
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
    let drawable = metal?.layer.nextDrawable()
    // Pick the freshest frame *after* waiting for the display, not before.
    lock.lock()
    scheduled = false
    guard let frame = latest, let viewport, !stopped else {
      lock.unlock()
      return
    }
    lock.unlock()
    switch frame.buffer.storage {
    case .surface(let surface):
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      content.contents = surface
      CATransaction.commit()
      CATransaction.flush()
      // This measures handoff only. Presentation is measured independently
      // with numbered frames and a ScreenCaptureKit readback in the benchmark.
      submitted.mark(started: frame.ready)
    case .metal(_, let texture):
      if metal?.draw(frame, texture: texture, drawable: drawable, viewport: viewport) != true {
        // A timeout during a Space transition must not lose the final update.
        rendering.asyncAfter(deadline: .now() + 0.02) { [weak self] in
          guard let self else { return }
          self.lock.lock()
          self.scheduleIfNeeded()
          self.lock.unlock()
        }
      }
    }
  }
}

// For fast displays, keep Metal's independent presentation clock. On macOS
// normal layer commits can be coalesced at 60 Hz even on a 120 Hz display.
private final class MetalOutput {
  private let displayRate = FrameRate("Present")
  let layer = CAMetalLayer()
  let gpu: MTLDevice
  private let pipeline: MTLRenderPipelineState
  private let commands: MTLCommandQueue

  init() throws {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue()
    else { throw Fault.unavailable }
    gpu = device
    commands = queue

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

  func draw(
    _ frame: DisplayFrame, texture: MTLTexture, drawable: CAMetalDrawable?,
    viewport: MTLViewport
  ) -> Bool {
    guard let drawable, let cmd = commands.makeCommandBuffer() else { return false }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .clear
    pass.colorAttachments[0].storeAction = .store
    pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
    guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else { return false }
    enc.setViewport(viewport)
    enc.setRenderPipelineState(pipeline)
    enc.setFragmentTexture(texture, index: 0)
    enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    enc.endEncoding()
    cmd.addCompletedHandler { [frame] _ in withExtendedLifetime(frame) {} }
    let ready = frame.ready
    drawable.addPresentedHandler { [displayRate] d in
      if d.presentedTime > 0 {
        displayRate.mark(at: d.presentedTime, started: ready)
      }
    }
    cmd.present(drawable)
    cmd.commit()
    return true
  }
}

private let shader = """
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
