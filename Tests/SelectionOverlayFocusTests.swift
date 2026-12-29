import AppKit
import Foundation

/// The range-selection overlay must not take key focus from the app being captured.
/// Window objects only: no display read, no key registration, no input delivery, no capture.
@main
struct SelectionOverlayFocusTests {
    struct Failure: Error { let message: String }

    @MainActor
    static func main() {
        do {
            let window = SelectionWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
                                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            try expect(!window.takesKeyFocus, "Overlay must not take key focus by default")
            try expect(!window.canBecomeKey, "Overlay became key-capable: the captured window would resign key")
            try expect(!window.canBecomeMain, "Overlay must never become main")
            try expect(window.keyMonitor == nil, "A new overlay owns no key monitor")
            window.takesKeyFocus = true
            try expect(window.canBecomeKey, "Fallback overlay must be able to receive keys")
            try expect(!window.canBecomeMain, "Fallback overlay must never become main")
            try expect(SelectionPurpose.single.startHint.contains("離すとコピー") &&
                       SelectionPurpose.single.startHint.contains("矢印でも選択"), "Drag and keyboard entry were conflated")
            try expect(SelectionPurpose.additional(3).keyboardHint.contains("3枚目を追加") &&
                       SelectionPurpose.replacement(2).startHint.contains("2枚目を撮り直して比較"),
                       "Collection selection lost its target")
            try expect(SelectionPurpose.recording.startHint.contains("3秒後") &&
                       SelectionPurpose.recording.keyboardHint.contains("音声なし"), "Recording presented as immediate")
            let display = CGRect(x: 0, y: 0, width: 690, height: 260)
            let selection = CGRect(x: 185, y: 30, width: 321, height: 200)
            let metrics = CGRect(x: 514, y: 30, width: 120, height: 38)
            let wide = SelectionHintLayout.position(size: CGSize(width: 640, height: 38), in: display,
                selection: selection, dimensions: metrics, allowOverlap: false)
            try expect(wide == nil, "Wide hint covered the selection")
            let narrow = SelectionHintLayout.position(size: CGSize(width: 160, height: 180), in: display,
                selection: selection, dimensions: metrics, allowOverlap: false)
            try expect(narrow != nil && narrow!.x + 160 < selection.minX, "No hint beside a tall selection")
            let full = SelectionHintLayout.position(size: CGSize(width: 220, height: 38), in: display,
                selection: display, dimensions: metrics, allowOverlap: true)
            try expect(full != nil && full!.y > metrics.maxY, "Full-screen confirmation obscured dimensions")
            print("PASS SELECTION_OVERLAY_FOCUS cases=11")
        } catch let error as Failure {
            print("FAIL \(error.message)"); exit(1)
        } catch {
            print("FAIL \(error)"); exit(1)
        }
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(message: message) }
    }
}
