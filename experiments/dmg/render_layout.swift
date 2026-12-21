// Draws a DMG window from what dsstore.py read: the background at its own
// size from the top left, each icon centred on its Iloc. The positions are
// those of the Rectangle 2.0.6 DMG.
// Usage: swiftc -O -o render_layout render_layout.swift && ./render_layout <mount point> <out.png>
import AppKit
let vol = CommandLine.arguments[1], out = CommandLine.arguments[2]
let size = NSSize(width: 480, height: 290)
let img = NSImage(size: size)
img.lockFocus()
NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
if let bg = NSImage(contentsOfFile: vol + "/.background/background.png") {
    // Drawn at its own size from the top left, as Finder does.
    bg.draw(in: NSRect(x: 0, y: size.height - bg.size.height, width: bg.size.width, height: bg.size.height))
}
for (name, x, y) in [("Rectangle.app", 110.0, 125.0), ("Applications", 360.0, 125.0)] {
    let icon = NSWorkspace.shared.icon(forFile: vol + "/" + name)
    // Iloc is the icon's centre, from the top left of the content.
    icon.draw(in: NSRect(x: x - 50, y: size.height - y - 50, width: 100, height: 100))
    let label = NSAttributedString(string: (name as NSString).deletingPathExtension,
        attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.black])
    label.draw(at: NSPoint(x: x - label.size().width / 2, y: size.height - y - 50 - 18))
}
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
