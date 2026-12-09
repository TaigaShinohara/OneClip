#if DEBUG
import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// Debug専用の安全な編集試験（M7・T17）。`--m7-clip-lab` で起動した時だけ使う。
/// 架空の動画を一時フォルダに作り、その中だけで編集・書き出しを行う。画面の取得・画面収録の許可・
/// 一般のクリップボードは使わず、コピーは専用のpasteboardへ書く。
@MainActor
final class M7ClipLab {
    static let shared = M7ClipLab()
    static var isEnabled: Bool { CommandLine.arguments.contains("--m7-clip-lab") }

    /// 専用のpasteboardの名前。外部の確認手順がこの名前で読み取る。
    static let pasteboardName = NSPasteboard.Name("com.oneclip.m7-clip-lab")
    let root: URL
    private(set) var editor: ClipEditorController?
    private var preparing = false

    private init() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("OneClip-M7ClipLab", isDirectory: true)
    }

    func show() {
        if let editor, editor.isOpen { editor.show(); return }
        guard !preparing else { return }
        preparing = true
        Task {
            defer { preparing = false }
            do {
                let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
                let archive = RecordingArchive(directory: recordings)
                try archive.prepareDirectory()
                let source = recordings.appendingPathComponent("OneClip-Recording-M7Lab.mp4")
                if !FileManager.default.fileExists(atPath: source.path) {
                    try await Self.makeMovie(at: source, seconds: 6)
                }
                let board = NSPasteboard(name: Self.pasteboardName)
                let editor = editor ?? ClipEditorController(services: .init(
                    archive: archive, minimumFreeBytes: 0,
                    copyFile: { url in
                        board.clearContents()
                        return board.writeObjects([url as NSURL])
                    },
                    confirmDiscard: ClipEditorController.confirmDiscardAlert,
                    showsWindow: true))
                self.editor = editor
                await editor.open(url: source)
            } catch {
                NativeCaptureInterface.shared.showFeedback("安全な試験: 架空の動画を作れませんでした")
            }
        }
    }

    static var isSelfTest: Bool { CommandLine.arguments.contains("--m7-clip-lab-selftest") }

    /// 実際の編集画面のウィンドウへ、アプリのイベント列を通してキー操作を送り、結果を確かめる。
    /// 結果は一時フォルダの `selftest.txt` と、自分のウィンドウだけを描いた `editor-*.png` に残す。
    func runSelfTest() async {
        var lines: [String] = []
        var failures = 0
        func check(_ ok: Bool, _ name: String) {
            lines.append((ok ? "PASS " : "FAIL ") + name)
            if !ok { failures += 1 }
        }
        func wait(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        func waitUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { if condition() { return true }; await wait(0.05) }
            return condition()
        }
        show()
        guard await waitUntil(15, { editor?.canEdit == true }), let editor, let window = editor.debugWindow else {
            finish(["FAIL editor did not open"], failures: 1)
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        _ = await waitUntil(3) { window.isKeyWindow }
        check(window.isKeyWindow, "editor window becomes key")
        await wait(1.5)
        snapshot(window, name: "editor-initial.png")
        check(editor.thumbnails.count == ClipEditorController.thumbnailCount, "timeline thumbnails loaded (\(editor.thumbnails.count))")
        let item = editor.player.currentItem
        check(item?.status == .readyToPlay && item?.presentationSize == CGSize(width: 320, height: 180),
              "preview player is ready (\(Int(item?.presentationSize.width ?? 0))×\(Int(item?.presentationSize.height ?? 0)))")

        func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) async {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: characters,
                                                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
            await wait(0.4)
        }

        await key(" ", code: 49)
        check(editor.isPlaying, "Space starts playback")
        await wait(1.2)
        let played = editor.playhead
        await key(" ", code: 49)
        check(!editor.isPlaying && played > 0.5, "Space stops playback (played \(String(format: "%.2f", played))s)")

        editor.seek(to: 2.0)
        await wait(0.3)
        await key(String(UnicodeScalar(NSRightArrowFunctionKey)!), code: 124, flags: [.function, .numericPad])
        check(abs(editor.playhead - (2.0 + 1.0 / 30.0)) < 0.02, "Right arrow steps one frame")
        await key(String(UnicodeScalar(NSLeftArrowFunctionKey)!), code: 123, flags: [.shift, .function, .numericPad])
        check(abs(editor.playhead - (1.0 + 1.0 / 30.0)) < 0.02, "Shift+Left steps one second back (at \(String(format: "%.3f", editor.playhead)))")

        editor.seek(to: 3.0)
        await wait(0.3)
        await key("s", code: 1)
        check(editor.timeline?.segments.count == 2 && editor.selectedIndex == 1, "S splits at the playhead")
        await key(String(UnicodeScalar(0x7F)!), code: 51)
        check(editor.timeline?.segments == [ClipSegment(start: 0, end: 3)],
              "Delete removes the selected segment (segments \(editor.timeline?.segments.count ?? -1), selected \(editor.selectedIndex ?? -1), canDelete \(editor.canDelete))")
        await key("z", code: 6, flags: .command)
        check(editor.timeline?.segments.count == 2, "Command-Z undoes")
        await key("Z", code: 6, flags: [.command, .shift])
        check(editor.timeline?.segments.count == 1 && editor.isDirty, "Shift-Command-Z redoes")
        editor.seek(to: 0.5)
        await wait(0.3)
        await key("i", code: 34)
        check(abs((editor.timeline?.start ?? 0) - 0.5) < 0.01, "I sets the start at the playhead")
        editor.seek(to: 2.5)
        await wait(0.3)
        await key("o", code: 31)
        check(abs((editor.timeline?.end ?? 0) - 2.5) < 0.01, "O sets the end at the playhead")
        await wait(0.5)
        snapshot(window, name: "editor-edited.png")

        await key("s", code: 1, flags: .command)
        check(editor.isExporting || editor.lastExportURL != nil, "Command-S starts save and copy")
        let exported = await waitUntil(20) { !editor.isExporting && editor.lastExportURL != nil }
        check(exported && !editor.isDirty, "export finished: \(editor.statusText)")
        let copied = NSPasteboard(name: Self.pasteboardName).readObjects(forClasses: [NSURL.self]) as? [URL]
        check(copied != nil && copied == editor.lastExportURL.map { [$0] }, "file URL is on the private pasteboard only")
        if let url = editor.lastExportURL {
            let length = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            check(abs(length - 2.0) < 0.15, "exported length \(String(format: "%.2f", length))s (expected 2.0s)")
        }
        snapshot(window, name: "editor-saved.png")
        window.performClose(nil)
        await wait(0.5)
        check(!editor.isOpen && !window.isVisible, "a clean editor closes with the window close button")
        finish(lines, failures: failures)
    }

    private func snapshot(_ window: NSWindow, name: String) {
        // SwiftUI の文字やボタンは層で描かれるため、層の木をそのまま描く（動画の層は写らない）。
        guard let view = window.contentView?.superview ?? window.contentView, let layer = view.layer else { return }
        let scale = window.backingScaleFactor
        let width = Int(view.bounds.width * scale), height = Int(view.bounds.height * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        if !layer.isGeometryFlipped, view.isFlipped {
            context.translateBy(x: 0, y: view.bounds.height)
            context.scaleBy(x: 1, y: -1)
        }
        layer.render(in: context)
        guard let image = context.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: root.appendingPathComponent(name))
    }

    private func finish(_ lines: [String], failures: Int) {
        let text = (lines + [failures == 0 ? "RESULT PASS \(lines.count) checks" : "RESULT FAIL \(failures)"]).joined(separator: "\n") + "\n"
        try? text.write(to: root.appendingPathComponent("selftest.txt"), atomically: true, encoding: .utf8)
        print(text)
        NSApp.terminate(nil)
    }

    /// 320×180・30fps。暗い背景の上を白い四角が左から右へ動き、下端の帯が経過を示す。
    static func makeMovie(at url: URL, seconds: Double) async throws {
        let width = 320, height = 180
        let plan = try RecordingOutputPlan.make(pixelWidth: width, pixelHeight: height, framesPerSecond: 30)
        let writer = try RecordingWriter(url: url, plan: plan, maximumDuration: 300)
        let frames = Int(seconds * 30)
        for index in 0..<frames {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &buffer)
            guard let buffer else { throw RecordingError.writerFailed }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) {
                let row = CVPixelBufferGetBytesPerRow(buffer)
                let progress = Double(index) / Double(max(frames - 1, 1))
                let squareX = Int(progress * Double(width - 40))
                let second = index / 30
                for y in 0..<height {
                    for x in 0..<width {
                        let p = base + y * row + x * 4
                        var (b, g, r): (UInt8, UInt8, UInt8) = (60, 40, 30)
                        if y >= 70, y < 110, x >= squareX, x < squareX + 40 { (b, g, r) = (250, 250, 250) }
                        if y >= height - 12, Double(x) < progress * Double(width) {
                            (b, g, r) = second % 2 == 0 ? (80, 200, 255) : (255, 160, 80)
                        }
                        p[0] = b; p[1] = g; p[2] = r; p[3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            var appended = false
            for _ in 0..<200 {
                if case .appended = writer.append(buffer, at: CMTime(value: CMTimeValue(index), timescale: 30)) {
                    appended = true
                    break
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard appended else { throw RecordingError.writerFailed }
        }
        _ = try await writer.finish(at: CMTime(value: CMTimeValue(frames), timescale: 30))
    }
}
#endif
