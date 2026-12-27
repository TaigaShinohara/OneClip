// READMEの機能紹介画像を、製品の合成・注釈処理と架空の素材だけから生成する。実画面・クリップボードは使わない。
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private struct FixtureClipboard: CaptureClipboardWriting {
    var changeCount: Int { 0 }
    func writePNG(_ data: Data, expectedChangeCount: Int) -> M0ClipboardProbe.Outcome { fatalError("not used") }
}

@MainActor
private final class FixtureCapturer: ScreenshotCapturing {
    let asset: M0ImageAsset
    init(asset: M0ImageAsset) { self.asset = asset }
    func capture(_ request: SingleCaptureRequest,
                 isCurrent: @escaping @MainActor () -> Bool) async throws -> M0ImageAsset { asset }
}

/// 範囲選択の画面を出さず、決めた範囲をすぐに返す。
@MainActor
private final class FixtureInterface: CollectionCaptureInterface {
    let selection: CaptureSelection
    init(selection: CaptureSelection) { self.selection = selection }
    var isOneClipActive: Bool { false }
    func prepareForSelection() -> Bool { true }
    func showSelection(on display: CaptureDisplaySnapshot, selected: @escaping @MainActor (CaptureSelection) -> Void,
                       cancelled: @escaping @MainActor () -> Void) {
        Task { @MainActor [selection] in selected(selection) }
    }
    func hideSelection() -> Bool { true }
    func showCollection(activate: Bool) {}
    func hideCollection() {}
    func showCollectionGuide(started: @escaping @MainActor () -> Void, cancelled: @escaping @MainActor () -> Void) { started() }
    func showCollectionPermission() {}
    func showPermission() {}
    func hidePermission() {}
    func showProblem(activate: Bool) {}
    func hideProblem() {}
    func showFeedback(_ message: String) {}
    func dismissAll() {}
    func rememberExternalApplication() {}
    func returnToExternalApplication() {}
}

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

    static func fit(_ image: CGImage, in area: NSRect,
                    border: NSColor = NSColor(srgbRed: 0.80, green: 0.84, blue: 0.91, alpha: 1), borderWidth: CGFloat = 1) {
        let factor = min(area.width / CGFloat(image.width), area.height / CGFloat(image.height))
        let size = NSSize(width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor)
        let rect = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height)
        NSGraphicsContext.current?.imageInterpolation = .high
        NSImage(cgImage: image, size: size).draw(in: rect)
        border.setStroke()
        let outline = NSBezierPath(rect: rect)
        outline.lineWidth = borderWidth
        outline.stroke()
    }

    static func slide(step: Int, images: [CGImage]) -> CGImage {
        bitmap(width: 1400, height: 900) {
            NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1).setFill()
            NSRect(x: 0, y: 0, width: 1400, height: 900).fill()
            text("必要なところを集めて、", x: 52, y: 730, size: 36, weight: .semibold)
            text("ひと貼り。", x: 52, y: 645, size: 58, weight: .bold, color: accent)
            // 右の画像の番号と取り違えないよう、手順には数字を付けない。
            for (index, title) in ["必要な部分を撮る", "一枚にまとめる", "吹き出しや囲みで示して貼る"].enumerated() {
                let selected = index + 1 == step
                let y = CGFloat(490 - index * 90)
                if selected { accent.setFill(); NSBezierPath(roundedRect: NSRect(x: 52, y: y, width: 6, height: 36), xRadius: 3, yRadius: 3).fill() }
                text(title, x: 76, y: y, size: 28, weight: selected ? .bold : .regular, color: selected ? accent : sub)
            }
            text("架空の画面を使った機能紹介です。", x: 52, y: 36, size: 18, color: sub)
            let height = CGFloat(780) / CGFloat(images.count)
            for (index, image) in images.enumerated() {
                let area = NSRect(x: 580, y: 60 + CGFloat(images.count - 1 - index) * height + 10,
                                  width: 760, height: height - 20)
                guard step == 1 else { fit(image, in: area); continue }
                // 範囲選択中と同じく、選んだ所だけを明るく残す。
                NSColor(srgbRed: 0.42, green: 0.45, blue: 0.54, alpha: 1).setFill()
                NSBezierPath(roundedRect: area, xRadius: 14, yRadius: 14).fill()
                NSColor(srgbRed: 0.52, green: 0.55, blue: 0.64, alpha: 1).setFill()
                for dot in 0..<3 {
                    NSBezierPath(ovalIn: NSRect(x: area.minX + 20 + CGFloat(dot) * 22, y: area.maxY - 32, width: 12, height: 12)).fill()
                }
                for line in 0..<6 {
                    let y = area.maxY - 80 - CGFloat(line) * 44
                    NSBezierPath(roundedRect: NSRect(x: area.minX + 20, y: y, width: line % 2 == 0 ? 90 : 64, height: 14), xRadius: 7, yRadius: 7).fill()
                }
                NSBezierPath(roundedRect: NSRect(x: area.minX + 150, y: area.minY + 22, width: 330, height: 14), xRadius: 7, yRadius: 7).fill()
                let inner = NSRect(x: area.minX + 145, y: area.minY + 56, width: area.width - 175, height: area.height - 104)
                fit(image, in: inner, border: accent, borderWidth: 5)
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

    /// 製品のViewを画面の外で描く。
    static func snapshot(_ content: NSView, size: NSSize?, to url: URL) async throws {
        let frame = NSRect(origin: .zero, size: size ?? content.fittingSize)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = content
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        try await Task.sleep(for: .seconds(1.5))
        try write(content, to: url)
        window.orderOut(nil)
    }

    static func write(_ content: NSView, to url: URL) throws {
        content.layoutSubtreeIfNeeded()
        let pixels = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(content.bounds.width * 2),
            pixelsHigh: Int(content.bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        pixels.size = content.bounds.size
        content.cacheDisplay(in: content.bounds, to: pixels)
        try pixels.representation(using: .png, properties: [:])!.write(to: url)
    }

    static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        precondition(condition(), "fixture did not settle")
    }

    /// 初回案内・小窓・集めた画像のパネルを、架空の画像と一時フォルダだけで描く。
    static func appViews(sources: [M0ImageAsset], to directory: URL) async throws {
        try await snapshot(NSHostingView(rootView: OneClipOnboardingView(startCapture: {}, later: {})), size: nil,
                           to: directory.appendingPathComponent("app-onboarding.png"))

        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("oneclip-readme-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let results = CaptureResultController(archive: CaptureArchive(directory: temporary),
                                              preferences: CapturePreferences(defaults: nil))
        results.canStartCollectionFromLatest = { true }
        results.receive(try M0ImageComposer.compose(assets: [sources[0]]).pngData, copied: true)
        try await waitUntil { !results.isSaving && results.isPreviewVisible }
        try await Task.sleep(for: .milliseconds(500))
        let panel = NSApplication.shared.windows.first { $0 is NSPanel && $0.isVisible && $0.frame.width == 296 }!
        try write(panel.contentView!, to: directory.appendingPathComponent("app-result.png"))
        results.dismissPreview()

        let display = try CaptureDisplaySnapshot(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
        let interface = FixtureInterface(selection: try CaptureSelection(display: display,
            rect: CGRect(x: 100, y: 100, width: 490, height: 165)))
        let collection = CollectionCaptureCoordinator(capturer: FixtureCapturer(asset: sources[1]), interface: interface,
            clipboard: FixtureClipboard(), workSlot: CaptureWorkerSlot(),
            preferences: CapturePreferences(defaults: nil, hasSeenCollectionGuide: true),
            permissionCheck: { true }, permissionRequest: { false }, protectedDataCheck: { true },
            displayAtPointer: { display })
        let first = sources[0]
        collection.beginFromSavedImage { _, _ in first }
        try await waitUntil { collection.assets.count == 2 && !collection.isWorking }
        try await snapshot(CollectionPanelController.makeDiagnosticContent(coordinator: collection, interface: .shared),
                           size: NSSize(width: 520, height: 640), to: directory.appendingPathComponent("app-collection.png"))
        collection.stop()
    }

    static func main() async throws {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.appearance = NSAppearance(named: .aqua)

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
            CaptureAnnotation(kind: .rectangle, start: point(362, 122), end: point(468, 178)),
            CaptureAnnotation(kind: .comment, start: point(474, 150), end: point(600, 60), text: "ここを10秒に\n変えてください")
        ])
        try annotated.pngData.write(to: directory.appendingPathComponent("annotated-output.png"))
        let slides = [slide(step: 1, images: sources.map(\.image)), slide(step: 2, images: [merged.image]),
                      slide(step: 3, images: [annotated.image])]
        write([slides[2]], type: .png, to: directory.appendingPathComponent("oneclip-overview.png"))
        write(slides, type: .gif, to: directory.appendingPathComponent("oneclip-demo.gif"))
        try await appViews(sources: sources, to: directory)
    }
}
