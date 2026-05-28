import AppKit
import Foundation

# Set up the context
size = 1024
image = AppKit.NSImage.alloc().initWithSize_(Foundation.NSMakeSize(size, size))
image.lockFocus()

# Draw background (white with slight rounded rect but icon system masks it anyway, so just white)
bg_rect = Foundation.NSMakeRect(0, 0, size, size)
AppKit.NSColor.whiteColor().setFill()
AppKit.NSBezierPath.fillRect_(bg_rect)

# Draw the SF Symbol
config = AppKit.NSImageSymbolConfiguration.configurationWithPointSize_weight_scale_(
    500, AppKit.NSFontWeightRegular, AppKit.NSImageSymbolScaleLarge)
symbol = AppKit.NSImage.imageWithSystemSymbolName_accessibilityDescription_("doc.on.clipboard", None)
if symbol:
    symbol = symbol.imageWithSymbolConfiguration_(config)
    # NSColor.blackColor().setFill() # Tint it black
    symbol.setTemplate_(False) # Draw as is, but we want it black
    tinted = AppKit.NSImage.alloc().initWithSize_(symbol.size())
    tinted.lockFocus()
    symbol.drawInRect_(Foundation.NSMakeRect(0,0,symbol.size().width, symbol.size().height))
    AppKit.NSColor.blackColor().set()
    AppKit.NSRectFillUsingOperation(Foundation.NSMakeRect(0,0,symbol.size().width, symbol.size().height), AppKit.NSCompositingOperationSourceAtop)
    tinted.unlockFocus()
    
    # Center it
    x = (size - symbol.size().width) / 2
    y = (size - symbol.size().height) / 2
    tinted.drawInRect_(Foundation.NSMakeRect(x, y, symbol.size().width, symbol.size().height))

image.unlockFocus()

# Save to PNG
tiff_data = image.TIFFRepresentation()
bitmap = AppKit.NSBitmapImageRep.imageRepWithData_(tiff_data)
png_data = bitmap.representationUsingType_properties_(AppKit.NSBitmapImageFileTypePNG, None)
png_data.writeToFile_atomically_("minimal_icon.png", True)
