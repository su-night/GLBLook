// A vector icon rendered directly at each macOS iconset size.
import CoreGraphics
import Foundation
import ImageIO

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ rgb: Int, _ opacity: CGFloat = 1) -> CGColor {
    let channels = [16, 8, 0].map { CGFloat((rgb >> $0) & 255) / 255 }
    return CGColor(colorSpace: space, components: channels + [opacity])!
}

func render(_ size: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    ctx.scaleBy(x: scale, y: scale)
    ctx.setLineJoin(.round)
    ctx.setLineCap(.round)

    func gradient(_ path: CGPath, _ colors: [Int], _ start: CGPoint, _ end: CGPoint) {
        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()
        let ramp = CGGradient(colorsSpace: space, colors: colors.map { color($0) } as CFArray, locations: nil)!
        ctx.drawLinearGradient(ramp, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.restoreGState()
    }
    func outline(_ path: CGPath, _ width: CGFloat, _ alpha: CGFloat) {
        ctx.setStrokeColor(color(0xffffff, alpha))
        ctx.setLineWidth(width)
        ctx.addPath(path)
        ctx.strokePath()
    }

    let tile = CGMutablePath()
    tile.move(to: CGPoint(x: 512, y: 924))
    var transform = CGAffineTransform.identity
    let quarterTurn = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1024)
    for _ in 0..<4 {
        tile.addLine(to: CGPoint(x: 662, y: 924), transform: transform)
        tile.addCurve(to: CGPoint(x: 924, y: 662), control1: CGPoint(x: 863, y: 924),
                      control2: CGPoint(x: 924, y: 863), transform: transform)
        transform = transform.concatenating(quarterTurn)
    }
    tile.closeSubpath()
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 22 * scale, color: color(0x000c25, 0.32))
    ctx.setFillColor(color(0x0d2760))
    ctx.addPath(tile)
    ctx.fillPath()
    ctx.restoreGState()
    gradient(tile, [0x146ba8, 0x0d357b, 0x14184c], CGPoint(x: 240, y: 964), CGPoint(x: 750, y: 64))
    outline(tile, 4, 0.25)

    let top = CGPoint(x: 512, y: 812), bottom = CGPoint(x: 512, y: 212), hub = CGPoint(x: 512, y: 522)
    let a = CGPoint(x: 251, y: 667), b = CGPoint(x: 773, y: 667)
    let c = CGPoint(x: 251, y: 361), d = CGPoint(x: 773, y: 361)
    func polygon(_ points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        return path
    }
    let cube = polygon([a, top, b, d, bottom, c])
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -24 * scale), blur: 32 * scale, color: color(0x001035, 0.55))
    ctx.setFillColor(color(0x50ceff))
    ctx.addPath(cube)
    ctx.fillPath()
    ctx.restoreGState()

    gradient(polygon([a, hub, bottom, c]), [0x67fcff, 0x04bedf, 0x0088ed], a, bottom)
    gradient(polygon([b, hub, bottom, d]), [0x5098ff, 0x2a57f6, 0x2538b5], b, bottom)
    gradient(polygon([a, top, b, hub]), [0xf3ffff, 0x7eeeff], top, hub)
    outline(cube, 6, 0.8)
    let seams = CGMutablePath()
    seams.addLines(between: [a, hub, b])
    seams.move(to: hub)
    seams.addLine(to: bottom)
    outline(seams, 8, 0.8)

    // Viewfinder corners fade away at the smallest Finder sizes.
    if size >= 32 {
        ctx.translateBy(x: 512, y: 512)
        let focus = CGMutablePath()
        focus.move(to: CGPoint(x: 215, y: 307))
        focus.addArc(tangent1End: CGPoint(x: 307, y: 307), tangent2End: CGPoint(x: 307, y: 215), radius: 38)
        focus.addLine(to: CGPoint(x: 307, y: 215))
        for _ in 0..<4 {
            outline(focus, 23, 0.86)
            ctx.rotate(by: .pi / 2)
        }
    }
    return ctx.makeImage()!
}

for points in [16, 32, 128, 256, 512] {
    for scale in 1...2 {
        let suffix = scale == 1 ? "" : "@2x"
        let url = directory.appendingPathComponent("icon_\(points)x\(points)\(suffix).png")
        let image = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(image, render(points * scale), nil)
        precondition(CGImageDestinationFinalize(image))
    }
}
