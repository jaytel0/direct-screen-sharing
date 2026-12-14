import Compression
import Foundation

// Independent horizontal strips keep the previous frame valid when nothing changes.
// Encode in parallel, then send in index order. A zero length means "reuse".
let bands = 48
let rowsPerBand = height / bands
let bandBytes = rowsPerBand * strideBytes
final class Band {
  var payload = Data()
  let bandBytes: Int
  let work, previous: UnsafeMutablePointer<UInt8>
  init(_ size: Int) {
    bandBytes = size
    work = .allocate(capacity: size)
    previous = .allocate(capacity: size)
  }
  var first = true
  deinit {
    work.deallocate()
    previous.deallocate()
  }
  func encode(_ src: UnsafePointer<UInt8>) {
    if !first && memcmp(src, previous, bandBytes) == 0 {
      payload = Data()
      return
    }
    first = false
    memcpy(previous, src, bandBytes)
    let n = compression_encode_buffer(work, bandBytes - 1, src, bandBytes, nil, COMPRESSION_LZ4)
    if n == 0 {
      payload = Data(bytes: src, count: bandBytes)
    } else {
      payload = Data(bytes: work, count: n)
    }
  }
}
final class Encoder {
  let strips: [Band]
  let bands, bandBytes: Int
  init(_ desktop: Desktop = .standard) {
    bands = desktop.stripCount
    bandBytes = desktop.stripBytes
    strips = (0..<desktop.stripCount).map { _ in Band(desktop.stripBytes) }
  }
  func encode(_ src: UnsafeRawPointer) -> Data {
    DispatchQueue.concurrentPerform(iterations: bands) { [bandBytes] i in
      self.strips[i].encode((src + i * bandBytes).assumingMemoryBound(to: UInt8.self))
    }
    var data = Data()
    data.reserveCapacity(strips.reduce(4 * bands) { $0 + $1.payload.count })
    for strip in strips {
      withUnsafeBytes(of: UInt32(strip.payload.count).littleEndian) { data.append(contentsOf: $0) }
      data.append(strip.payload)
    }
    return data
  }
}
final class Decoder {
  private let previous: UnsafeMutableRawPointer
  private let bands, bandBytes: Int
  init(_ desktop: Desktop = .standard) {
    bands = desktop.stripCount
    bandBytes = desktop.stripBytes
    previous = .allocate(byteCount: desktop.bytes, alignment: 64)
  }
  private var first = true
  deinit { previous.deallocate() }
  func decode(_ data: Data, into dst: UnsafeMutableRawPointer) throws {
    try data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
      var ranges = [Range<Int>]()
      var offset = 0
      for _ in 0..<bands {
        guard offset + 4 <= b.count else { throw Fault.invalid }
        let n = Int(UInt32(littleEndian: b.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
        offset += 4
        guard n <= bandBytes, offset + n <= b.count, n > 0 || !first else { throw Fault.invalid }
        ranges.append(offset..<(offset + n))
        offset += n
      }
      guard offset == b.count else { throw Fault.invalid }
      let pieces = ranges
      let lock = NSLock()
      var invalid = false
      DispatchQueue.concurrentPerform(iterations: bands) { [bandBytes] i in
        let range = pieces[i]
        let p = self.previous + i * bandBytes
        let input = b.baseAddress! + range.lowerBound
        if range.count == bandBytes {
          memcpy(p, input, bandBytes)
        } else if !range.isEmpty {
          let decoded = compression_decode_buffer(
            p.assumingMemoryBound(to: UInt8.self), bandBytes,
            input.assumingMemoryBound(to: UInt8.self), range.count, nil, COMPRESSION_LZ4)
          if decoded != bandBytes {
            lock.lock()
            invalid = true
            lock.unlock()
            return
          }
        }
        memcpy(dst + i * bandBytes, p, bandBytes)
      }
      guard !invalid else { throw Fault.invalid }
      first = false
    }
  }
}
