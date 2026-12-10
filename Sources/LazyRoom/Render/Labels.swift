import AppKit
import Metal
import simd

/// A text label rasterized once into a small texture and drawn as a billboard.
/// Labels are regenerated only when their text changes.
final class LabelTexture {
    let texture: MTLTexture
    let size: SIMD2<Float>   // meters
    var mipsReady = false

    init(texture: MTLTexture, size: SIMD2<Float>) {
        self.texture = texture
        self.size = size
    }
}

final class LabelFactory {
    private let device: MTLDevice
    private let pointsPerMeter: CGFloat = 100
    private let pixelsPerPoint: CGFloat = 2
    private var faces: [Int: LabelTexture] = [:]

    init(device: MTLDevice) { self.device = device }

    func nameTag(name: String, emoji: String, status: String, isMe: Bool) -> LabelTexture? {
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        let s = NSMutableAttributedString(string: emoji.isEmpty ? name : "\(emoji) \(name)", attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .bold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: center,
        ])
        if !status.isEmpty {
            s.append(NSAttributedString(string: "\n" + status, attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor(white: 0.85, alpha: 1),
                .paragraphStyle: center,
            ]))
        }
        let bg = isMe ? NSColor(calibratedRed: 0.1, green: 0.3, blue: 0.6, alpha: 0.7) : NSColor(white: 0, alpha: 0.55)
        return render(s, maxWidth: 220, fill: bg, stroke: nil, tail: false)
    }

    func bubble(_ text: String) -> LabelTexture? {
        let p = NSMutableParagraphStyle()
        p.alignment = .center
        let s = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor.black,
            .paragraphStyle: p,
        ])
        return render(s, maxWidth: 210, fill: NSColor(white: 1, alpha: 0.96), stroke: NSColor(white: 0, alpha: 0.15), tail: true)
    }

    /// A lurker's face, drawn once per face and kept.
    func lurkerFace(_ face: Int) -> LabelTexture? {
        if let l = faces[face] { return l }
        guard let img = LurkerArt.image(face), let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let n = img.width
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: n, height: n))
        guard let data = ctx.data else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: n, height: n, mipmapped: true)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, n, n), mipmapLevel: 0, withBytes: data, bytesPerRow: n * 4)
        let l = LabelTexture(texture: tex, size: SIMD2(2.1, 2.1))
        faces[face] = l
        return l
    }

    private func render(_ text: NSAttributedString, maxWidth: CGFloat, fill: NSColor, stroke: NSColor?, tail: Bool) -> LabelTexture? {
        let opts: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let tb = text.boundingRect(with: NSSize(width: maxWidth, height: 600), options: opts)
        let pad = NSSize(width: 9, height: 4)
        let tailH: CGFloat = tail ? 7 : 0
        let boxW = ceil(tb.width) + pad.width * 2, boxH = ceil(tb.height) + pad.height * 2
        let totalW = boxW + 2, totalH = boxH + tailH + 2
        let pw = Int(ceil(totalW * pixelsPerPoint)), ph = Int(ceil(totalH * pixelsPerPoint))
        guard pw > 0, ph > 0, pw < 4096, ph < 4096,
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        ctx.scaleBy(x: pixelsPerPoint, y: pixelsPerPoint)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let box = NSRect(x: 1, y: 1 + tailH, width: boxW, height: boxH)
        let path = NSBezierPath(roundedRect: box, xRadius: min(9, boxH / 2), yRadius: min(9, boxH / 2))
        if tail {
            let t = NSBezierPath()
            t.move(to: NSPoint(x: box.midX - 6, y: box.minY + 1))
            t.line(to: NSPoint(x: box.midX, y: 1))
            t.line(to: NSPoint(x: box.midX + 6, y: box.minY + 1))
            t.close()
            fill.setFill(); t.fill()
        }
        fill.setFill(); path.fill()
        if let stroke { stroke.setStroke(); path.lineWidth = 1; path.stroke() }
        text.draw(with: NSRect(x: box.minX + pad.width, y: box.minY + pad.height, width: ceil(tb.width), height: ceil(tb.height)), options: opts)
        NSGraphicsContext.restoreGraphicsState()

        guard let data = ctx.data else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: pw, height: ph, mipmapped: true)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(region: MTLRegionMake2D(0, 0, pw, ph), mipmapLevel: 0, withBytes: data, bytesPerRow: pw * 4)
        return LabelTexture(texture: tex, size: SIMD2(Float(totalW / pointsPerMeter), Float(totalH / pointsPerMeter)))
    }
}
