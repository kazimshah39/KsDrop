// Creates the full-bleed artwork consumed by make_iconset.sh.
// Usage: swift scripts/render_brand_artwork.swift <mark.svg> <output.png>
import AppKit

let args = CommandLine.arguments
guard args.count == 3 else {
    fatalError("Usage: swift scripts/render_brand_artwork.swift <mark.svg> <output.png>")
}

let svg = try String(contentsOfFile: args[1], encoding: .utf8)
let tinted = svg.replacingOccurrences(of: "#000000", with: "#C2FFE4")
let size = 1024
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
guard let mark = NSImage(data: Data(tinted.utf8)),
      let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                              space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
      let gradient = CGGradient(colorsSpace: colorSpace, colors: [
        NSColor(srgbRed: 0.09, green: 0.25, blue: 0.25, alpha: 1).cgColor,
        NSColor(srgbRed: 0.04, green: 0.12, blue: 0.15, alpha: 1).cgColor
      ] as CFArray, locations: nil) else { fatalError("Couldn’t load or draw the KsDrop mark.") }

context.drawLinearGradient(gradient, start: CGPoint(x: 150, y: size), end: CGPoint(x: 850, y: 0), options: [])
let graphics = NSGraphicsContext(cgContext: context, flipped: false)
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = graphics
mark.draw(in: CGRect(x: 155, y: 155, width: 714, height: 714))
NSGraphicsContext.restoreGraphicsState()

guard let image = context.makeImage(),
      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
    fatalError("Couldn’t encode the KsDrop artwork.")
}
try png.write(to: URL(fileURLWithPath: args[2]), options: .atomic)
