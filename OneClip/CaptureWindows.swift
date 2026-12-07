import AppKit

@MainActor
extension NativeCaptureInterface {
    func makeWindow(title: String, size: NSSize) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.center()
        return window
    }

    func resizeToFit(_ window: NSWindow?) {
        if let window, let content = window.contentView, !(content is NSScrollView) {
            let ideal = content.fittingSize
            let available = (window.screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1200, height: 800)
            if ideal.width > 0, ideal.height > 0 {
                let size = NSSize(width: min(ideal.width, available.width - 60),
                                  height: min(ideal.height, available.height - 100))
                if ideal.height > size.height || ideal.width > size.width {
                    let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
                    scroll.hasVerticalScroller = true
                    scroll.hasHorizontalScroller = ideal.width > size.width
                    scroll.autohidesScrollers = true
                    content.setFrameSize(ideal)
                    scroll.documentView = content
                    window.contentView = scroll
                }
                window.setContentSize(size)
            }
        }
    }

    func show(_ window: NSWindow?) {
        resizeToFit(window)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Refits a visible guide window after its content changes size, without activating it.
    /// `target` is read after layout, so a window that changed owner in between is left alone.
    func refitContent(of target: @escaping @MainActor (NativeCaptureInterface) -> NSWindow?) {
        // Wait for layout.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = target(self), window.isVisible else { return }
            if let scroll = window.contentView as? NSScrollView, let content = scroll.documentView {
                scroll.documentView = nil
                window.contentView = content
            }
            window.contentView?.layoutSubtreeIfNeeded()
            self.resizeToFit(window)
        }
    }
}
