// Run from the repository root with swift Tools/AppIcon/export.swift.
import AppKit
import CryptoKit
import UniformTypeIdentifiers

let master = try Data(contentsOf: URL(fileURLWithPath: "Tools/AppIcon/hummingbird.svg"))
let hash = SHA256.hash(data: master).map { String(format: "%02x", $0) }.joined()
precondition(hash == "d826d77168c9eb0efdf1226561210d74a6f46d21cdc3486aa3aa90674f35fe57")
let bird = NSImage(data: master)!
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func bitmap(_ pixels: Int, opaque: Bool = false) -> CGContext {
    let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
    return CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                     bytesPerRow: 0, space: space, bitmapInfo: alpha.rawValue)!
}

enum Style { case phone, mac, template }

func render(_ style: Style) -> CGImage {
    // Draw once at 3x for coverage of fine feathers at every output size.
    let context = bitmap(3072)
    context.scaleBy(x: 3, y: 3)
    let canvas = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    let tile = style == .mac ? canvas.insetBy(dx: 100, dy: 100) : canvas
    if style != .template {
        context.setFillColor(CGColor(srgbRed: 0.975, green: 0.982, blue: 1, alpha: 1))
        let radius: CGFloat = style == .mac ? 185 : 0
        context.addPath(CGPath(roundedRect: tile, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.fillPath()
    }
    // Keep the 800:560 viewBox intact. Offset for the visual weight of the left wing.
    let width = tile.width * (style == .template ? 1.01 : 0.91)
    let frame = CGRect(x: tile.midX - width * 0.49, y: tile.midY - width * 0.38,
                       width: width, height: width * 0.7)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    bird.draw(in: frame)
    NSGraphicsContext.restoreGraphicsState()
    return context.makeImage()!
}

func write(_ source: CGImage, _ size: Int, _ path: String, opaque: Bool = false) throws {
    let context = bitmap(size, opaque: opaque)
    context.interpolationQuality = .high
    context.draw(source, in: CGRect(x: 0, y: 0, width: size, height: size))
    let data = NSMutableData()
    let png = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(png, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(png))
    try data.write(to: URL(fileURLWithPath: path), options: .atomic)
}

let desktop = "HarcApp/Assets.xcassets"
let mobile = "HarcMobileApp/Assets.xcassets/AppIcon.appiconset/HarcMobileAppIcon.png"
try write(render(.phone), 1024, mobile, opaque: true)
let mac = render(.mac)
for points in [16, 32, 128, 256, 512] {
    let base = "\(desktop)/AppIcon.appiconset/icon_\(points)x\(points)"
    try write(mac, points, base + ".png")
    try write(mac, points * 2, base + "@2x.png")
}
try write(mac, 1024, "docs/images/app-icon.png")

// Both imagesets use the rendered alpha as a system-tinted template.
let template = render(.template)
for scale in 1...2 {
    let suffix = scale == 1 ? ".png" : "@\(scale)x.png"
    try write(template, 36 * scale, desktop + "/HarcLogo.imageset/harc-logo" + suffix)
    try write(template, 18 * scale, desktop + "/MenuBarIcon.imageset/menubar-hummingbird" + suffix)
}
