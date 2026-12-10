#if DEBUG
import AppKit
import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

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

    func snapshot(_ window: NSWindow, name: String, in directory: URL? = nil) {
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
        try? rep.representation(using: .png, properties: [:])?.write(to: (directory ?? root).appendingPathComponent(name))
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

/// Debug専用：画面収録が未許可の状態を模擬し、録画用の許可画面を実際のウィンドウで確かめる（M7）。
/// `--m7-recording-permission-lab` で起動した時だけ使う。OSの許可は求めず、macOSの設定も変えない。
/// 「許可を求める」を押すと、以後は許可されたものとして扱う。
@MainActor
enum M7RecordingPermissionLab {
    static var isEnabled: Bool { CommandLine.arguments.contains("--m7-recording-permission-lab") }
    private static var simulatedGrant = false
    static func permissionGranted() -> Bool { simulatedGrant }
    static func requestPermission() { simulatedGrant = true }
}

/// Debug専用の実画面録画の試験（M7・T16）。`--m7-record-lab --m7-record-rect=x,y,w,h` で起動した時だけ使う。
/// 範囲（画面左上原点のポイント）を選んだものとして録画を始め、数秒で止め、編集画面で分割・削除・保存してコピーする。
/// 録画と書き出しは一時フォルダだけに置く。コピーは製品と同じく一般のクリップボードへ書く。
@MainActor
final class M7RecordLab: RecordingInterface {
    static let shared = M7RecordLab()
    static var isEnabled: Bool { CommandLine.arguments.contains("--m7-record-lab") }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("OneClip-M7RecordLab", isDirectory: true)
    private var lines: [String] = []
    private var failures = 0
    private var coordinator: RecordingCoordinator?
    private var editor: ClipEditorController?

    private static func argument(_ name: String) -> String? {
        CommandLine.arguments.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) }
    }

    private func check(_ ok: Bool, _ name: String) {
        lines.append((ok ? "PASS " : "FAIL ") + name)
        if !ok { failures += 1 }
    }

    private func wait(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    private func waitUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline { if condition() { return true }; await wait(0.1) }
        return condition()
    }

    private func finish() {
        let text = (lines + [failures == 0 ? "RESULT PASS \(lines.count) checks" : "RESULT FAIL \(failures)"]).joined(separator: "\n") + "\n"
        try? text.write(to: root.appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }

    func run() async {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let preflight = CGPreflightScreenCaptureAccess()
        var shareable = "not tried"
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            shareable = "ok (\(content.displays.count) displays)"
        } catch {
            shareable = "error \((error as NSError).domain) \((error as NSError).code)"
        }
        lines.append("INFO preflight=\(preflight) shareableContent=\(shareable) bundle=\(Bundle.main.bundleIdentifier ?? "-") path=\(Bundle.main.bundlePath)")
        guard preflight else {
            _ = CGRequestScreenCaptureAccess()
            check(false, "screen recording permission is not granted yet (requested)")
            finish()
            return
        }
        let numbers = (Self.argument("--m7-record-rect") ?? "").split(separator: ",").compactMap { Double($0) }
        let seconds = Double(Self.argument("--m7-record-seconds") ?? "") ?? 4
        guard numbers.count == 4, let main = NSScreen.screens.first else {
            check(false, "bad --m7-record-rect"); finish(); return
        }
        // 左上原点（ウィンドウの位置と同じ）から、AppKit の左下原点へ。
        let rect = CGRect(x: numbers[0].rounded(), y: (main.frame.height - numbers[1] - numbers[3]).rounded(),
                          width: numbers[2].rounded(), height: numbers[3].rounded())
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }),
              let display = try? ScreenshotService.snapshot(for: screen),
              let selection = try? CaptureSelection(display: display, rect: rect) else {
            check(false, "selection \(rect) is not inside one display"); finish(); return
        }
        let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
        let archive = RecordingArchive(directory: recordings)
        try? archive.prepareDirectory()
        let services = RecordingCoordinator.Services(
            permissionGranted: { CGPreflightScreenCaptureAccess() },
            requestPermission: {}, // 試験モードはOSの許可を求めない。
            displayAtPointer: { display },
            makeSource: { selection, plan in try await ScreenCaptureFrameSource.make(selection: selection, plan: plan) },
            countdownTick: { try await Task.sleep(nanoseconds: 1_000_000_000) },
            now: { Date() })
        let coordinator = RecordingCoordinator(interface: self, services: services,
                                               recorder: ScreenRecorder(archive: archive))
        self.coordinator = coordinator
        var recorded: URL?
        coordinator.onRecorded = { recorded = $0 }
        pendingSelection = selection
        coordinator.begin()
        check(await waitUntil(8) { coordinator.phase == .recording }, "countdown then recording starts")
        await wait(seconds)
        coordinator.stop()
        check(await waitUntil(20) { recorded != nil }, "recording saved: \(coordinator.statusText)")
        guard let source = recorded else { finish(); return }
        let asset = AVURLAsset(url: source)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let size = (try? await asset.loadTracks(withMediaType: .video).first?.load(.naturalSize)) ?? .zero
        check(abs(duration - seconds) < 1.0, "recorded length \(String(format: "%.2f", duration))s")
        check(Int(size.width) == Int(rect.width * display.scale) && Int(size.height) == Int(rect.height * display.scale),
              "recorded size \(Int(size.width))×\(Int(size.height)) for \(Int(rect.width))×\(Int(rect.height))pt @\(display.scale)x")
        let generator = AVAssetImageGenerator(asset: asset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        if let image = try? await generator.image(at: CMTime(seconds: duration / 2, preferredTimescale: 600)).image {
            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                .write(to: root.appendingPathComponent("frame-middle.png"))
        }

        let editor = ClipEditorController(services: .init(
            archive: archive, minimumFreeBytes: 0, copyFile: { url in
                let board = NSPasteboard.general
                board.clearContents()
                return board.writeObjects([url as NSURL])
            },
            confirmDiscard: ClipEditorController.confirmDiscardAlert, showsWindow: true))
        self.editor = editor
        await editor.open(url: source)
        guard editor.canEdit, let window = editor.debugWindow else { check(false, "editor opened"); finish(); return }
        check(true, "editor opened with the recording")
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        await wait(1.5)
        M7ClipLab.shared.snapshot(window, name: "editor-recorded.png", in: root)
        let half = (duration / 2 * 30).rounded() / 30
        editor.seek(to: half)
        await wait(0.3)
        func key(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags = []) async {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags,
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil, characters: characters,
                                                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                    NSApp.postEvent(event, atStart: false)
                }
            }
            await wait(0.4)
        }
        await key("s", code: 1)
        await key(String(UnicodeScalar(0x7F)!), code: 51)
        check(editor.timeline?.segments.count == 1, "S then Delete keeps the first half")
        await key("s", code: 1, flags: .command)
        check(await waitUntil(30) { !editor.isExporting && editor.lastExportURL != nil }, "save and copy: \(editor.statusText)")
        if let url = editor.lastExportURL {
            let length = (try? await AVURLAsset(url: url).load(.duration).seconds) ?? 0
            check(abs(length - half) < 0.2, "exported length \(String(format: "%.2f", length))s (expected \(String(format: "%.2f", half))s)")
            let copied = NSPasteboard.general.readObjects(forClasses: [NSURL.self]) as? [URL]
            check(copied == [url], "general clipboard holds the exported file URL")
            try? url.path.write(to: root.appendingPathComponent("exported-path.txt"), atomically: true, encoding: .utf8)
        }
        M7ClipLab.shared.snapshot(window, name: "editor-saved.png", in: root)
        lines.append("INFO feedback: " + feedback.joined(separator: " / "))
        // 貼り付けの確認が終わるまで編集画面は開いたままにし、結果だけ先に書く。
        let text = (lines + [failures == 0 ? "RESULT PASS \(lines.count - 1) checks" : "RESULT FAIL \(failures)"]).joined(separator: "\n") + "\n"
        try? text.write(to: root.appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
    }

    // MARK: RecordingInterface（範囲選択だけを置き換え、表示は製品の HUD を使う）

    private var pendingSelection: CaptureSelection?
    private var feedback: [String] = []

    func prepareForRecordingSelection() -> Bool { true }
    func showRecordingSelection(on display: CaptureDisplaySnapshot,
                                selected: @escaping @MainActor (CaptureSelection) -> Void,
                                cancelled: @escaping @MainActor () -> Void) {
        guard let selection = pendingSelection else { cancelled(); return }
        Task { @MainActor in selected(selection) }
    }
    func hideRecordingSelection() {}
    /// 試験モードは許可を求めず、未許可なら取り消して結果に残す。
    func showRecordingPermission() {
        feedback.append("permission required")
        Task { @MainActor [weak self] in self?.coordinator?.cancel() }
    }
    func hideRecordingPermission() {}
    func confirmRecordingDownscale(factor: Double) -> Bool { false }
    func showRecordingHUD(selection: CaptureSelection, state: RecordingHUDState,
                          stop: @escaping @MainActor () -> Void, cancel: @escaping @MainActor () -> Void) {
        RecordingHUDController.shared.show(selection: selection, state: state, stop: stop, cancel: cancel)
    }
    func updateRecordingHUD(_ state: RecordingHUDState) { RecordingHUDController.shared.update(state) }
    func hideRecordingHUD() { RecordingHUDController.shared.hide() }
    func showFeedback(_ message: String) { feedback.append(message) }
}
#endif
