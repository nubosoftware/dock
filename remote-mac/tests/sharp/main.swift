// A large change, such as another tab, must become sharp although the screen is still afterwards. Keys are throwaway.
import AppKit
import Accelerate
import Network
import VideoToolbox
setvbuf(stdout, nil, _IOLBF, 0)
_ = NSApplication.shared; NSApp.setActivationPolicy(.prohibited)
var bad = 0
func ok(_ b: Bool, _ s: String) { if !b { bad += 1 }; print(b ? "ok  " : "FAIL", s) }
final class Mem: Vault { var d: Data?; func load() throws -> Data? { d }; func save(_ x: Data) throws { d = x } }
/// Waiting for something to happen gets extra time, so that a busy computer passes too.
func wait(_ t: Double, _ f: () -> Bool) { let e = Date().addingTimeInterval(t > 1 ? t * 4 : t); while !f() && Date() < e { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
func pause(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }
/// The brightness of a picture, without the padding of its rows. The decoder's own layout may be compressed, so it is copied first.
func luma(_ from: CVPixelBuffer) -> [Float] {
  var s: VTPixelTransferSession?, copy: CVPixelBuffer?
  VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &s)
  CVPixelBufferCreate(nil, CVPixelBufferGetWidth(from), CVPixelBufferGetHeight(from), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &copy)
  let b = copy!; guard VTPixelTransferSessionTransferImage(s!, from: from, to: b) == noErr else { fatalError("cannot read a picture") }
  CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
  let w = CVPixelBufferGetWidthOfPlane(b, 0), h = CVPixelBufferGetHeightOfPlane(b, 0), row = CVPixelBufferGetBytesPerRowOfPlane(b, 0), p = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
  var out = [Float](repeating: 0, count: w * h); out.withUnsafeMutableBufferPointer { o in for y in 0..<h { vDSP_vfltu8(p + y * row, 1, o.baseAddress! + y * w, 1, vDSP_Length(w)) } }; return out }
/// Mean squared error: about 2 looks sharp, and text is soft from about 10.
func error(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Float { vDSP.meanSquare(vDSP.subtract(luma(a), luma(b))) }

/// Shows a page, and another one after `turn`. Between them and afterwards it gives nothing, like a still screen.
final class Pages: FrameSource { var onFrame: ((CVPixelBuffer, UInt64) -> Void)?, onStop: ((String) -> Void)?
  let q: DispatchQueue, t: TestSource; private(set) var given: [CVPixelBuffer] = []; private var pages: [CVPixelBuffer] = []
  init(_ q: DispatchQueue) { self.q = q; t = TestSource(queue: q, width: 1920, height: 1080) }
  // The test picture scrolls, so its 40th frame is another page.
  func start() { t.onFrame = { [weak self] b, _ in guard let self else { return }; self.pages.append(b); if self.pages.count == 1 { self.give(b) }; if self.pages.count == 40 { self.t.stop() } }; t.start() }
  func stop() { t.stop() }
  private func give(_ b: CVPixelBuffer) { given.append(b); onFrame?(b, nowUs()) }
  var ready: Bool { q.sync { pages.count == 40 } }
  func turn() { q.sync { give(pages[39]) } } }

let ht = try Trust(vault: Mem()), v = try Trust(vault: Mem()); try ht.add(viewer: Device(key: v.identity.publicKey, name: "One"))
var source: Pages?
/// As on a slow link, where the pacer has lowered the rate.
var o = Host.Options(identity: ht.identity, trusted: { ht.viewer($0)?.name }, port: 47171, loopbackOnly: true, advertise: false, dryRunInput: true, bitrate: 6_000_000)
o.makeSource = { q, _ in let s = Pages(q); DispatchQueue.main.async { source = s }; return s }; o.makePointer = { nil }
let h = Host(o); try h.start(); wait(2) { h.listeningPort != 0 }
let view = Viewer(); var pictures: [CVPixelBuffer] = []
view.onPicture = { b, _ in DispatchQueue.main.async { pictures.append(b) } }
view.connect(to: .hostPort(host: "127.0.0.1", port: 47171), identity: v.identity, hostKey: ht.identity.publicKey)
wait(5) { source?.ready == true && !pictures.isEmpty }; pause(4)

pictures = []; let t0 = Date(); source!.turn(); wait(5) { !pictures.isEmpty }
let page = source!.given.last!, first = error(page, pictures[0])
print(String(format: "     the first picture of another page: error %.1f", first))
var last = first; wait(3) { if let p = pictures.last { last = error(page, p) }; return last <= 2.5 }
ok(last <= 2.5, String(format: "it becomes sharp although the screen is still: error %.1f after %.1f s and %d pictures", last, Date().timeIntervalSince(t0), pictures.count))
// The host goes on a little past what this test calls sharp.
var n = -1; wait(3) { if pictures.count == n { return true }; n = pictures.count; pause(0.5); return false }
n = pictures.count; pause(1.5); ok(pictures.count == n, "and then nothing more is sent: \(pictures.count - n) pictures")
ok(source!.given.count == 2, "the screen itself gave only two pictures")
view.close(); h.stop()
print(bad == 0 ? "ALL OK" : "\(bad) FAILED"); exit(bad == 0 ? 0 : 1)
