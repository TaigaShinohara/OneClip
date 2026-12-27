// READMEの機能紹介画像を、製品の合成・注釈処理と架空の素材だけから生成する。実画面・クリップボードは使わない。
import AppKit
import ImageIO
import UniformTypeIdentifiers

@main @MainActor
enum ReadmeImages {
    static let ink = NSColor(srgbRed: 0.10, green: 0.14, blue: 0.27, alpha: 1)
    static let sub = NSColor(srgbRed: 0.35, green: 0.40, blue: 0.52, alpha: 1)
    static let accent = NSColor(srgbRed: 0.18, green: 0.22, blue: 0.52, alpha: 1)

    static func bitmap(width: Int, height: Int, draw: () -> Void) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()!
    }

    static func text(_ string: String, x: CGFloat, y: CGFloat, size: CGFloat,
                     weight: NSFont.Weight = .regular, color: NSColor = ink) {
        (string as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
    }

    /// 倍率2の画面で選んだ範囲に見立てた、架空の画面の一部。
    static func region(title: String, titleColor: NSColor, rows: [(String, String)]) -> M0ImageAsset {
        M0ImageAsset(image: bitmap(width: 980, height: 330) {
            NSColor(srgbRed: 0.94, green: 0.95, blue: 0.98, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 980, height: 330).fill()
            text(title, x: 40, y: 250, size: 38, weight: .bold, color: titleColor)
            for (index, row) in rows.enumerated() {
                let y = CGFloat(160 - index * 70)
                text(row.0, x: 40, y: y, size: 30, color: sub)
                text(row.1, x: 380, y: y, size: 30, weight: .medium)
            }
        }, scale: 2)
    }

    static func fit(_ image: CGImage, in area: NSRect) {
        let factor = min(area.width / CGFloat(image.width), area.height / CGFloat(image.height))
        let size = NSSize(width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor)
        let rect = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: image, size: size).draw(in: rect)
        NSColor(srgbRed: 0.80, green: 0.84, blue: 0.91, alpha: 1).setStroke()
        NSBezierPath(rect: rect).stroke()
    }

    static func slide(step: Int, images: [CGImage]) -> CGImage {
        bitmap(width: 1400, height: 900) {
            NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 1400, height: 900).fill()
            text("必要なところを集めて、", x: 52, y: 730, size: 36, weight: .semibold)
            text("ひと貼り。", x: 52, y: 645, size: 58, weight: .bold, color: accent)
            for (index, title) in ["必要な部分を撮る", "一枚にまとめる", "吹き出しや囲みで示して貼る"].enumerated() {
                let selected = index + 1 == step
                let y = CGFloat(490 - index * 90)
                text("\(index + 1)", x: 60, y: y, size: 28, weight: .bold, color: selected ? accent : sub)
                text(title, x: 100, y: y, size: 28, weight: selected ? .bold : .regular, color: selected ? accent : sub)
            }
            text("架空の画面を使った機能紹介です。", x: 52, y: 36, size: 18, color: sub)
            let height = CGFloat(780) / CGFloat(images.count)
            for (index, image) in images.enumerated() {
                fit(image, in: NSRect(x: 580, y: 60 + CGFloat(images.count - 1 - index) * height + 10,
                                      width: 760, height: height - 20))
            }
        }
    }

    static func write(_ images: [CGImage], type: UTType, to url: URL) {
        let output = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, images.count, nil)!
        if type == .gif {
            CGImageDestinationSetProperties(output, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        }
        let frame = type == .gif ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 2.4]] as CFDictionary : nil
        for image in images { CGImageDestinationAddImage(output, image, frame) }
        precondition(CGImageDestinationFinalize(output), "image encoding failed")
    }

    static func main() throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let sources = [
            region(title: "接続できません（EXAMPLE-42）", titleColor: NSColor(srgbRed: 0.70, green: 0.12, blue: 0.20, alpha: 1),
                   rows: [("接続先", "local.example.test"), ("状態", "3秒で応答なし")]),
            region(title: "通信の設定", titleColor: accent, rows: [("待機時間", "3 秒"), ("再試行", "オフ")])
        ]
        let merged = try M0ImageComposer.compose(assets: sources)
        // 座標は左上原点の0...1。2枚目の「待機時間」の値を示す。
        let second = merged.plan.placements[1]
        func point(_ x: Int, _ y: Int) -> CGPoint {
            CGPoint(x: CGFloat(second.x + x) / CGFloat(merged.plan.width), y: CGFloat(second.y + y) / CGFloat(merged.plan.height))
        }
        let annotated = try CaptureAnnotationRenderer.render(image: merged.image, annotations: [
            CaptureAnnotation(kind: .rectangle, start: point(360, 120), end: point(500, 180)),
            CaptureAnnotation(kind: .comment, start: point(505, 150), end: point(600, 60), text: "ここを10秒に\n変えてください")
        ])
        try annotated.pngData.write(to: directory.appendingPathComponent("annotated-output.png"))
        let slides = [slide(step: 1, images: sources.map(\.image)), slide(step: 2, images: [merged.image]),
                      slide(step: 3, images: [annotated.image])]
        write([slides[2]], type: .png, to: directory.appendingPathComponent("oneclip-overview.png"))
        write(slides, type: .gif, to: directory.appendingPathComponent("oneclip-demo.gif"))
    }
}
