// AppIcon.icns를 다시 만든다: swift Resources/make-icon.swift Resources/AppIcon.icns
import AppKit

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
    // macOS 아이콘 규격: 1024 안에 824 크기의 둥근 사각형
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 186, yRadius: 186)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x000000, 0.35); shadow.shadowBlurRadius = 24; shadow.shadowOffset = NSSize(width: 0, height: -10 * CGFloat(pixels) / 1024)
    shadow.set()
    color(0x1D2026).setFill(); tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(0x343A46), ending: color(0x16181D))!.draw(in: tile, angle: -90)
    // 오른쪽 코드 패널
    NSGraphicsContext.saveGraphicsState()
    tile.addClip()
    color(0xFFFFFF, 0.07).setFill(); NSRect(x: 610, y: 100, width: 314, height: 824).fill()
    for (y, width, hex) in [(650.0, 170.0, 0x8FD3A5), (560, 110, 0xCF9CF0), (470, 190, 0x8FD3A5), (380, 140, 0x7D8794)] as [(CGFloat, CGFloat, UInt32)] {
        color(hex).setFill()
        NSBezierPath(roundedRect: NSRect(x: 670, y: y, width: width, height: 38), xRadius: 19, yRadius: 19).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    // 왼쪽 프롬프트
    let prompt = NSBezierPath()
    prompt.move(to: NSPoint(x: 230, y: 670)); prompt.line(to: NSPoint(x: 375, y: 530)); prompt.line(to: NSPoint(x: 230, y: 390))
    prompt.lineWidth = 74; prompt.lineCapStyle = .round; prompt.lineJoinStyle = .round
    color(0xE27B52).setStroke(); prompt.stroke()
    color(0xF2F3F5).setFill()
    NSBezierPath(roundedRect: NSRect(x: 405, y: 353, width: 140, height: 62), xRadius: 31, yRadius: 31).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let output = CommandLine.arguments[1]
let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", set.path, "-o", output]
try tool.run(); tool.waitUntilExit()
try FileManager.default.removeItem(at: set)
exit(tool.terminationStatus)
