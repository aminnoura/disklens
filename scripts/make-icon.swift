// Renders the app icon PNG: swift scripts/make-icon.swift <out.png>
import AppKit

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// Rounded-square background.
let bg = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
NSGradient(colors: [NSColor(red: 0.10, green: 0.13, blue: 0.25, alpha: 1), NSColor(red: 0.18, green: 0.22, blue: 0.42, alpha: 1)])!
    .draw(in: bg, angle: 90)

// Sunburst rings.
let center = CGPoint(x: 512, y: 512)
let colors: [NSColor] = [
    NSColor(red: 0.90, green: 0.28, blue: 0.30, alpha: 1), NSColor(red: 0.19, green: 0.64, blue: 0.42, alpha: 1),
    NSColor(red: 0.0, green: 0.56, blue: 1.0, alpha: 1), NSColor(red: 0.97, green: 0.42, blue: 0.08, alpha: 1),
    NSColor(red: 0.56, green: 0.31, blue: 0.78, alpha: 1), NSColor(red: 0.89, green: 0.64, blue: 0.21, alpha: 1),
]
let shares: [CGFloat] = [0.30, 0.22, 0.18, 0.13, 0.10, 0.07]
func ring(_ rIn: CGFloat, _ rOut: CGFloat, split: Int, alpha: CGFloat) {
    var a: CGFloat = 90
    for (i, s) in shares.enumerated() {
        let parts = max(1, split - i % 2)
        for p in 0..<parts {
            let span = 360 * s / CGFloat(parts)
            let path = NSBezierPath()
            path.appendArc(withCenter: center, radius: rOut, startAngle: a - 1, endAngle: a - span + 1, clockwise: true)
            path.appendArc(withCenter: center, radius: rIn, startAngle: a - span + 1, endAngle: a - 1, clockwise: false)
            path.close()
            colors[i].withAlphaComponent(alpha - CGFloat(p) * 0.15).setFill()
            path.fill()
            a -= span
        }
    }
}
ring(170, 280, split: 1, alpha: 1)
ring(290, 370, split: 3, alpha: 0.8)
ctx.setFillColor(NSColor(white: 1, alpha: 0.95).cgColor)
ctx.fillEllipse(in: CGRect(x: center.x - 120, y: center.y - 120, width: 240, height: 240))
ctx.setFillColor(NSColor(red: 0.18, green: 0.22, blue: 0.42, alpha: 1).cgColor)
ctx.fillEllipse(in: CGRect(x: center.x - 52, y: center.y - 52, width: 104, height: 104))
image.unlockFocus()

let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
