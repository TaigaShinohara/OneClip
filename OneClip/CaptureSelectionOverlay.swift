import AppKit
import Carbon

/// The drag is final. Keyboard selection starts independently and waits for Return.
enum SelectionPurpose {
    case single, additional(Int), replacement(Int), recording

    var outcome: String {
        switch self {
        case .single: "コピー"
        case .additional(let index): "\(index)枚目を追加"
        case .replacement(let index): "\(index)枚目を撮り直して比較"
        case .recording: "3秒後に録画開始（音声なし）"
        }
    }

    var startHint: String {
        "ドラッグで囲み、離すと\(outcome)　·　矢印でも選択　·　Esc で取消"
    }

    var keyboardHint: String {
        "矢印で移動　·　Shift＋矢印でサイズ変更　·　Option 併用で10pt　·　Return で\(outcome)　·　Esc で取消"
    }
}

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
        releaseFinishedAnnotation()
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
        presentSelection(on: display, owner: .recording, purpose: .recording,
                         selected: selected, cancelled: cancelled)
    }

    func hideRecordingSelection() { _ = hideSelection(owner: .recording) }

    func showSelection(on display: CaptureDisplaySnapshot,
                       selected: @escaping @MainActor (CaptureSelection) -> Void,
                       cancelled: @escaping @MainActor () -> Void) {
        let collection = collectionCoordinator?.phase == .selecting
        let purpose: SelectionPurpose
        if collection, let collectionCoordinator {
            purpose = collectionCoordinator.replacementIndex.map { .replacement($0 + 1) }
                ?? .additional(collectionCoordinator.assets.count + 1)
        } else {
            purpose = .single
        }
        presentSelection(on: display, owner: collection ? .collection : .single, purpose: purpose,
                         selected: selected, cancelled: cancelled)
    }

    private func presentSelection(on display: CaptureDisplaySnapshot, owner: CaptureUIOwner,
                                  purpose: SelectionPurpose,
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
        // transient UI before it can be captured. The panel must not become key either: taking
        // key focus makes the captured window resign key (its caret, popovers and menus go away).
        // The mouse works on a nonactivating panel without key status; the selection keys are
        // delivered by SelectionKeyMonitor and the focused app keeps its key window.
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
        let view = RegionSelectionView(display: display, purpose: purpose, selected: selected, cancelled: cancelled)
        view.frame = NSRect(origin: .zero, size: display.frame.size)
        window.contentView = view
        selectionWindow = window
        let monitor = SelectionKeyMonitor()
        if monitor.start(onKey: { [weak view] keyCode, flags in view?.handleKey(keyCode: keyCode, flags: flags) }) {
            window.keyMonitor = monitor
            window.orderFrontRegardless()
        } else {
            // Without a way to receive Esc/Return/arrows the overlay must be key to stay operable.
            window.takesKeyFocus = true
            window.makeKeyAndOrderFront(nil)
        }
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
        window.keyMonitor?.stop()
        window.keyMonitor = nil
        window.orderOut(nil)
        let hidden = !window.isVisible
        if hidden {
            // The capture request may still own the panel. Detach the selection and its callbacks now.
            window.contentView = nil
            selectionWindow = nil
            selectionOwner = nil
        }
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
    /// Only the fallback path (selection keys could not be registered) takes key focus.
    var takesKeyFocus = false
    var keyMonitor: SelectionKeyMonitor?
    override var canBecomeKey: Bool { takesKeyFocus }
    override var canBecomeMain: Bool { false }
}

/// Receives the selection keys (Esc, Return/Enter, arrows with Shift/Option) as temporary global
/// hot keys, so the overlay never has to become the key window. Needs no Accessibility or Input
/// Monitoring access. Registered only while a selection is on screen; other keys keep going to the
/// app in front.
@MainActor
final class SelectionKeyMonitor {
    typealias Handler = @MainActor (_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> Void

    nonisolated private static let signature: OSType = 0x4F435345 // OCSE
    private var references: [EventHotKeyRef] = []
    private var keys: [UInt32: (keyCode: UInt16, flags: NSEvent.ModifierFlags)] = [:]
    private var handlerRef: EventHandlerRef?
    private var onKey: Handler?

    /// Returns false, leaving nothing registered, when any key could not be registered.
    func start(onKey: @escaping Handler) -> Bool {
        stop()
        self.onKey = onKey
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard InstallEventHandler(GetApplicationEventTarget(), Self.eventHandler, 1, &eventType, context, &handlerRef) == noErr,
              handlerRef != nil else { stop(); return false }
        let arrows = [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow]
        let modifierSets: [(carbon: Int, flags: NSEvent.ModifierFlags)] = [
            (0, []), (shiftKey, .shift), (optionKey, .option), (shiftKey | optionKey, [.shift, .option])
        ]
        var chords: [(code: Int, carbon: Int, flags: NSEvent.ModifierFlags)] = [
            (kVK_Escape, 0, []), (kVK_Return, 0, []), (kVK_ANSI_KeypadEnter, 0, [])
        ]
        for arrow in arrows { for set in modifierSets { chords.append((arrow, set.carbon, set.flags)) } }
        for (index, chord) in chords.enumerated() {
            let identifier = UInt32(index + 1)
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(chord.code), UInt32(chord.carbon),
                                             EventHotKeyID(signature: Self.signature, id: identifier),
                                             GetApplicationEventTarget(), 0, &reference)
            guard status == noErr, let reference else { stop(); return false }
            references.append(reference)
            keys[identifier] = (UInt16(chord.code), chord.flags)
        }
        return true
    }

    func stop() {
        references.forEach { UnregisterEventHotKey($0) }
        references.removeAll()
        keys.removeAll()
        if let handlerRef { RemoveEventHandler(handlerRef) }
        handlerRef = nil
        onKey = nil
    }

    private func didPress(_ identifier: UInt32) {
        guard let key = keys[identifier] else { return }
        onKey?(key.keyCode, key.flags)
    }

    nonisolated private static let eventHandler: EventHandlerUPP = { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var identifier = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                      EventParamType(typeEventHotKeyID), nil,
                                      MemoryLayout<EventHotKeyID>.size, nil, &identifier)
        guard status == noErr, identifier.signature == signature else { return OSStatus(eventNotHandledErr) }
        let monitor = Unmanaged<SelectionKeyMonitor>.fromOpaque(context).takeUnretainedValue()
        MainActor.assumeIsolated { monitor.didPress(identifier.id) }
        return noErr
    }
}

enum SelectionHintLayout {
    /// Try the usual corner first, then other edges. Never obscure the size label.
    static func position(size: CGSize, in bounds: CGRect, selection: CGRect,
                         dimensions: CGRect, allowOverlap: Bool) -> CGPoint? {
        let right = bounds.maxX - size.width - 12
        let top = bounds.maxY - size.height - 24
        let left = min(24, max(12, selection.minX - size.width - 8))
        let origins = [CGPoint(x: left, y: top), CGPoint(x: left, y: 12),
                       CGPoint(x: right, y: top), CGPoint(x: right, y: 12)]
        let available = origins.filter {
            let frame = CGRect(origin: $0, size: size)
            return bounds.contains(frame) && (dimensions.isEmpty || !frame.intersects(dimensions))
        }
        if let clear = available.first(where: {
            !CGRect(origin: $0, size: size).intersects(selection.insetBy(dx: -4, dy: -4))
        }) { return clear }
        return allowOverlap ? available.first : nil
    }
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
    private let purpose: SelectionPurpose
    private var confirmed = false
    override var acceptsFirstResponder: Bool { true }
    /// The first click must start the drag even if the window was not key yet.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }

    init(display: CaptureDisplaySnapshot, purpose: SelectionPurpose,
         selected: @escaping @MainActor (CaptureSelection) -> Void,
         cancelled: @escaping @MainActor () -> Void) {
        self.display = display; self.selected = selected; self.cancelled = cancelled
        self.purpose = purpose
        hint = purpose.startHint
        super.init(frame: NSRect(origin: .zero, size: display.frame.size))
        setAccessibilityLabel("\(purpose.startHint)。\(purpose.keyboardHint)")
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
    override func mouseMoved(with event: NSEvent) {
        if NSCursor.current != .crosshair { NSCursor.crosshair.set() }
    }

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
            hint = "範囲が小さすぎます。画面内でドラッグし直すか、矢印で選択してください。Esc で取消"
            needsDisplay = true
        }
    }

    override func keyDown(with event: NSEvent) {
        handleKey(keyCode: event.keyCode, flags: event.modifierFlags)
    }

    /// Shared by key events (fallback key window) and SelectionKeyMonitor (normal, non-key overlay).
    func handleKey(keyCode: UInt16, flags modifierFlags: NSEvent.ModifierFlags) {
        guard !confirmed else { return }
        if keyCode == UInt16(kVK_Escape) { confirmed = true; cancelled(); return }
        if keyCode == UInt16(kVK_Return) || keyCode == UInt16(kVK_ANSI_KeypadEnter) {
            guard let selection, dragStart == nil else { return }
            confirmed = true; selected(selection); return
        }
        let direction: RegionArrowDirection?
        switch Int(keyCode) {
        case kVK_LeftArrow: direction = .left
        case kVK_RightArrow: direction = .right
        case kVK_UpArrow: direction = .up
        case kVK_DownArrow: direction = .down
        default: direction = nil
        }
        // Unhandled keys are swallowed (no system beep), and Command/Control + arrow is not ours.
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard let direction, dragStart == nil, !flags.contains(.command), !flags.contains(.control) else { return }
        do {
            selection = try RegionGeometry.adjusting(selection: selection, display: display, direction: direction,
                                                      resize: modifierFlags.contains(.shift),
                                                      accelerated: modifierFlags.contains(.option))
            dragPreview = nil
            hint = purpose.keyboardHint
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
        var dimensions = CGRect.zero
        if let rect {
            NSColor.white.setStroke()
            let path = NSBezierPath(rect: rect); path.lineWidth = 1 / display.scale; path.stroke()
            let width = Int((rect.width * display.scale).rounded())
            let height = Int((rect.height * display.scale).rounded())
            let point = NSPoint(x: min(max(rect.minX, 12), bounds.width - 200), y: rect.minY - 8)
            dimensions = drawLabel("\(width) × \(height) px", at: point, avoiding: rect)
        }
        let instruction = dragStart == nil ? hint : "離すと\(purpose.outcome)　·　Esc で取消"
        let origin = NSPoint(x: 24, y: bounds.height - 24)
        let label = drawLabel(instruction, at: origin, avoiding: rect, dimensions: dimensions)
        if label.isEmpty, let rect, dragStart == nil {
            // A shallow display may have space only beside the selection.
            let side = max(rect.minX, bounds.width - rect.maxX) - 20
            if side >= 150, !drawLabel(instruction, at: origin, avoiding: rect,
                                      dimensions: dimensions, maximumWidth: side).isEmpty { return }
            // Keep confirmation and escape discoverable even for a full-screen keyboard selection.
            drawLabel("Return で\(purpose.outcome)　·　Esc で取消", at: origin, avoiding: rect,
                      dimensions: dimensions, allowOverlap: true)
        }
    }

    private static let labelAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 3
        return [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: paragraph
        ]
    }()
    private static let bubbleFillColor = NSColor(calibratedRed: 0.13, green: 0.15, blue: 0.20, alpha: 0.96)
    private static let borderStandardColor = NSColor.white.withAlphaComponent(0.16)
    private static let borderHighContrastColor = NSColor.white.withAlphaComponent(0.6)
    private var cachedLabelKey: (value: String, textWidth: CGFloat)?
    private var cachedLabelText: NSAttributedString?
    private var cachedLabelSize: NSSize = .zero

    @discardableResult
    private func drawLabel(_ value: String, at point: NSPoint, avoiding selection: NSRect?,
                           dimensions: CGRect? = nil, maximumWidth: CGFloat = .greatestFiniteMagnitude,
                           allowOverlap: Bool = false) -> NSRect {
        var x = min(max(12, point.x), max(12, bounds.width - 40))
        let availableWidth = max(1, min(maximumWidth, bounds.width - x - 12))
        let textWidth = max(1, availableWidth - 28)
        let text: NSAttributedString
        let measuredSize: NSSize
        if let key = cachedLabelKey, key.value == value, key.textWidth == textWidth, let cached = cachedLabelText {
            text = cached
            measuredSize = cachedLabelSize
        } else {
            let attributed = NSAttributedString(string: value, attributes: Self.labelAttributes)
            let measured = attributed.boundingRect(with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                                                   options: [.usesLineFragmentOrigin, .usesFontLeading])
            text = attributed
            measuredSize = measured.size
            if dimensions != nil {
                cachedLabelKey = (value, textWidth)
                cachedLabelText = attributed
                cachedLabelSize = measured.size
            }
        }
        let width = min(availableWidth, ceil(measuredSize.width) + 28)
        let height = ceil(measuredSize.height) + 20
        var desiredY = point.y - height
        if let selection, let dimensions {
            guard let position = SelectionHintLayout.position(size: CGSize(width: width, height: height),
                    in: bounds, selection: selection, dimensions: dimensions,
                    allowOverlap: allowOverlap) else { return .zero }
            x = position.x
            desiredY = position.y
        } else if let selection, desiredY < 12 {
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
        Self.bubbleFillColor.setFill()
        bubble.fill()
        (NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? Self.borderHighContrastColor : Self.borderStandardColor).setStroke()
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
