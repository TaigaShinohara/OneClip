import AppKit
import SwiftUI

/// 注釈編集画面のショートカットを、実際のキーイベント（NSApplication.sendEvent）で確認する。
/// SwiftUIのApp（MenuBarExtra＋メインメニュー）の中で起動し、架空PNG・偽クリップボード・一時フォルダだけを使う。
/// `--ax-press` は許可済みの環境でのみ、別プロセスから実際の AXPress を試す。
/// `--focus-canvas` を付けると、キャンバスを最初の入力先にして試す。
@MainActor
final class ShortcutClipboard: CaptureClipboardWriting {
    var count = 4
    var calls = 0
    var changeCount: Int { count }
    func writePNG(_ data: Data, expectedChangeCount: Int) -> M0ClipboardProbe.Outcome {
        calls += 1
        count += 1
        return .init(code: .writeAccepted, expectedChangeCount: expectedChangeCount,
                     observedChangeCount: count, preparedChangeCount: count)
    }
}

final class ShortcutProbeDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        setvbuf(stdout, nil, _IONBF, 0)
        NSApp.setActivationPolicy(.accessory)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            var failed = false
            do { failed = try await Self.run() } catch { print("ERROR \(error)"); failed = true }
            exit(failed ? 1 : 0)
        }
    }

    @MainActor static func pump(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    @MainActor static func key(_ window: NSWindow, _ chars: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags) async {
        if !window.isKeyWindow { NSApp.activate(ignoringOtherApps: true); window.makeKeyAndOrderFront(nil); await pump(0.2) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                NSApp.sendEvent(event)
            }
            await pump(0.12)
        }
    }

    @MainActor static func find(_ view: NSView, _ match: (NSView) -> Bool) -> NSView? {
        if match(view) { return view }
        for sub in view.subviews { if let found = find(sub, match) { return found } }
        return nil
    }

    @MainActor static func run() async throws -> Bool {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OneClip-Shortcuts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("capture-original.png")
        try M0ImageComposer.compose(assets: [M0ImageFixture.make(index: 1, width: 1000, height: 600)]).pngData.write(to: source)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: source.path)
        let clipboard = ShortcutClipboard()
        let results = CaptureResultController(archive: CaptureArchive(directory: root.appendingPathComponent("outputs")),
                                              previewsEnabled: false)
        let c = CaptureAnnotationController(results: results, clipboard: clipboard, showsWindow: true,
                                            environmentCheck: { true })
        c.open(source)
        await c.waitForWorker()
        await pump(0.6)
        guard c.image != nil, let window = NSApp.windows.first(where: { $0.title.contains("コメント・記号") && $0.isVisible }) else {
            print("ERROR editor did not open"); return true
        }
        print("env: mainMenu=\(NSApp.mainMenu?.items.map(\.title) ?? []) key=\(window.isKeyWindow) active=\(NSApp.isActive)")
        if CommandLine.arguments.contains("--focus-canvas"),
           let canvas = window.contentView.flatMap({ find($0) { String(describing: type(of: $0)).contains("AnnotationCanvasView") } }) {
            print("canvas focus: \(window.makeFirstResponder(canvas))")
        }
        if CommandLine.arguments.contains("--ax-press") {
            defer { c.invalidate() }
            let client = Process()
            client.executableURL = Bundle.main.executableURL
            client.arguments = ["--press-parent"]
            try client.run()
            for _ in 0..<400 where client.isRunning { await pump(0.05) }
            guard !client.isRunning else { client.terminate(); print("ERROR AX client timeout"); return true }
            for _ in 0..<100 where client.terminationStatus == 0 && window.isVisible { await pump(0.05) }
            guard client.terminationStatus == 0, c.isFinished, !window.isVisible,
                  c.annotations.map(\.text) == ["確認用"], clipboard.calls == 1 else {
                print("ERROR AXPress or editor state"); return true
            }
            print("OK   AXPressでコメントを5回選択し、本文フォーカス・適用・再編集・1回の保存とコピーを確認")
            return false
        }
        var failed = false
        // 直近の結果が分かるよう、各行は実際の状態（注釈数・選択・クリップボード呼出し）で判定する。
        func report(_ name: String, _ ok: Bool) { print("\(ok ? "OK  " : "NG  ") \(name)"); if !ok { failed = true } }
        let cmd = NSEvent.ModifierFlags.command
        let ctrl = NSEvent.ModifierFlags.control

        c.beginCrop()
        await pump(0.3)
        await key(window, "5", 23, [])
        report("トリミング中の数字キーで枠を破棄しない", c.isCropping && c.annotations.isEmpty)
        await key(window, "\u{1b}", 53, [])
        report("Escで切り抜きを取り消す", !c.isCropping)
        c.selectTool(.rectangle)
        await pump(0.3)
        await key(window, "\r", 36, [])
        report("Returnで仮置きを確定", c.annotations.count == 1 && !c.hasUntouchedPlacement && c.tool == nil)
        c.undo()
        c.selectTool(.number)
        await pump(0.3)
        await key(window, "\u{1b}", 53, [])
        report("Escで仮置きを取り消す", c.annotations.isEmpty && c.tool == nil)
        c.selectTool(.number)
        report("番号モードを選ぶと中央に追加", c.annotations.count == 1)
        c.selectTool(.rectangle)
        report("触らず四角囲みへ移ると番号は消えて四角が中央に追加", c.annotations.count == 1 && c.annotations[0].kind == .rectangle)
        c.selectTool(.comment)
        await pump(0.3)
        report("触らずコメントへ移ると四角は消えてコメント位置を置く", c.annotations.isEmpty && c.pendingCommentPoint != nil)
        guard let canvas = window.contentView.flatMap({ find($0) { String(describing: type(of: $0)).contains("AnnotationCanvasView") } }) else {
            print("ERROR missing canvas"); return true
        }
        func clickCenter(count: Int) async {
            let location = canvas.convert(NSPoint(x: canvas.bounds.midX, y: canvas.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: count, pressure: 1) else { failed = true; return }
                if type == .leftMouseDown { canvas.mouseDown(with: event) } else { canvas.mouseUp(with: event) }
            }
            await pump(0.3)
        }
        report("新規コメントの入力先は本文", window.firstResponder is NSTextView)
        c.commentDraft = "架空のコメント"
        c.placeComment(at: .bottomRight)
        await pump(0.3)
        report("位置選択後も下書きと本文の入力先を保持", c.commentPosition == .bottomRight &&
               c.commentDraft == "架空のコメント" && window.firstResponder is NSTextView && c.annotations.isEmpty)
        await clickCenter(count: 1)
        report("同じ位置でも本文へ戻る", window.firstResponder is NSTextView && c.commentDraft == "架空のコメント" && c.annotations.isEmpty)
        await pump(0.3)
        await key(window, "\r", 36, ctrl)
        report("⌃↩ コメントを適用", c.annotations.count == 1)
        let applied = c.annotations
        await key(window, "\u{F703}", 124, [.control, .option])
        report("VoiceOverの移動キーで注釈を動かさない", c.annotations == applied)
        let pixels = CGSize(width: 1000, height: 600)
        guard let initial = applied.first else { return true }
        let selection = try CaptureAnnotationRenderer.commentSelection(initial, imageSize: pixels)
        let scale = min(1 / window.backingScaleFactor, (canvas.bounds.width - 48) / pixels.width,
                        (canvas.bounds.height - 48) / pixels.height)
        func drag(_ pixel: CGPoint) async {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                let x = canvas.bounds.midX + (pixel.x - pixels.width / 2) * scale + (type == .leftMouseDown ? 0 : 16)
                let y = canvas.bounds.midY + (pixel.y - pixels.height / 2) * scale
                let location = canvas.convert(NSPoint(x: x, y: y), to: nil)
                guard let event = NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1) else { failed = true; return }
                switch type {
                case .leftMouseDown: canvas.mouseDown(with: event)
                case .leftMouseDragged: canvas.mouseDragged(with: event)
                default: canvas.mouseUp(with: event)
                }
            }
            await pump(0.2)
        }
        await drag(CGPoint(x: selection.body.midX, y: selection.body.maxY - 4))
        report("本文の下端をつかむと吹き出し全体が移動", c.annotations.first?.end.x != initial.end.x &&
               c.annotations.first?.start == c.annotations.first?.end)
        c.undo()
        c.selectAdjacent(1)
        await pump(0.2)
        await drag(selection.handle)
        report("丸印をドラッグすると離した位置を指し本体は動かない",
               abs((c.annotations.first?.start.x ?? 0) * pixels.width - selection.handle.x - 16 / scale) < 2 &&
               abs((c.annotations.first?.start.y ?? 0) * pixels.height - selection.handle.y) < 2 &&
               abs((c.annotations.first?.end.x ?? 0) * pixels.width - selection.body.minX) < 1)
        c.undo()
        c.selectAdjacent(1)
        await pump(0.2)
        await clickCenter(count: 2)
        guard let input = window.firstResponder as? NSTextView, input.isDescendant(of: canvas) else {
            print("ERROR inline editor missing"); return true
        }
        report("画像上の本文欄と読み上げ名", c.editingOnCanvas && input.accessibilityLabel() == "画像上のコメント本文")
        let whole = NSRange(location: 0, length: input.string.utf16.count)
        input.setMarkedText("へんかん", selectedRange: NSRange(location: 4, length: 0), replacementRange: whole)
        c.selectTool(.number)
        c.saveAndCopy()
        c.beginCrop()
        c.cancelEditing()
        report("未確定の変換を保存・破棄・ツール切替から保護",
               input.hasMarkedText() && c.editingOnCanvas && !c.isCropping && c.annotations == applied
               && !c.isWorking && clipboard.calls == 0 && window.firstResponder === input)
        input.insertText("変換", replacementRange: input.markedRange())
        await pump(0.2)
        report("変換確定後の本文を保持", !input.hasMarkedText() && c.commentDraft == "変換")
        await key(window, "5", 23, [])
        await key(window, "\r", 36, [])
        report("数字と改行は本文へ入力", c.commentDraft == "変換5\n" && c.annotations == applied)
        await key(window, "\t", 48, [])
        report("Tabで移動しても確定しない", c.editingOnCanvas && c.annotations == applied && c.commentDraft == "変換5\n"
               && window.firstResponder !== input)
        await key(window, "\u{19}", 48, .shift)
        report("逆順Tabで画像上へ戻る", window.firstResponder === input)
        await key(window, "\u{1b}", 53, [])
        report("Escで本文を復元", !c.editingOnCanvas && c.annotations == applied && c.commentDraft == applied.first?.text)
        await key(window, "\r", 36, [])
        guard let editing = window.firstResponder as? NSTextView, editing.isDescendant(of: canvas) else {
            print("ERROR Return did not start editing"); return true
        }
        editing.insertText(String(repeating: "長", count: 501), replacementRange: whole)
        await clickCenter(count: 1)
        report("無効入力のまま外側を押しても本文と選択を保持",
               window.firstResponder === editing && c.editingOnCanvas && c.commentPreview.error != nil && c.annotations == applied)
        editing.insertText("書き直し", replacementRange: NSRange(location: 0, length: editing.string.utf16.count))
        await pump(0.2)
        await key(window, "\r", 36, cmd)
        report("⌘Returnで確定し画像へ戻る", c.annotations.first?.text == "書き直し" && !c.editingOnCanvas
               && window.firstResponder === canvas)
        await key(window, "z", 6, cmd)
        report("一度の取り消しで編集前に戻る", c.annotations == applied)
        window.setContentSize(NSSize(width: 740, height: 480))
        for i in 1...3 {
            c.selectAdjacent(1)
            await pump(0.2)
            await key(window, "\r", 36, [])
            guard let field = window.firstResponder as? NSTextView, field.isDescendant(of: canvas) else {
                print("ERROR lost inline focus"); return true
            }
            field.insertText("連続編集\(i)", replacementRange: NSRange(location: 0, length: field.string.utf16.count))
            await pump(0.2)
            if i == 1 {
                c.focusSelectedComment(onCanvas: false)
                await pump(0.3)
                report("右欄に切り替えても下書きを維持", !c.editingOnCanvas && c.commentDraft == "連続編集1"
                       && window.firstResponder is NSTextView && !field.isDescendant(of: canvas))
                c.focusSelectedComment()
                await pump(0.3)
            }
            await key(window, "\r", 36, [.command, .shift])
            report("連続編集\(i)で1件だけ確定", c.annotations.count == 1 && c.annotations.first?.text == "連続編集\(i)"
                   && c.tool == .comment && c.pendingCommentPoint == nil && window.firstResponder === canvas)
        }
        await clickCenter(count: 1)
        report("続けて指す場所を選ぶと新規入力へ", c.pendingCommentPoint != nil && c.annotations.count == 1
               && window.firstResponder is NSTextView && c.commentDraft.isEmpty)
        c.cancelEditing()
        await pump(0.2)
        report("取消後に以前の本文を残さない", input.string.isEmpty && editing.string.isEmpty && !c.editingOnCanvas)
        c.requestCanvasFocus()

        c.selectTool(nil)
        await pump(0.3)
        report("「選択」へ移っても追加しない", c.annotations.count == 1 && c.pendingCommentPoint == nil)
        c.selectTool(.number)
        c.gesture(from: CGPoint(x: 0.2, y: 0.2), to: CGPoint(x: 0.2, y: 0.2))
        c.selectTool(nil)
        await pump(0.3)
        await key(window, "]", 30, cmd)
        let next = c.selectedID
        report("⌘] 次の注釈を選択", next != nil)
        await key(window, "[", 33, cmd)
        report("⌘[ 前の注釈を選択", c.selectedID != nil && c.selectedID != next)

        let before = c.annotations.count
        await key(window, "\u{7F}", 51, [])
        report("Delete 選択中を削除", c.annotations.count == before - 1)
        await key(window, "z", 6, cmd)
        report("⌘Z 元に戻す", c.annotations.count == before)
        await key(window, "Z", 6, [cmd, .shift])
        report("⇧⌘Z やり直す", c.annotations.count == before - 1 && !c.canRedo)

        await key(window, "s", 1, cmd)
        for _ in 0..<50 where c.isWorking || clipboard.calls == 0 { await pump(0.1) }
        report("⌘S 保存してコピー", clipboard.calls == 1)
        c.invalidate()
        return failed
    }
}

// AXPress が失敗を返しても画面だけは切り替わる場合があるため、外部から両方を検査する。
@main
enum ShortcutProbe {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--press-parent") {
            exit(pressParent() ? 0 : 1)
        }
        ShortcutProbeApp.main()
    }

    private static func pressParent() -> Bool {
        let pid = getppid()
        guard AXIsProcessTrusted(), let parent = NSRunningApplication(processIdentifier: pid),
              parent.executableURL?.resolvingSymlinksInPath() == Bundle.main.executableURL?.resolvingSymlinksInPath()
        else { print("ERROR Expected a trusted AX client and the synthetic parent"); return false }
        let app = AXUIElementCreateApplication(pid)
        func read(_ element: AXUIElement, _ key: String) -> AnyObject? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
            return result
        }
        func button(_ element: AXUIElement, _ name: String) -> AXUIElement? {
            if read(element, kAXRoleAttribute) as? String == kAXButtonRole,
               read(element, kAXDescriptionAttribute) as? String == name ||
               read(element, kAXTitleAttribute) as? String == name { return element }
            for child in read(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                if let match = button(child, name) { return match }
            }
            return nil
        }
        guard let window = (read(app, kAXWindowsAttribute) as? [AXUIElement])?.first(where: {
            (read($0, kAXTitleAttribute) as? String)?.contains("コメント・記号") == true
        }) else { return false }
        func focusedText() -> AXUIElement? {
            guard let focused = read(app, kAXFocusedUIElementAttribute),
                  CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
            let element = focused as! AXUIElement
            return read(element, kAXRoleAttribute) as? String == kAXTextAreaRole ? element : nil
        }
        func press(_ name: String, until ready: () -> Bool) -> Bool {
            guard let tool = button(window, name) else { print("ERROR missing", name); return false }
            let status = AXUIElementPerformAction(tool, kAXPressAction as CFString)
            guard status == .success else { print("ERROR AXPress", name, status.rawValue); return false }
            for _ in 0..<50 {
                Thread.sleep(forTimeInterval: 0.04)
                if ready() { return true }
            }
            print("ERROR AX state", name)
            return false
        }
        for index in 0..<9 {
            let name = index.isMultiple(of: 2) ? "コメント" : "選択"
            guard press(name, until: {
                guard let current = button(window, name) else { return false }
                return read(current, kAXValueAttribute) as? String == "選択中" &&
                    (focusedText() != nil) == (name == "コメント")
            }) else { return false }
        }
        guard let field = focusedText(),
              AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "確認用" as CFString) == .success,
              let apply = button(window, "コメントを適用"),
              read(apply, kAXEnabledAttribute) as? Bool == true else { return false }
        return press("コメントを適用") { button(window, "画像上で編集") != nil }
            && press("画像上で編集") { button(window, "右欄で編集") != nil && focusedText() != nil }
            && press("右欄で編集") { button(window, "画像上で編集") != nil && focusedText() != nil }
            && press("保存してコピー") { true }
    }
}

struct ShortcutProbeApp: App {
    @NSApplicationDelegateAdaptor(ShortcutProbeDelegate.self) var delegate
    var body: some Scene {
        MenuBarExtra("probe", systemImage: "viewfinder") { Button("x") {} }.menuBarExtraStyle(.menu)
    }
}
