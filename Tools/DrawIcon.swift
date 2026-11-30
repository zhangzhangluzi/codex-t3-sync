import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func icon(pixels: Int) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let zoom = Double(pixels) / 1024
    context.scaleBy(x: zoom, y: zoom)
    let tile = CGRect(x: 66, y: 66, width: 892, height: 892)
    let rounded = CGPath(roundedRect: tile, cornerWidth: 209, cornerHeight: 209, transform: nil)
    context.addPath(rounded)
    context.clip()
    let colors = [
        CGColor(srgbRed: 0.30, green: 0.55, blue: 0.99, alpha: 1),
        CGColor(srgbRed: 0.18, green: 0.26, blue: 0.73, alpha: 1),
    ]
    let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 180, y: 990), end: CGPoint(x: 850, y: 40),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

    let center = CGPoint(x: 512, y: 512)
    let radius = 218.0
    context.setStrokeColor(CGColor(gray: 1, alpha: 1))
    context.setLineWidth(57)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    for rotation in [0.0, Double.pi] {
        let start = rotation + 0.16
        let end = rotation + 2.62
        context.beginPath()
        context.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: false)
        context.strokePath()

        let radial = CGVector(dx: cos(end), dy: sin(end))
        let tangent = CGVector(dx: -radial.dy, dy: radial.dx)
        let tip = CGPoint(x: center.x + radius * radial.dx, y: center.y + radius * radial.dy)
        let heel = CGPoint(x: tip.x - 91 * tangent.dx, y: tip.y - 91 * tangent.dy)
        context.move(to: CGPoint(x: heel.x - 70 * radial.dx, y: heel.y - 70 * radial.dy))
        context.addLine(to: tip)
        context.addLine(to: CGPoint(x: heel.x + 70 * radial.dx, y: heel.y + 70 * radial.dy))
        context.strokePath()
    }
    return context.makeImage()!
}

for side in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let name = "icon_\(side)x\(side)\(suffix).png"
        let target = iconset.appendingPathComponent(name)
        let destination = CGImageDestinationCreateWithURL(target as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, icon(pixels: side * scale), nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }
}
