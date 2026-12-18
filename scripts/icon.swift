import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Draw the branching stem and magnifier at each destination scale for clean small icons.
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let space = CGColorSpace(name: CGColorSpace.sRGB)!
func rgb(_ hex: Int, _ alpha: Double = 1) -> CGColor {
    CGColor(colorSpace: space, components: [
        Double((hex >> 16) & 255) / 255, Double((hex >> 8) & 255) / 255,
        Double(hex & 255) / 255, alpha
    ])!
}
func draw(_ pixels: Int, file: String) throws {
    let canvas = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                           space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let factor = Double(pixels) / 1024
    canvas.scaleBy(x: factor, y: factor)
    let plate = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                       cornerWidth: 189, cornerHeight: 189, transform: nil)
    canvas.saveGState()
    canvas.setShadow(offset: CGSize(width: 0, height: -14 * factor), blur: 29 * factor, color: rgb(0x1f2328, 0.36))
    canvas.addPath(plate)
    canvas.setFillColor(rgb(0x24292f))
    canvas.fillPath()
    canvas.restoreGState()
    canvas.addPath(plate)
    canvas.clip()
    let gradient = CGGradient(colorsSpace: space,
                              colors: [rgb(0x3d444d), rgb(0x252b33), rgb(0x161b22)] as CFArray,
                              locations: [0, 0.52, 1])!
    canvas.drawLinearGradient(gradient, start: CGPoint(x: 230, y: 935), end: CGPoint(x: 740, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    canvas.addPath(plate)
    canvas.setStrokeColor(rgb(0xffffff, 0.3))
    canvas.setLineWidth(10)
    canvas.strokePath()
    canvas.setLineJoin(.round)
    canvas.setLineCap(.round)
    func circle(x: CGFloat, y: CGFloat, radius: CGFloat, width: CGFloat, color: CGColor) {
        let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
        canvas.setLineWidth(width)
        canvas.setStrokeColor(color)
        canvas.strokeEllipse(in: rect)
    }
    let branchGreen = rgb(0x56d364), white = rgb(0xffffff)
    canvas.setShadow(offset: CGSize(width: 0, height: -6 * factor), blur: 9 * factor, color: rgb(0x10100f, 0.27))
    canvas.setStrokeColor(white)
    canvas.setLineWidth(pixels <= 32 ? 89 : 77)
    canvas.move(to: CGPoint(x: 636, y: 406))
    canvas.addLine(to: CGPoint(x: 767, y: 275))
    canvas.strokePath()
    circle(x: 469, y: 568, radius: 242, width: pixels <= 32 ? 71 : 64, color: white)
    canvas.setLineWidth(pixels <= 32 ? 50 : 42)
    canvas.setStrokeColor(branchGreen)
    canvas.move(to: CGPoint(x: 411, y: 462))
    canvas.addLine(to: CGPoint(x: 411, y: 657))
    canvas.move(to: CGPoint(x: 411, y: 492))
    canvas.addCurve(to: CGPoint(x: 557, y: 620), control1: CGPoint(x: 440, y: 576), control2: CGPoint(x: 546, y: 500))
    canvas.strokePath()
    canvas.setShadow(offset: .zero, blur: 0, color: nil)
    for (x, y) in [(411, 459), (411, 668), (558, 625)] {
        let r = pixels <= 32 ? 46 : 44
        canvas.setFillColor(branchGreen)
        canvas.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        if pixels >= 64 {
            canvas.setFillColor(rgb(0x24292f))
            canvas.fillEllipse(in: CGRect(x: x - 15, y: y - 15, width: 30, height: 30))
        }
    }
    let url = output.appendingPathComponent(file)
    let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, canvas.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
}
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try draw(size, file: "icon_\(size)x\(size).png")
    try draw(size * 2, file: "icon_\(size)x\(size)@2x.png")
}
