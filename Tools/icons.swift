// Build-time only: turns the source artwork into menu bar templates and the 1024px app icon master.
import CoreGraphics
import Foundation
import ImageIO

struct Bitmap {
    var w: Int, h: Int, px: [UInt8]  // premultiplied RGBA
    func a(_ x: Int, _ y: Int) -> UInt8 { px[(y * w + x) * 4 + 3] }
    var hasTransparency: Bool { stride(from: 3, to: px.count, by: 4).contains { px[$0] < 250 } }
}
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func context(_ w: Int, _ h: Int, _ p: UnsafeMutableRawPointer?) -> CGContext {
    CGContext(data: p, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: srgb,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}
func load(_ path: String) -> Bitmap {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let i = CGImageSourceCreateImageAtIndex(s, 0, nil) else { fatalError("cannot read \(path)") }
    var b = Bitmap(w: i.width, h: i.height, px: [UInt8](repeating: 0, count: i.width * i.height * 4))
    b.px.withUnsafeMutableBytes {
        context(i.width, i.height, $0.baseAddress).draw(i, in: CGRect(x: 0, y: 0, width: i.width, height: i.height))
    }
    return b
}
func image(_ b: Bitmap) -> CGImage {
    var px = b.px
    return px.withUnsafeMutableBytes { context(b.w, b.h, $0.baseAddress).makeImage()! }
}
func save(_ i: CGImage, _ path: String, dpi: Int = 72) {
    let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(d, i, [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi] as CFDictionary)
    guard CGImageDestinationFinalize(d) else { fatalError("cannot write \(path)") }
}
func trim(_ b: Bitmap) -> Bitmap {
    var x0 = b.w, x1 = -1, y0 = b.h, y1 = -1
    for y in 0..<b.h { for x in 0..<b.w where b.a(x, y) > 12 { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) } }
    guard x1 >= x0 else { fatalError("image is empty") }
    var o = Bitmap(w: x1 - x0 + 1, h: y1 - y0 + 1, px: [])
    for y in y0...y1 { o.px += b.px[((y * b.w + x0) * 4)..<((y * b.w + x1 + 1) * 4)] }
    return o
}

/// Black ink whose alpha is the artwork's own alpha, or its luminance when the background is opaque black.
func template(_ src: String, _ out: String) {
    var b = load(src)
    let keyed = !b.hasTransparency
    for i in stride(from: 0, to: b.px.count, by: 4) {
        var a = Double(b.px[i + 3]) / 255
        if keyed {
            let l = (0.2126 * Double(b.px[i]) + 0.7152 * Double(b.px[i + 1]) + 0.0722 * Double(b.px[i + 2])) / 255
            a = min(1, max(0, (l - 0.06) / (0.92 - 0.06)))
        }
        b.px[i] = 0; b.px[i + 1] = 0; b.px[i + 2] = 0; b.px[i + 3] = UInt8(a * 255 + 0.5)
    }
    let t = trim(b)
    let wpt = Int((18 * Double(t.w) / Double(t.h)).rounded())
    for scale in [1, 2] {
        // Area averaging: every source pixel counts, so thin gaps survive as proportional alpha.
        let w = wpt * scale, h = 18 * scale
        var o = Bitmap(w: w, h: h, px: [UInt8](repeating: 0, count: w * h * 4))
        for y in 0..<h { for x in 0..<w {
            let xs = (x * t.w / w)..<((x + 1) * t.w / w), ys = (y * t.h / h)..<((y + 1) * t.h / h)
            var sum = 0
            for sy in ys { for sx in xs { sum += Int(t.a(sx, sy)) } }
            var a = Double(sum) / Double(xs.count * ys.count * 255)
            a = pow(a, scale == 1 ? 2.2 : 2.4)  // reopen the thin gaps (lid seam, knot) that averaging greys out
            o.px[(y * w + x) * 4 + 3] = UInt8(a * 255 + 0.5)
        } }
        let clear = stride(from: 3, to: o.px.count, by: 4).filter { o.px[$0] == 0 }.count * 100 / (w * h)
        guard clear > 5, clear < 95 else { fatalError("\(out): \(clear)% transparent, expected a silhouette") }
        let name = out + (scale == 2 ? "@2x.png" : ".png")
        save(image(o), name, dpi: 72 * scale)
        print("\(name.split(separator: "/").last!): \(w)x\(h) \(keyed ? "luminance-keyed" : "source alpha"), \(clear)% fully transparent")
    }
}

func appIcon(_ src: String?, _ out: String) {
    var b: Bitmap
    if let src { b = load(src) } else {
        b = Bitmap(w: 1024, h: 1024, px: [UInt8](repeating: 0, count: 1024 * 1024 * 4))
        b.px.withUnsafeMutableBytes {
            let c = context(1024, 1024, $0.baseAddress)
            c.setFillColor(CGColor(gray: 0.16, alpha: 1))
            c.addPath(CGPath(roundedRect: CGRect(x: 112, y: 330, width: 800, height: 470), cornerWidth: 50, cornerHeight: 50, transform: nil))
            c.addPath(CGPath(roundedRect: CGRect(x: 62, y: 250, width: 900, height: 60), cornerWidth: 28, cornerHeight: 28, transform: nil))
            c.fillPath()
        }
    }
    if !b.hasTransparency {
        // Flood from the border only, so light areas inside the artwork are never punched out.
        let bg = Array(b.px[0..<3]).map(Int.init)
        func near(_ i: Int) -> Bool { (0..<3).allSatisfy { abs(Int(b.px[i * 4 + $0]) - bg[$0]) <= 18 } }
        var seen = [Bool](repeating: false, count: b.w * b.h), stack = [0, b.w - 1, (b.h - 1) * b.w, b.w * b.h - 1]
        while let i = stack.popLast() {
            if seen[i] || !near(i) { continue }
            seen[i] = true
            let x = i % b.w
            if x > 0 { stack.append(i - 1) }; if x < b.w - 1 { stack.append(i + 1) }
            if i >= b.w { stack.append(i - b.w) }; if i < b.w * (b.h - 1) { stack.append(i + b.w) }
        }
        for i in 0..<seen.count where seen[i] { for k in 0..<4 { b.px[i * 4 + k] = 0 } }
    }
    let t = trim(b), side = 1024.0, room = side * 0.82
    let k = room / Double(max(t.w, t.h)), w = Double(t.w) * k, h = Double(t.h) * k
    let c = context(1024, 1024, nil)
    c.interpolationQuality = .high
    c.draw(image(t), in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
    save(c.makeImage()!, out)
    print("app icon master 1024x1024, artwork \(Int(w))x\(Int(h)), \(src == nil ? "fallback drawing" : "from source")")
}

let a = CommandLine.arguments
switch a[1] {
case "template": template(a[2], a[3])
case "appicon": appIcon(a.count > 3 ? a[3] : nil, a[2])
default: exit(2)
}
