// Draws the app icon: one folder fanning out to three, on a dark tile.
// Usage: swift tools/make_icon.swift out.png   (1024 x 1024)
import AppKit

let size = 1024
let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func gradientFill(_ path: CGPath, _ top: UInt32, _ bottom: UInt32) {
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let box = path.boundingBox
    let g = CGGradient(colorsSpace: nil, colors: [color(top), color(bottom)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: box.maxY), end: CGPoint(x: 0, y: box.minY), options: [])
    ctx.restoreGState()
}

func folderPath(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) -> (back: CGPath, front: CGPath) {
    let r = w * 0.07
    let back = CGMutablePath()
    back.addRoundedRect(in: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r)
    back.addRoundedRect(in: CGRect(x: x, y: y + h - r, width: w * 0.42, height: h * 0.16 + r),
                        cornerWidth: r, cornerHeight: r)
    let front = CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h * 0.82),
                       cornerWidth: r, cornerHeight: r, transform: nil)
    return (back, front)
}

func drawFolder(x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat, front: (UInt32, UInt32), back: UInt32) {
    let p = folderPath(x: x, y: y, w: w, h: h)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -w * 0.03), blur: w * 0.08, color: color(0, 0.45))
    ctx.addPath(p.back); ctx.setFillColor(color(back)); ctx.fillPath()
    ctx.restoreGState()
    gradientFill(p.front, front.0, front.1)
}

// Tile
let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185, cornerHeight: 185, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 30, color: color(0, 0.4))
ctx.addPath(tile); ctx.setFillColor(color(0x1C2330)); ctx.fillPath()
ctx.restoreGState()
gradientFill(tile, 0x2A3446, 0x141A24)

// Source folder (amber) on the left
drawFolder(x: 170, y: 395, w: 290, h: 230, front: (0xFFC85A, 0xF29A1F), back: 0xC9761A)

// Arrows fanning out
let starts = CGPoint(x: 485, y: 510)
let targets: [CGFloat] = [740, 510, 280]
ctx.setLineCap(.round)
ctx.setLineWidth(26)
ctx.setStrokeColor(color(0x7FD3FF))
for ty in targets {
    let end = CGPoint(x: 640, y: ty)
    let path = CGMutablePath()
    path.move(to: starts)
    path.addCurve(to: end, control1: CGPoint(x: 560, y: 510), control2: CGPoint(x: 560, y: ty))
    ctx.addPath(path); ctx.strokePath()
    // arrow head
    let head = CGMutablePath()
    head.move(to: CGPoint(x: end.x + 22, y: ty))
    head.addLine(to: CGPoint(x: end.x - 22, y: ty + 30))
    head.addLine(to: CGPoint(x: end.x - 22, y: ty - 30))
    head.closeSubpath()
    ctx.addPath(head); ctx.setFillColor(color(0x7FD3FF)); ctx.fillPath()
}

// Three destination folders (blue) on the right
for ty in targets {
    drawFolder(x: 690, y: ty - 75, w: 175, h: 140, front: (0x6CC4FF, 0x2E86DE), back: 0x2468B0)
}

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
