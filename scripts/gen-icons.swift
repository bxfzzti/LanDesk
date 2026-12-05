import AppKit
import Foundation

// Usage: swift gen-icons.swift <output-dir>
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: swift gen-icons.swift <output-dir>\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func renderIcon(size: Int, isHost: Bool) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx

    let margin = s * 0.08
    let cardRect = NSRect(x: margin, y: margin, width: s - margin * 2, height: s - margin * 2)
    let cornerRadius = s * 0.21
    let bgPath = NSBezierPath(roundedRect: cardRect, xRadius: cornerRadius, yRadius: cornerRadius)

    let topColor = isHost
        ? NSColor(calibratedRed: 0.11, green: 0.15, blue: 0.24, alpha: 1.0)
        : NSColor(calibratedRed: 0.14, green: 0.39, blue: 0.92, alpha: 1.0)
    let botColor = isHost
        ? NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.15, alpha: 1.0)
        : NSColor(calibratedRed: 0.09, green: 0.25, blue: 0.72, alpha: 1.0)
    NSGradient(starting: topColor, ending: botColor)?.draw(in: bgPath, angle: -65)

    // Subtle inner highlight border
    NSColor.white.withAlphaComponent(0.16).setStroke()
    bgPath.lineWidth = max(1.0, s * 0.015)
    bgPath.stroke()

    let cx = s * 0.5
    let cy = s * 0.5

    if isHost {
        // Minimal Mac mini style chassis + green live beam dot
        let boxW = s * 0.56
        let boxH = s * 0.22
        let boxRect = NSRect(x: cx - boxW / 2, y: cy - boxH / 2 - s * 0.04, width: boxW, height: boxH)
        let boxPath = NSBezierPath(roundedRect: boxRect, xRadius: s * 0.05, yRadius: s * 0.05)
        NSColor(calibratedWhite: 0.96, alpha: 0.95).setFill()
        boxPath.fill()

        // Front power slot & LED
        let slotW = s * 0.18
        let slotH = s * 0.025
        let slotRect = NSRect(x: cx - slotW / 2, y: boxRect.midY - slotH / 2, width: slotW, height: slotH)
        NSColor(calibratedRed: 0.15, green: 0.2, blue: 0.3, alpha: 0.75).setFill()
        NSBezierPath(roundedRect: slotRect, xRadius: slotH / 2, yRadius: slotH / 2).fill()

        let ledR = s * 0.026
        let ledRect = NSRect(x: boxRect.maxX - s * 0.09, y: boxRect.midY - ledR, width: ledR * 2, height: ledR * 2)
        NSColor(calibratedRed: 0.20, green: 0.85, blue: 0.52, alpha: 1.0).setFill()
        NSBezierPath(ovalIn: ledRect).fill()

        // Wireless arcs above chassis
        for i in 1...2 {
            let arcR = s * (0.14 + CGFloat(i) * 0.085)
            let arc = NSBezierPath()
            arc.appendArc(
                withCenter: NSPoint(x: cx, y: boxRect.maxY + s * 0.02),
                radius: arcR,
                startAngle: 42,
                endAngle: 138
            )
            arc.lineWidth = max(2.0, s * 0.036)
            arc.lineCapStyle = .round
            NSColor(calibratedRed: 0.38, green: 0.68, blue: 1.0, alpha: i == 1 ? 0.95 : 0.65).setStroke()
            arc.stroke()
        }
    } else {
        // Minimal wide 16:10 display frame + play/lightning bolt cursor badge
        let scrW = s * 0.58
        let scrH = s * 0.39
        let scrRect = NSRect(x: cx - scrW / 2, y: cy - scrH / 2 + s * 0.04, width: scrW, height: scrH)
        let scrPath = NSBezierPath(roundedRect: scrRect, xRadius: s * 0.05, yRadius: s * 0.05)
        NSColor.white.withAlphaComponent(0.95).setFill()
        scrPath.fill()

        // Inner screen glass
        let inset = s * 0.038
        let innerRect = scrRect.insetBy(dx: inset, dy: inset)
        let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: s * 0.025, yRadius: s * 0.025)
        NSColor(calibratedRed: 0.09, green: 0.14, blue: 0.25, alpha: 1.0).setFill()
        innerPath.fill()

        // Stand neck & base
        let standRect = NSRect(x: cx - s * 0.12, y: scrRect.minY - s * 0.09, width: s * 0.24, height: s * 0.045)
        NSColor.white.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: standRect, xRadius: s * 0.02, yRadius: s * 0.02).fill()

        // Dual linked window glyph inside screen
        let winA = NSRect(x: innerRect.minX + s * 0.06, y: innerRect.minY + s * 0.08, width: s * 0.22, height: s * 0.16)
        NSColor(calibratedRed: 0.35, green: 0.72, blue: 1.0, alpha: 0.9).setFill()
        NSBezierPath(roundedRect: winA, xRadius: s * 0.02, yRadius: s * 0.02).fill()

        let winB = NSRect(x: innerRect.maxX - s * 0.26, y: innerRect.maxY - s * 0.21, width: s * 0.20, height: s * 0.14)
        NSColor(calibratedRed: 0.22, green: 0.88, blue: 0.62, alpha: 0.95).setFill()
        NSBezierPath(roundedRect: winB, xRadius: s * 0.02, yRadius: s * 0.02).fill()
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

func buildIcns(name: String, isHost: Bool) throws {
    let iconsetURL = outDir.appendingPathComponent("\(name).iconset", isDirectory: true)
    try? FileManager.default.removeItem(at: iconsetURL)
    try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

    let specs: [(Int, String)] = [
        (16, "icon_16x16.png"),
        (32, "icon_16x16@2x.png"),
        (32, "icon_32x32.png"),
        (64, "icon_32x32@2x.png"),
        (128, "icon_128x128.png"),
        (256, "icon_128x128@2x.png"),
        (256, "icon_256x256.png"),
        (512, "icon_256x256@2x.png"),
        (512, "icon_512x512.png"),
        (1024, "icon_512x512@2x.png"),
    ]

    for (px, filename) in specs {
        if let png = renderIcon(size: px, isHost: isHost) {
            try png.write(to: iconsetURL.appendingPathComponent(filename))
        }
    }

    let icnsURL = outDir.appendingPathComponent("\(name).icns")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    proc.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
    try proc.run()
    proc.waitUntilExit()
    try? FileManager.default.removeItem(at: iconsetURL)
    if proc.terminationStatus != 0 {
        fputs("iconutil failed for \(name)\n", stderr)
        exit(1)
    }
}

try buildIcns(name: "Host", isHost: true)
try buildIcns(name: "Client", isHost: false)
print("Generated Host.icns and Client.icns in \(outDir.path)")
