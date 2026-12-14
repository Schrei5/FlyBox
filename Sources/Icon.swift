import AppKit

@main enum IconGenerator {
    static func main() throws {
        let dir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        func draw(_ dimension: Int, name: String) throws {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: dimension, pixelsHigh: dimension, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let ctx = NSGraphicsContext(bitmapImageRep: bitmap) else { throw CocoaError(.fileWriteUnknown) }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            FlyBoxBrand.drawTile(in: NSRect(x: 0, y: 0, width: dimension, height: dimension))
            NSGraphicsContext.restoreGraphicsState()
            guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
            try data.write(to: dir.appendingPathComponent(name))
        }
        for size in [16,32,128,256,512] {
            try draw(size, name: "icon_\(size)x\(size).png")
            try draw(size * 2, name: "icon_\(size)x\(size)@2x.png")
        }
    }
}
