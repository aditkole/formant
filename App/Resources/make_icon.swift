// Renders the app icon: a soft dark squircle with a white waveform. Run: swift make_icon.swift out.png
import AppKit
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let inset: CGFloat = 100   // macOS icon grid: artwork ~824 pt inside 1024
let rect = NSRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(calibratedRed: 0.20, green: 0.21, blue: 0.24, alpha: 1),
                    NSColor(calibratedRed: 0.07, green: 0.07, blue: 0.09, alpha: 1)])!.draw(in: path, angle: -90)
// Bars
let weights: [CGFloat] = [0.38, 0.7, 1.0, 0.62, 0.34]
let barW: CGFloat = 58, gap: CGFloat = 40
let total = CGFloat(weights.count) * barW + CGFloat(weights.count - 1) * gap
var x = size / 2 - total / 2
NSColor.white.setFill()
for w in weights {
    let h = 440 * w
    NSBezierPath(roundedRect: NSRect(x: x, y: size / 2 - h / 2, width: barW, height: h), xRadius: barW / 2, yRadius: barW / 2).fill()
    x += barW + gap
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
