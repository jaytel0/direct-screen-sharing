func testHiDPI() {
  let wide = HiDPI(width: 6016, height: 2538)
  precondition(wide.sizes.map { $0.w } == [3008, 2816, 2560, 2304, 2048, 1920])
  for item in wide.sizes {
    precondition(item.w * 27 == item.h * 64)
    precondition(wide.supports(item, pixels: .init(w: item.w * 2, h: item.h * 2)))
    precondition(!wide.supports(item, pixels: item))
    precondition(!wide.supports(item, pixels: .init(w: item.w * 2, h: item.h)))
  }
  let retina = HiDPI(width: 5120, height: 2880)
  precondition(retina.sizes.count == 6 && retina.sizes[0] == .init(w: 2560, h: 1440))
  precondition(retina.sizes.allSatisfy { $0.w * 9 == $0.h * 16 })
  precondition(!retina.supports(.init(w: 1280, h: 960), pixels: .init(w: 2560, h: 1920)))
  precondition(HiDPI(width: 1920, height: 1080).sizes.count == 1)
  precondition(HiDPI(width: 3002, height: 2000).sizes.count == 1)
  precondition(HiDPI(width: 0, height: 0).sizes.isEmpty)
  print("PASS exact-aspect HiDPI sizes and low-resolution duplicate filtering")
}
