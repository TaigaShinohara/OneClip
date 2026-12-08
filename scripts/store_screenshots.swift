// App Store掲載用の画像を、製品のViewと架空の素材だけから生成する。実画面・クリップボードは使わない。
import AppKit
import SwiftUI

private struct SilentClipboard: CaptureClipboardWriting {
    var changeCount: Int { 0 }
    func writePNG(_ data: Data, expectedChangeCount: Int) -> M0ClipboardProbe.Outcome { fatalError("not used") }
    func writePNG(_ data: Data, expectedChangeCount: Int, securityTrace: CaptureSecurityTrace,
                  mode: CaptureSecurityTrace.Mode) -> M0ClipboardProbe.Outcome { fatalError("not used") }
}

@main @MainActor
enum StoreScreenshots {
    static let size = CGSize(width: 1440, height: 900) // 2倍で2880x1800

    static func bitmap(_ pixels: CGSize, alpha: Bool, draw: () -> Void) -> NSBitmapImageRep {
        let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return NSBitmapImageRep(cgImage: context.makeImage()!)
    }

    static func text(_ string: String, at point: CGPoint, size: CGFloat, weight: NSFont.Weight = .regular,
                     color: NSColor = .black) {
        (string as NSString).draw(at: point, withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
    }

    /// 架空の設定画面。
    static func sample() -> Data {
        bitmap(CGSize(width: 1200, height: 720), alpha: true) {
            NSColor(white: 0.97, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: 1200, height: 720).fill()
            text("サンプル設定", at: CGPoint(x: 60, y: 630), size: 40, weight: .bold)
            for (index, row) in ["表示名", "通知", "同期の間隔"].enumerated() {
                let y = CGFloat(480 - index * 110)
                NSColor.white.setFill()
                NSBezierPath(roundedRect: NSRect(x: 60, y: y, width: 1080, height: 90), xRadius: 14, yRadius: 14).fill()
                text(row, at: CGPoint(x: 90, y: y + 28), size: 28)
                text(["サンプル 太郎", "オン", "15分ごと"][index], at: CGPoint(x: 900, y: y + 28), size: 28, color: .gray)
            }
            NSColor.systemBlue.setFill()
            NSBezierPath(roundedRect: NSRect(x: 900, y: 80, width: 240, height: 80), xRadius: 14, yRadius: 14).fill()
            text("保存", at: CGPoint(x: 985, y: 103), size: 30, weight: .semibold, color: .white)
        }.representation(using: .png, properties: [:])!
    }

    static func render<V: View>(_ view: V, size: CGSize?) async throws -> NSImage {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, .light))
        let frame = NSRect(origin: .zero, size: size ?? host.fittingSize)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        try await Task.sleep(for: .seconds(1.5))
        host.layoutSubtreeIfNeeded()
        let representation = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: representation)
        window.orderOut(nil)
        let image = NSImage(size: host.bounds.size)
        image.addRepresentation(representation)
        return image
    }

    static func compose(_ title: String, _ subtitle: String, _ window: NSImage, to url: URL) throws {
        let output = bitmap(CGSize(width: size.width * 2, height: size.height * 2), alpha: false) {
            NSGraphicsContext.current!.cgContext.scaleBy(x: 2, y: 2)
            NSGradient(starting: NSColor(srgbRed: 0.90, green: 0.94, blue: 1, alpha: 1),
                       ending: NSColor(srgbRed: 0.97, green: 0.98, blue: 1, alpha: 1))!
                .draw(in: NSRect(origin: .zero, size: size), angle: 90)
            for (string, y, font) in [(title, 800.0, NSFont.systemFont(ofSize: 48, weight: .bold)),
                                      (subtitle, 755.0, NSFont.systemFont(ofSize: 24))] {
                let attributes: [NSAttributedString.Key: Any] = [.font: font,
                    .foregroundColor: NSColor(white: 0.12, alpha: 1)]
                let width = (string as NSString).size(withAttributes: attributes).width
                (string as NSString).draw(at: CGPoint(x: (size.width - width) / 2, y: y), withAttributes: attributes)
            }
            let scale = min(1.4, min(1300 / window.size.width, 680 / window.size.height))
            let fitted = CGSize(width: window.size.width * scale, height: window.size.height * scale)
            let rect = NSRect(x: (size.width - fitted.width) / 2, y: (730 - fitted.height) / 2,
                              width: fitted.width, height: fitted.height)
            let shape = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 40; shadow.shadowOffset = NSSize(width: 0, height: -12)
            shadow.set(); NSColor.windowBackgroundColor.setFill(); shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            shape.addClip()
            window.draw(in: rect)
        }
        try output.representation(using: .png, properties: [:])!.write(to: url)
    }

    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.appearance = NSAppearance(named: .aqua)

        let png = sample()
        // 保存先を作らず、架空の画像をメモリから読み込む。
        let controller = CaptureAnnotationController(clipboard: SilentClipboard(), showsWindow: false,
            environmentCheck: { true },
            loader: { _, limits, extra in try CaptureAnnotationRenderer.load(png: png, limits: limits, retainingExtraBytes: extra) })
        let source = URL(fileURLWithPath: "/dev/null")
        controller.open(source)
        await controller.waitForWorker()
        // 座標は左上原点の0...1。
        controller.selectTool(.rectangle)
        controller.gesture(from: CGPoint(x: 0.73, y: 0.75), to: CGPoint(x: 0.97, y: 0.91))
        controller.selectTool(.comment)
        controller.gesture(from: CGPoint(x: 0.55, y: 0.80), to: CGPoint(x: 0.55, y: 0.80))
        controller.commentDraft = "このボタンを押すと\n設定が戻ります"
        controller.applyComment()
        precondition(controller.annotations.count == 2, "annotation setup failed: \(controller.annotations.count) \(controller.image != nil) \(controller.statusText)")

        try compose("コメントや囲みで、指示が伝わる", "撮った画像に書き込んで、一枚のPNGとしてコピー",
            try await render(CaptureAnnotationEditorView(controller: controller), size: CGSize(width: 1000, height: 640)),
            to: directory.appendingPathComponent("01-annotate.png"))
        try compose("範囲を選ぶだけで、コピー", "画像はこのMacに自動保存",
            try await render(CaptureUsageGuideView(collection: false, closed: { _ in }), size: nil),
            to: directory.appendingPathComponent("02-single.png"))
        try compose("複数の場所を、一枚にまとめる", "1〜4枚を撮影順に縦へ並べてコピー",
            try await render(CaptureUsageGuideView(collection: true, closed: { _ in }), size: nil),
            to: directory.appendingPathComponent("03-collection.png"))
    }
}
