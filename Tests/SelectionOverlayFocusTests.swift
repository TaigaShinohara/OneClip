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
            print("PASS SELECTION_OVERLAY_FOCUS cases=5")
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
