// Makes the DoomerFM app icon from assets/source.png.
// Usage: swift icon.swift <source.png> <output folder>
// Output: AppIcon.icns, the full color image on a white rounded square.
import Cocoa

let src = NSImage(contentsOfFile: CommandLine.arguments[1])!.cgImage(forProposedRect: nil, context: nil, hints: nil)!
let out = URL(fileURLWithPath: CommandLine.arguments[2])

func context(_ px: Int) -> CGContext {
    CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: px * 4,
              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func save(_ ctx: CGContext, _ url: URL) {
    try! NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!.write(to: url)
}

func appIcon(_ px: Int) -> CGContext {
    let ctx = context(px)
    let s = CGFloat(px)
    ctx.addPath(CGPath(roundedRect: CGRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8), cornerWidth: s * 0.18, cornerHeight: s * 0.18, transform: nil))
    ctx.setFillColor(.white)
    ctx.fillPath()
    // The image fits in the square with a margin, and keeps its aspect ratio.
    let box = s * 0.72, k = box / CGFloat(max(src.width, src.height))
    let w = CGFloat(src.width) * k, h = CGFloat(src.height) * k
    ctx.interpolationQuality = .high
    ctx.draw(src, in: CGRect(x: (s - w) / 2, y: (s - h) / 2, width: w, height: h))
    return ctx
}

let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    save(appIcon(s), set.appendingPathComponent("icon_\(s)x\(s).png"))
    save(appIcon(s * 2), set.appendingPathComponent("icon_\(s)x\(s)@2x.png"))
}
let iconutil = Process()
iconutil.launchPath = "/usr/bin/iconutil"
iconutil.arguments = ["-c", "icns", set.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try! iconutil.run()
iconutil.waitUntilExit()
