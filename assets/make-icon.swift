// Cuts icon-art.png to the macOS icon shape and writes Zi.icns: swift assets/make-icon.swift
import AppKit
import SwiftUI

let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let art = NSImage(contentsOf: dir.appendingPathComponent("icon-art.png"))!
let set = FileManager.default.temporaryDirectory.appendingPathComponent("Zi.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = points * scale
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGraphicsContext.current!.imageInterpolation = .high
        // Apple's grid: an 824-point body on a 1024-point canvas.
        let side = CGFloat(px) * 824 / 1024, edge = (CGFloat(px) - side) / 2
        let body = CGRect(x: edge, y: edge, width: side, height: side)
        let shape = RoundedRectangle(cornerRadius: side * 0.225, style: .continuous).path(in: body)
        NSGraphicsContext.current!.cgContext.addPath(shape.cgPath)
        NSGraphicsContext.current!.cgContext.clip()
        art.draw(in: body)
        NSGraphicsContext.current!.flushGraphics()
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        try rep.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
    }
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", dir.appendingPathComponent("Zi.icns").path]
try p.run()
p.waitUntilExit()
