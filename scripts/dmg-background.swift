// Draws the disk image's window background at 1x and 2x:
// <dir>/background.png and <dir>/background@2x.png.
// The layout matches the icon positions in scripts/make-dmg.sh.
//
//   swift scripts/dmg-background.swift <dir>
import AppKit
import CoreText

let size = CGSize(width: 640, height: 400)
// Icon centres, in Finder's coordinates (from the top left). The line of
// text goes above the icons: Finder covers the bottom of the window with its
// path and status bars when someone has those turned on, whatever the disk
// image asks for.
let appCentre = CGPoint(x: 170, y: 200)
let applicationsCentre = CGPoint(x: 470, y: 200)
let captionBaseline: CGFloat = 76

// Light, because Finder draws the icon names in black on a background
// picture even in dark mode. Porcelain like the icon's quote marks, with
// its coral (the website's styles.css --beep) and graphite.
let top = CGColor(srgbRed: 0.988, green: 0.988, blue: 0.984, alpha: 1)
let bottom = CGColor(srgbRed: 0.937, green: 0.937, blue: 0.945, alpha: 1)
let coral = CGColor(srgbRed: 1, green: 0.42, blue: 0.341, alpha: 1)
let caption = CGColor(srgbRed: 0.259, green: 0.259, blue: 0.271, alpha: 1)

func draw(scale: CGFloat, to url: URL) throws {
    let width = Int(size.width * scale), height = Int(size.height * scale)
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.featureUnsupported)
    }
    context.scaleBy(x: scale, y: scale)
    // Flip to Finder's top-left coordinates; text is flipped back below.
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)

    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [top, bottom] as CFArray,
                              locations: [0, 1])!
    context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])

    // The arrow, between the two icons.
    let y = appCentre.y
    let start = appCentre.x + 92, end = applicationsCentre.x - 92
    context.setStrokeColor(coral)
    context.setLineWidth(3)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: start, y: y))
    context.addLine(to: CGPoint(x: end, y: y))
    context.move(to: CGPoint(x: end - 11, y: y - 11))
    context.addLine(to: CGPoint(x: end, y: y))
    context.addLine(to: CGPoint(x: end - 11, y: y + 11))
    context.strokePath()

    // The line above the icons.
    let font = CTFontCreateUIFontForLanguage(.system, 15, nil)!
    let text = NSAttributedString(string: "Drag ToneDown to Applications", attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): caption,
    ])
    let line = CTLineCreateWithAttributedString(text)
    let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
    context.saveGState()
    context.textMatrix = .identity
    context.translateBy(x: (size.width - bounds.width) / 2 - bounds.minX, y: captionBaseline)
    context.scaleBy(x: 1, y: -1)
    context.textPosition = .zero
    CTLineDraw(line, context)
    context.restoreGState()

    let image = context.makeImage()!
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = size
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

let directory = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
try draw(scale: 1, to: directory.appendingPathComponent("background.png"))
try draw(scale: 2, to: directory.appendingPathComponent("background@2x.png"))
