// 앱 아이콘 생성: swift scripts/make-icon.swift
// App/Assets.xcassets/AppIcon.appiconset 에 모든 크기의 PNG와 Contents.json을 만든다.
import AppKit

let canvas: CGFloat = 1024
let outputDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1]
    : "App/Assets.xcassets/AppIcon.appiconset", isDirectory: true)

func srgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a).cgColor
}

func capsule(center: CGPoint, length: CGFloat, thickness: CGFloat, angle: CGFloat) -> CGPath {
    let rect = CGRect(x: -length / 2, y: -thickness / 2, width: length, height: thickness)
    var transform = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle)
    return CGPath(roundedRect: rect, cornerWidth: thickness / 2, cornerHeight: thickness / 2, transform: &transform)
}

func render() -> NSBitmapImageRep {
    let size = Int(canvas)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let space = CGColorSpace(name: CGColorSpace.sRGB)!

    // 바탕: macOS 아이콘 격자(824pt 둥근 사각형)
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: srgb(0, 0, 0, 0.35))
    ctx.addPath(bodyPath)
    ctx.setFillColor(srgb(60, 60, 200))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath)
    ctx.clip()
    let background = CGGradient(colorsSpace: space, colors: [srgb(104, 150, 255), srgb(70, 74, 222)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(background, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // 위쪽 은은한 광택
    let gloss = CGGradient(colorsSpace: space, colors: [srgb(255, 255, 255, 0.18), srgb(255, 255, 255, 0)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gloss, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 560), options: [])
    ctx.restoreGState()

    // 사슬 고리 두 개 (링크)
    let angle: CGFloat = .pi * 50 / 180
    let direction = CGPoint(x: cos(angle), y: sin(angle))
    let center = CGPoint(x: 512, y: 512)
    let offset: CGFloat = 122
    let a = capsule(center: CGPoint(x: center.x - direction.x * offset, y: center.y - direction.y * offset),
                    length: 350, thickness: 172, angle: angle)
    let b = capsule(center: CGPoint(x: center.x + direction.x * offset, y: center.y + direction.y * offset),
                    length: 350, thickness: 172, angle: angle)
    ctx.setLineWidth(58)
    ctx.setStrokeColor(srgb(255, 255, 255))
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: srgb(20, 20, 90, 0.35))
    ctx.addPath(a)
    ctx.strokePath()
    ctx.addPath(b)
    ctx.strokePath()
    ctx.restoreGState()
    // 고리가 서로 걸린 것처럼: 겹치는 한쪽 부분을 a 위로 다시 그림
    ctx.saveGState()
    ctx.clip(to: CGRect(x: center.x - 10, y: 0, width: canvas, height: center.y + 10))
    ctx.addPath(a)
    ctx.strokePath()
    ctx.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let master = render()
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

let specs: [(points: Int, scale: Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
var images: [[String: String]] = []
for spec in specs {
    let pixels = spec.points * spec.scale
    let name = "icon_\(spec.points)x\(spec.points)\(spec.scale == 2 ? "@2x" : "").png"
    let scaled = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: scaled)!
    context.imageInterpolation = .high
    NSGraphicsContext.current = context
    master.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    try scaled.representation(using: .png, properties: [:])!.write(to: outputDir.appendingPathComponent(name))
    images.append(["idiom": "mac", "size": "\(spec.points)x\(spec.points)", "scale": "\(spec.scale)x", "filename": name])
}

let contents: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
let json = try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
try json.write(to: outputDir.appendingPathComponent("Contents.json"))
let catalogContents = outputDir.deletingLastPathComponent().appendingPathComponent("Contents.json")
if !FileManager.default.fileExists(atPath: catalogContents.path) {
    try Data(#"{"info":{"author":"xcode","version":1}}"#.utf8).write(to: catalogContents)
}
print("아이콘 생성 완료: \(outputDir.path)")
