// The host's pointer. It travels apart from the video, so the viewer can show it without the video's delay.
import AppKit

protocol PointerSource: AnyObject {
    /// 0 to 65535 across the shared screen, and whether the pointer is on that screen.
    func place() -> (x: UInt32, y: UInt32, visible: Bool)
    /// A whole SHAPE message body, or nil when there is no picture.
    func shape() -> Data?
}

/// Largest picture the core accepts, in pixels.
private let maxSide = 256.0

/// Draws an image as a SHAPE body, at two pixels per point when that fits.
func shapeBody(_ image: NSImage, hotSpot: CGPoint) -> Data? {
    let longest = max(image.size.width, image.size.height)
    guard image.size.width > 0, image.size.height > 0 else { return nil }
    let scale = longest * 2 <= maxSide ? 2.0 : 1.0
    // Very large pointers are made smaller.
    let k = min(scale, maxSide / longest)
    let w = max(1, min(maxSide, (image.size.width * k).rounded(.up))), h = max(1, min(maxSide, (image.size.height * k).rounded(.up)))
    var s = rd_Shape(width: UInt32(w), height: UInt32(h), hot_x: UInt32(max(0, min(w, hotSpot.x * k))), hot_y: UInt32(max(0, min(h, hotSpot.y * k))), scale: UInt32(scale))
    var out = Data(count: 20 + Int(w) * Int(h) * 4)
    let ok = out.withUnsafeMutableBytes { p -> Bool in
        guard rd_put_shape(&s, p.bindMemory(to: UInt8.self).baseAddress, 20) == 1,
              let c = CGContext(data: p.baseAddress! + 20, width: Int(w), height: Int(h), bitsPerComponent: 8, bytesPerRow: Int(w) * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: shapeFormat) else { return false }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        // The top edges must meet, because the hot spot is measured from there.
        image.draw(in: NSRect(x: 0, y: h - image.size.height * k, width: image.size.width * k, height: image.size.height * k))
        return true
    }
    return ok ? out : nil
}

private let shapeFormat = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

/// The picture in a SHAPE body. Nil unless the core accepts it.
func readShape(_ body: Data) -> (CGImage, rd_Shape)? {
    var s = rd_Shape()
    guard body.withUnsafeBytes({ rd_parse_shape($0.bindMemory(to: UInt8.self).baseAddress, body.count, &s) }) == 1,
          let data = CGDataProvider(data: Data(body.dropFirst(20)) as CFData),
          let image = CGImage(width: Int(s.width), height: Int(s.height), bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: Int(s.width) * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: shapeFormat), provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
    return (image, s)
}

final class SystemPointer: PointerSource {
    /// Apple says that `currentSystem` will be nil in a future macOS. The pointer then has to stay in the video.
    init?() { if NSCursor.currentSystem == nil { return nil } }

    func place() -> (x: UInt32, y: UInt32, visible: Bool) {
        let b = CGDisplayBounds(CGMainDisplayID())
        guard let p = CGEvent(source: nil)?.location else { return (0, 0, false) }
        func part(_ v: Double, _ size: Double) -> UInt32 { UInt32(max(0, min(1, v / max(1, size - 1))) * 65535) }
        return (part(p.x - b.minX, b.width), part(p.y - b.minY, b.height), b.contains(p))
    }

    func shape() -> Data? {
        autoreleasepool { NSCursor.currentSystem.flatMap { shapeBody($0.image, hotSpot: $0.hotSpot) } }
    }
}

/// Goes round in a circle and changes shape every second, for measuring.
final class TestPointer: PointerSource {
    private let shapes = [NSCursor.arrow, NSCursor.iBeam].map { shapeBody($0.image, hotSpot: $0.hotSpot) }
    private let start = nowUs()
    private var seconds: Double { Double(nowUs() - start) / 1e6 }
    func place() -> (x: UInt32, y: UInt32, visible: Bool) {
        (UInt32(32768 + 20000 * cos(seconds)), UInt32(32768 + 20000 * sin(seconds)), true)
    }
    func shape() -> Data? { shapes[Int(seconds) % 2] }
}
