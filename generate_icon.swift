import AppKit

let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

// Draw background
NSColor.white.setFill()
NSRect(x: 0, y: 0, width: size, height: size).fill()

// Draw SF Symbol
let config = NSImage.SymbolConfiguration(pointSize: 500, weight: .regular, scale: .large)
if let symbol = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
    let tinted = NSImage(size: symbol.size)
    tinted.lockFocus()
    symbol.draw(in: NSRect(origin: .zero, size: symbol.size))
    NSColor.black.set()
    NSRect(origin: .zero, size: symbol.size).fill(using: .sourceAtop)
    tinted.unlockFocus()
    
    let x = (size - symbol.size.width) / 2
    let y = (size - symbol.size.height) / 2
    tinted.draw(in: NSRect(x: x, y: y, width: symbol.size.width, height: symbol.size.height))
}

image.unlockFocus()

if let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]) {
    try? png.write(to: URL(fileURLWithPath: "minimal_icon.png"))
}
