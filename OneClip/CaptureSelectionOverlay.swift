import AppKit
import Carbon

@MainActor
extension NativeCaptureInterface {
    func prepareForSelection() -> Bool {
        prepareForSelection(owner: .single)
    }

    func prepareForCollectionSelection() -> Bool {
        prepareForSelection(owner: .collection)
    }

    private func prepareForSelection(owner: CaptureUIOwner) -> Bool {
        guard !captureEntryBlocked else { return false }
        resultServices.dismissPreview()
        #if DEBUG
        guard !M0LabController.shared.busy else { return false }
        M0LabController.shared.invalidate(hide: true)
        welcomeWindow?.orderOut(nil)
        #endif
        hidePermission(owner: owner)
        if owner == .single { hideProblem() }
        feedbackWindow?.orderOut(nil)
        return true
    }

    func prepareForRecordingSelection() -> Bool {
        prepareForSelection(owner: .recording)
    }

    func showRecordingSelection(on display: CaptureDisplaySnapshot,
                                selected: @escaping @MainActor (CaptureSelection) -> Void,
                                cancelled: @escaping @MainActor () -> Void) {
        presentSelection(on: display, owner: .recording, action: "録画", title: "録画する範囲",
                         selected: selected, cancelled: cancelled)
    }

    func hideRecordingSelection() { _ = hideSelection(owner: .recording) }

    func showSelection(on display: CaptureDisplaySnapshot,
                       selected: @escaping @MainActor (CaptureSelection) -> Void,
                       cancelled: @escaping @MainActor () -> Void) {
        let collection = collectionCoordinator?.phase == .selecting
        let target = collectionCoordinator?.replacementIndex
        let action = collection ? (target == nil ? "追加" : "取り直し") : "コピー"
        let title = collection ? target.map { "素材\($0 + 1)を取り直す範囲" } ?? "追加する範囲" : "撮影範囲"
        presentSelection(on: display, owner: collection ? .collection : .single, action: action, title: title,
                         selected: selected, cancelled: cancelled)
    }

    private func presentSelection(on display: CaptureDisplaySnapshot, owner: CaptureUIOwner,
                                  action: String, title: String,
                                  selected: @escaping @MainActor (CaptureSelection) -> Void,
                                  cancelled: @escaping @MainActor () -> Void) {
        _ = hideSelection(owner: selectionOwner)
        let settings = CaptureSettingsController.shared
        if let window = settings.captureWindow {
            selectionSettingsFrame = window.frame
            let generation = settings.captureGeneration
            selectionSettingsScope = try? SettingsCaptureScope(window: window, validate: { [weak settings, weak window] in
                guard let settings, let window else { return false }
                return settings.captureGeneration == generation && settings.captureWindow === window
                    && !settings.blocksCapture
            })
        }
        // Never activate OneClip here: activation reorders windows and closes the target app's
        // transient UI before it can be captured. A nonactivating panel still receives the keys.
        let window = SelectionWindow(contentRect: display.frame, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
        window.hidesOnDeactivate = false
        window.setFrame(display.frame, display: false)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        selectionOwner = owner
        let view = RegionSelectionView(display: display, expandedHelp: expandedSelectionHelp,
                                       actionLabel: action, selectionTitle: title,
                                       selected: selected, cancelled: cancelled)
        expandedSelectionHelp = false
        view.frame = NSRect(origin: .zero, size: display.frame.size)
        window.contentView = view
        selectionWindow = window
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        window.displayIfNeeded()
    }

    func hideSelection() -> Bool { hideSelection(owner: .single) }
    func hideCollectionSelection() -> Bool { hideSelection(owner: .collection) }
    private func hideSelection(owner: CaptureUIOwner?) -> Bool {
        guard selectionOwner == owner else { return true }
        selectionSettingsFrame = nil
        selectionSettingsScope = nil
        guard let window = selectionWindow else { return true }
        window.orderOut(nil)
        let hidden = !window.isVisible
        if hidden { selectionWindow = nil; selectionOwner = nil }
        return hidden
    }

    func settingsCaptureScope(for selection: CaptureSelection) throws -> SettingsCaptureScope? {
        let current = CaptureSettingsController.shared.captureWindow?.frame
        let overlapsOriginal = selectionSettingsFrame?.intersects(selection.rect) == true
        let overlapsCurrent = current?.intersects(selection.rect) == true
        guard overlapsOriginal || overlapsCurrent else { return nil }
        guard let scope = selectionSettingsScope, scope.validate() else { throw ScreenshotError.settingsUnavailable }
        return scope
    }
}

final class SelectionWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class RegionSelectionView: NSView {
    private let display: CaptureDisplaySnapshot
    private let selected: @MainActor (CaptureSelection) -> Void
    private let cancelled: @MainActor () -> Void
    private var dragStart: CGPoint?
    private var selection: CaptureSelection?
    private var dragPreview: CGRect?
    private var hint: String
    private let expandedHelp: Bool
    private let actionLabel: String
    private let selectionTitle: String
    private var confirmed = false
    override var acceptsFirstResponder: Bool { true }
    /// The first click must start the drag even if the window was not key yet.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }

    init(display: CaptureDisplaySnapshot, expandedHelp: Bool, actionLabel: String, selectionTitle: String,
         selected: @escaping @MainActor (CaptureSelection) -> Void,
         cancelled: @escaping @MainActor () -> Void) {
        self.display = display; self.selected = selected; self.cancelled = cancelled
        self.expandedHelp = expandedHelp
        self.actionLabel = actionLabel
        self.selectionTitle = selectionTitle
        hint = "ドラッグを離すと\(actionLabel)・矢印でも選択・Escで取消・1つの画面内"
        super.init(frame: NSRect(origin: .zero, size: display.frame.size))
        setAccessibilityLabel("\(selectionTitle)の選択。確定すると\(actionLabel)します。ドラッグ、または矢印で開始。Shiftと矢印で大きさを変更、Returnで確定、Escapeで取消。")
    }

    required init?(coder: NSCoder) { nil }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    // Cursor rects are not applied while another app is active.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .cursorUpdate, .mouseMoved],
                                       owner: self))
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.crosshair.set() }

    override func mouseDown(with event: NSEvent) {
        guard !confirmed else { return }
        selection = nil
        dragStart = globalPoint(event)
        dragPreview = nil
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard !confirmed, let start = dragStart else { return }
        dragPreview = try? RegionGeometry.dragRect(display: display, start: start, current: globalPoint(event))
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard !confirmed, let start = dragStart else { return }
        dragStart = nil
        do {
            let value = try RegionGeometry.finishDrag(display: display, start: start, end: globalPoint(event))
            selection = value
            confirmed = true
            selected(value)
        } catch {
            selection = nil; dragPreview = nil
            hint = "\(actionLabel)していません。画面の内側で、1ピクセル以上の範囲を選び直してください"
            needsDisplay = true
        }
    }

    override func keyDown(with event: NSEvent) {
        guard !confirmed else { return }
        if event.keyCode == UInt16(kVK_Escape) { confirmed = true; cancelled(); return }
        if event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter) {
            guard let selection, dragStart == nil else { return }
            confirmed = true; selected(selection); return
        }
        let direction: RegionArrowDirection?
        switch Int(event.keyCode) {
        case kVK_LeftArrow: direction = .left
        case kVK_RightArrow: direction = .right
        case kVK_UpArrow: direction = .up
        case kVK_DownArrow: direction = .down
        default: direction = nil
        }
        // Unhandled keys are swallowed (no system beep), and Command/Control + arrow is not ours.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let direction, dragStart == nil, !flags.contains(.command), !flags.contains(.control) else { return }
        do {
            selection = try RegionGeometry.adjusting(selection: selection, display: display, direction: direction,
                                                      resize: event.modifierFlags.contains(.shift),
                                                      accelerated: event.modifierFlags.contains(.option))
            dragPreview = nil
            hint = "矢印で移動・Shift+矢印で大きさ・Option併用で10pt・Enterで\(actionLabel)・Escで取消"
            needsDisplay = true
        } catch { hint = "範囲を確認できません。Escで取り消し、もう一度選んでください"; needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        bounds.fill(using: .copy)
        let globalRect = selection?.rect ?? dragPreview
        let rect = globalRect.map { NSRect(x: $0.minX - display.frame.minX, y: $0.minY - display.frame.minY,
                                          width: $0.width, height: $0.height) }
        NSColor.black.withAlphaComponent(0.35).setFill()
        let dim = NSBezierPath(rect: bounds)
        if let rect { dim.appendRect(rect) }
        dim.windingRule = .evenOdd
        dim.fill()
        if let rect {
            NSColor.white.setStroke()
            let path = NSBezierPath(rect: rect); path.lineWidth = 1 / display.scale; path.stroke()
            let width = Int((rect.width * display.scale).rounded())
            let height = Int((rect.height * display.scale).rounded())
            drawLabel("\(width) × \(height) px", at: NSPoint(x: min(max(rect.minX, 12), bounds.width - 200),
                                                                 y: rect.minY - 8), topAligned: true, avoiding: rect)
        }
        let instruction = drawLabel("\(selectionTitle)・\(hint)",
                                    at: NSPoint(x: 24, y: bounds.height - 24), topAligned: true)
        if expandedHelp && selection == nil && dragStart == nil {
            drawLabel("キーボード: 矢印で範囲を作成 → 移動/大きさ調整 → Enterで\(actionLabel)",
                      at: NSPoint(x: 24, y: instruction.minY - 10), topAligned: true)
        }
    }

    @discardableResult
    private func drawLabel(_ value: String, at point: NSPoint, topAligned: Bool = false,
                           avoiding selection: NSRect? = nil) -> NSRect {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 3
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
        let text = NSAttributedString(string: value, attributes: attributes)
        var x = min(max(12, point.x), max(12, bounds.width - 40))
        let availableWidth = max(1, bounds.width - x - 12)
        let textWidth = max(1, availableWidth - 28)
        let measured = text.boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading])
        let width = min(availableWidth, ceil(measured.width) + 28)
        let height = ceil(measured.height) + 20
        var desiredY = topAligned ? point.y - height : point.y
        if let selection, desiredY < 12 {
            // Keep dimensions outside the selection when there is room on another side.
            if selection.maxY + 8 + height <= bounds.height - 12 {
                desiredY = selection.maxY + 8
            } else if selection.maxX + 8 + width <= bounds.width - 12 {
                x = selection.maxX + 8
                desiredY = selection.minY
            } else if selection.minX - 8 - width >= 12 {
                x = selection.minX - 8 - width
                desiredY = selection.minY
            }
        }
        let y = max(12, min(desiredY, bounds.height - height - 12))
        let rect = NSRect(x: x, y: y, width: width, height: height)
        let bubble = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
        NSColor(calibratedRed: 0.13, green: 0.15, blue: 0.20, alpha: 0.96).setFill()
        bubble.fill()
        NSColor.white.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.6 : 0.16).setStroke()
        bubble.lineWidth = 1
        bubble.stroke()
        text.draw(with: rect.insetBy(dx: 14, dy: 10), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return rect
    }

    private func globalPoint(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: display.frame.minX + point.x, y: display.frame.minY + point.y)
    }
}
