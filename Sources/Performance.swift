import Foundation
import OSLog

// Local debugging only. Measure the pipeline at each boundary without
// storing image data, input values, machine names or network addresses.
final class FrameRate {
  private static let log = Logger(subsystem: "org.directscreensharing.mac", category: "frames")
  private let name: String
  private let lock = NSLock()
  private var first = 0.0
  private var last = 0.0
  private var longest = 0.0
  private var count = 0
  private var bytes = 0
  private var work = 0.0
  init(_ name: String) { self.name = name }
  static var time: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

  func mark(at now: Double = FrameRate.time, size: Int = 0, started: Double? = nil) {
    lock.lock()
    defer { lock.unlock() }
    guard now > last else { return }
    defer { last = now }
    if first == 0 || now - last > 0.5 {
      reset(now)
      return
    }
    count += 1
    bytes += size
    if let started { work += now - started }
    longest = max(longest, now - last)
    guard now - first >= 0.995 else { return }
    let fps = Int((Double(count) / (now - first)).rounded())
    let gap = Int((longest * 1000).rounded())
    if started != nil {
      let us = Int(work * 1e6 / Double(count))
      let kb = bytes / count / 1000
      Self.log.debug(
        "\(self.name,privacy:.public) \(fps,privacy:.public) fps, longest gap \(gap,privacy:.public) ms, mean \(us,privacy:.public) us, \(kb,privacy:.public) kB/frame"
      )
    } else {
      Self.log.debug(
        "\(self.name,privacy:.public) \(fps,privacy:.public) fps, longest gap \(gap,privacy:.public) ms"
      )
    }
    reset(now)
  }

  private func reset(_ now: Double) {
    first = now
    count = 0
    bytes = 0
    work = 0
    longest = 0
  }
}
