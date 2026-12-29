import Accessibility
import AppKit
import Carbon
import SwiftUI

@MainActor
final class CaptureSettingsController: NSObject, NSWindowDelegate {
    static let shared = CaptureSettingsController()
    private var window: NSWindow?
    private(set) var captureGeneration = UUID()
    var captureWindow: NSWindow? {
        guard !NSApp.isHidden, let window, window.isVisible, !window.isMiniaturized,
              window.isOnActiveSpace else { return nil }
        return window
    }
    fileprivate var canAcceptKeySetting: Bool { !AppUpdateController.shared.isInstalling && NSApp.isActive && isRecordingWindow(window) }
    var hasPresentedSheet: Bool { window?.attachedSheet != nil }
    var blocksCapture: Bool {
        #if DEBUG
        if showingNotificationDiagnostics { return true }
        #endif
        return ProductHotKeyController.shared.settingsInteractionBlocked || window?.attachedSheet != nil
    }
    var isVisible: Bool {
        #if DEBUG
        if showingNotificationDiagnostics { return true }
        #endif
        return window?.isVisible == true
    }
    /// The app supplies collection/confirmation availability without coupling settings to its owner.
    var canShowAdditional: (@MainActor () -> Bool)?
    #if DEBUG
    private var attemptCount = 0
    private var postAttemptCount = 0
    private var lastAppActive = false
    private var lastWindowVisible = false
    private var lastWindowKey = false
    private var showingNotificationDiagnostics = false
    #endif

    fileprivate func isRecordingWindow(_ candidate: NSWindow?) -> Bool {
        guard let window, candidate === window else { return false }
        return window.isVisible && window.isKeyWindow
    }

    fileprivate func announceKeySettingResult(_ message: String) {
        #if DEBUG
        if attemptCount < Int.max { attemptCount += 1 }
        lastAppActive = NSApp.isActive
        lastWindowVisible = window?.isVisible == true
        lastWindowKey = window?.isKeyWindow == true
        #endif
        guard NSApp.isActive, isRecordingWindow(window) else { return }
        #if DEBUG
        if postAttemptCount < Int.max { postAttemptCount += 1 }
        #endif
        // Posting is an attempt, not evidence that VoiceOver consumed or spoke the result.
        AccessibilityNotification.Announcement(message).post()
    }

    #if DEBUG
    var canShowNotificationDiagnostics: Bool {
        guard !M2FailureLab.isEnabled, !M3FailureLab.isEnabled,
              !M0LabController.shared.busy, !showingNotificationDiagnostics,
              !CaptureWorkerSlot.shared.isOccupied else { return false }
        let capture = SingleCaptureCoordinator.shared
        let collection = CollectionCaptureCoordinator.shared
        let interface = NativeCaptureInterface.shared
        return !capture.isWorking && [.idle, .failure].contains(capture.phase)
            && !collection.isWorking && [.idle, .ready].contains(collection.phase)
            && !interface.hasDiscardConfirmation && !interface.collectionPresentationBlocksEntry
            && window?.attachedSheet == nil && canShowAdditional?() != false
    }

    func showNotificationDiagnostics() {
        guard canShowNotificationDiagnostics else { return }
        let keys = ProductHotKeyController.shared
        finishEditing()
        showingNotificationDiagnostics = true
        keys.settingsInteractionBlocked = true
        defer {
            showingNotificationDiagnostics = false
            keys.settingsInteractionBlocked = false
            NativeCaptureInterface.shared.collectionCoordinator?.objectWillChange.send()
        }
        let alert = NSAlert()
        alert.messageText = "設定結果の通知診断"
        alert.informativeText = "attemptCount: \(attemptCount)\npostAttemptCount: \(postAttemptCount)\nlastAppActive: \(lastAppActive)\nlastWindowVisible: \(lastWindowVisible)\nlastWindowKey: \(lastWindowKey)"
        alert.addButton(withTitle: "閉じる")
        alert.runModal()
    }
    #endif

    func show() {
        guard !AppUpdateController.shared.isInstalling else { return }
        #if DEBUG
        if M2FailureLab.isEnabled || M3FailureLab.isEnabled || showingNotificationDiagnostics { return }
        #endif
        let capture = SingleCaptureCoordinator.shared
        guard !capture.isWorking, capture.phase != .selecting,
              !NativeCaptureInterface.shared.hasDiscardConfirmation,
              canShowAdditional?() != false else { return }
        finishEditing()
        captureGeneration = UUID()
        if window == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 440),
                                 styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = "OneClip — 設定"
            panel.isRestorable = false
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.center()
            window = panel
        }
        window?.contentView = NSHostingView(rootView: CaptureSettingsView(keys: .shared))
        if let content = window?.contentView { window?.setContentSize(content.fittingSize) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hide() {
        captureGeneration = UUID()
        finishEditing()
        window?.orderOut(nil)
    }

    func windowWillClose(_ notification: Notification) {
        captureGeneration = UUID()
        finishEditing()
    }

    func windowDidResignKey(_ notification: Notification) {
        finishEditing()
    }

    func windowDidMove(_ notification: Notification) { captureGeneration = UUID() }
    func windowDidResize(_ notification: Notification) { captureGeneration = UUID() }

    private func finishEditing() {
        let keys = ProductHotKeyController.shared
        keys.discardQueuedPresses()
        keys.settingsInteractionBlocked = false
        NativeCaptureInterface.shared.collectionCoordinator?.objectWillChange.send()
    }
}

private extension CaptureHotKeyRole {
    var symbolName: String {
        switch self {
        case .single: "viewfinder"
        case .collection: "square.stack"
        case .recording: "record.circle"
        }
    }
    var tone: OneClipTone {
        switch self {
        case .single: .single
        case .collection: .collection
        case .recording: .neutral
        }
    }
}

private struct CaptureSettingsView: View {
    @ObservedObject private var updates = AppUpdateController.shared
    @ObservedObject var keys: ProductHotKeyController
    @ObservedObject private var preferences = CapturePreferences.shared
    @State private var role: CaptureHotKeyRole = .single
    @State private var candidate: HotKeyChord?
    @State private var recording = false
    @State private var inputMessage = ""
    @State private var showsHelp = false
    @State private var shortcuts = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: YohakuDimens.sectionGap) {
                    HStack(spacing: 16) {
                        Picker("設定の種類", selection: $shortcuts) {
                            Label("ショートカット", systemImage: "keyboard").tag(true)
                            #if APP_STORE
                            Label("小窓と保存", systemImage: "slider.horizontal.3").tag(false)
                            #else
                            Label("小窓・保存・更新", systemImage: "slider.horizontal.3").tag(false)
                            #endif
                        }
                        .labelsHidden().pickerStyle(.segmented).disabled(editingShortcut)
                        Button("使い方…", systemImage: "questionmark.circle") {
                            NativeCaptureInterface.shared.showUsageGuide()
                        }
                        .buttonStyle(.borderless).disabled(editingShortcut)
                    }
                    if shortcuts {
                        if keys.hasPendingCleanup { cleanupNotice }
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(visibleRoles) { keyRole in
                                shortcutRow(for: keyRole).oneClipRow()
                            }
                            if !missingRecommendations.isEmpty && !editingShortcut { recommendedKeys }
                            if keys.settingsInteractionBlocked {
                                Text("キーの設定を決定するか取り消すと、撮影できるようになります。")
                                    .font(.callout).foregroundStyle(OneClipSecondary())
                            }
                            shortcutHelp.padding(.horizontal, 4)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 16) {
                            resultPopupSection.oneClipRow().disabled(editingShortcut)
                            if UnreleasedFeatures.isVisible {
                                postDestinations.oneClipRow().disabled(editingShortcut)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Label("保存先", systemImage: "internaldrive").font(.title3.bold())
                                    Spacer()
                                    Button("保存フォルダを開く", systemImage: "folder") {
                                        CaptureResultController.shared.openFolder()
                                    }
                                    .disabled(editingShortcut)
                                }
                                Text("画像はこのMacに自動保存され、自動では消えません。")
                                    .font(.callout).foregroundStyle(OneClipSecondary())
                                    .fixedSize(horizontal: false, vertical: true)
                                CaptureDataNotice(isActionDisabled: editingShortcut, showsFolderButton: false)
                            }
                            .oneClipRow()
                        }
                        #if !APP_STORE
                        AppUpdateSettingsSection()
                        #endif
                    }
                }
                .padding(.horizontal, YohakuDimens.screenX)
                .padding(.vertical, YohakuDimens.sectionGap).frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: recording) { _, isRecording in
                if isRecording { scroll.scrollTo(role, anchor: .top) }
            }
        }
        .frame(width: 540, height: min(510, (NSScreen.main?.visibleFrame.height ?? 800) - 120))
        .oneClipGround()
        .disabled(updates.isInstalling)
        .onChange(of: keys.settingsInteractionBlocked) { _, blocked in
            if !blocked && (recording || candidate != nil) {
                resetInput(for: role)
                inputMessage = "キーの入力を取り消しました。今の設定は変わっていません。"
            }
        }
    }

    private var editingShortcut: Bool {
        recording || candidate != nil || keys.settingsInteractionBlocked
    }

    private var cleanupNotice: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("すべてのキーを止めています", systemImage: "exclamationmark.triangle")
                .font(.callout.weight(.semibold))
            Button("キーの解除をもう一度試す") {
                resetInput(for: role)
                let succeeded = keys.retryCleanup()
                report(succeeded ? "キーを解除しました。" : keys.statusText(for: role))
            }.disabled(recording)
            ForEach(CaptureHotKeyRole.allCases) { keyRole in
                if let detail = keys.statusDetail(for: keyRole),
                   keyRole == .single || detail != keys.statusDetail(for: .single) {
                    Text(detail).font(.callout).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .leading) {
            Capsule().fill(OneClipTone.warning.color(for: scheme)).frame(width: YohakuDimens.barWidth)
        }
    }

    private var shortcutHelp: some View {
        DisclosureGroup("キーの決め方", isExpanded: $showsHelp) {
            VStack(alignment: .leading, spacing: 10) {
                Text("⌃ Control・⌥ Option・⌘ Commandのどれかと、文字や数字を組み合わせます。「範囲をコピー」と「集めてコピー」には、別々のキーを設定します。")
                Text("ほかのアプリと同じキーだと、反応しないことがあります。その時は別の組み合わせを試してください。重なりをすべて自動で見つけることはできません。")
                Text("キーは、キーボード上の位置で記録します。")
            }
            .font(.callout).foregroundStyle(OneClipSecondary()).lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        }
        .font(.callout)
    }

    private var postDestinations: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("撮影後の投稿先").font(.callout.weight(.semibold))
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                ForEach(SocialPostDestination.allCases) { destination in
                    Toggle(destination.title, isOn: Binding(
                        get: { preferences.postDestinations.contains(destination) },
                        set: { preferences.setPostDestination(destination, enabled: $0) }))
                }
            }
            Text("選んだ投稿先を、撮影後の小窓とメニューに表示します。画像をコピーして投稿画面をブラウザで開くので、⌘Vで貼り付けて投稿してください。投稿欄が出ない場合は、開いたページで投稿の作成を選んでください。OneClipは画像を送信しません。")
                .font(.callout).foregroundStyle(OneClipSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var recommendedKeys: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("おすすめのキーを設定する", systemImage: "keyboard") {
                resetInput(for: role)
                let message = keys.applyRecommendedChords().message
                report(message)
            }
            .disabled(editingShortcut || keys.hasPendingCleanup)
            .accessibilityValue(Text(recommendationText(spoken: true)))
            .padding(.top, 4)
            Text(recommendationText(spoken: false))
                .accessibilityHidden(true)
                .font(.caption).foregroundStyle(OneClipSecondary()).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 4)
    }

    private var visibleRoles: [CaptureHotKeyRole] {
        CaptureHotKeyRole.allCases.filter { $0 != .recording || UnreleasedFeatures.isVisible }
    }

    private var missingRecommendations: [CaptureHotKeyRole] {
        visibleRoles.filter { $0.recommendedChord != nil && keys.desiredChord(for: $0) == nil }
    }

    private func recommendationText(spoken: Bool) -> String {
        missingRecommendations.compactMap { role in
            role.recommendedChord.map { chord in
                "\(role.title) \(spoken ? chord.displayName : chord.keycapLabels.joined())"
            }
        }.joined(separator: "　")
    }

    private var resultPopupSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("撮影後の小窓", systemImage: "macwindow").font(.title3.bold())
                Spacer()
                Picker("閉じるまでの時間", selection: Binding(
                    get: { preferences.resultPopupDuration },
                    set: { preferences.resultPopupDuration = $0 })) {
                    ForEach(ResultPopupDuration.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityLabel("撮影後の小窓を閉じるまでの時間")
                .pickerStyle(.menu).fixedSize()
            }
            Text("ポインタを重ねている間は閉じません。")
                .font(.callout).foregroundStyle(OneClipSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func shortcutTitle(for keyRole: CaptureHotKeyRole) -> some View {
        HStack(spacing: 8) {
            Circle().fill(keyRole.tone.color(for: scheme))
                .frame(width: YohakuDimens.dot, height: YohakuDimens.dot).accessibilityHidden(true)
            Image(systemName: keyRole.symbolName)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(scheme.yohaku.ink)
                .frame(width: 20).accessibilityHidden(true)
            Text(keyRole.title).font(.headline)
        }
    }

    @ViewBuilder
    private func shortcutStatus(for keyRole: CaptureHotKeyRole) -> some View {
        if keys.hasPendingCleanup {
            Label("停止中", systemImage: "pause.circle").foregroundStyle(OneClipSecondary())
        } else if let chord = keys.activeChord(for: keyRole) {
            ShortcutKeycaps(chord: chord)
        } else {
            Text(keys.desiredChord(for: keyRole) == nil ? "未設定" : "使えない状態")
                .font(.callout).foregroundStyle(OneClipSecondary())
        }
    }

    private func shortcutActions(for keyRole: CaptureHotKeyRole) -> some View {
        HStack(spacing: 12) {
            if keys.desiredChord(for: keyRole) != nil || keys.activeChord(for: keyRole) != nil {
                Button("解除") {
                    resetInput(for: keyRole)
                    let succeeded = keys.setChord(nil, for: keyRole)
                    report(succeeded ? "キーを解除しました。メニューから撮れます。" : keys.statusText(for: keyRole))
                }
                .buttonStyle(.borderless).foregroundStyle(OneClipSecondary())
                .opacity(recording ? 0.45 : 1)
                .accessibilityLabel("\(keyRole.title)のキーを解除")
                .disabled(editingShortcut)
            }
            Button(keys.desiredChord(for: keyRole) == nil ? "設定…" : "変更…") {
                resetInput(for: keyRole)
                keys.settingsInteractionBlocked = true
                recording = true
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .accessibilityLabel("\(keyRole.title)のキーを\(keys.desiredChord(for: keyRole) == nil ? "設定" : "変更")")
            .disabled(editingShortcut || keys.hasPendingCleanup)
        }
    }

    private func shortcutRow(for keyRole: CaptureHotKeyRole) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    shortcutTitle(for: keyRole)
                    Spacer(minLength: 0)
                    shortcutStatus(for: keyRole)
                    shortcutActions(for: keyRole)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        shortcutTitle(for: keyRole)
                        Spacer()
                        shortcutActions(for: keyRole)
                    }
                    shortcutStatus(for: keyRole)
                }
            }
            if let saved = keys.desiredChord(for: keyRole),
               saved != keys.activeChord(for: keyRole), !keys.hasPendingCleanup {
                VStack(alignment: .leading, spacing: 8) {
                    Text("保存したキーは、まだ使えない状態です").font(.callout)
                    ShortcutKeycaps(chord: saved)
                    Button("このキーをもう一度登録") {
                        resetInput(for: keyRole)
                        let succeeded = keys.setChord(saved, for: keyRole)
                        report(succeeded ? "キーを登録しました。" : keys.statusText(for: keyRole))
                    }.disabled(editingShortcut)
                }
            }
            if keyRole == role {
                if recording {
                    VStack(alignment: .leading, spacing: 10) {
                        Divider()
                        Text("⌃・⌥・⌘のどれかと、文字や数字を押してください。")
                            .font(.callout).foregroundStyle(OneClipSecondary())
                        ShortcutRecorder(keys: keys, recording: $recording, candidate: $candidate, message: $inputMessage)
                            .frame(height: 42)
                        Button("入力を取り消す") { resetInput(for: keyRole) }
                    }
                } else if let candidate {
                    VStack(alignment: .leading, spacing: 10) {
                        Divider()
                        Text("新しいキー").font(.callout).foregroundStyle(OneClipSecondary())
                        ShortcutKeycaps(chord: candidate)
                        HStack {
                            Button("このキーに決める") {
                                guard keys.settingsInteractionBlocked, CaptureSettingsController.shared.canAcceptKeySetting else {
                                    resetInput(for: role)
                                    return
                                }
                                let succeeded = keys.setChord(candidate, for: role)
                                if succeeded { resetInput(for: role) }
                                report(succeeded ? "設定しました。このまま撮影できます。" : keys.statusText(for: role))
                            }.buttonStyle(OneClipPrimary())
                            Button("取り消す") { resetInput(for: keyRole) }
                        }
                    }
                }
                if !inputMessage.isEmpty {
                    Text(inputMessage).font(.callout).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let detail = keys.statusDetail(for: keyRole), !keys.hasPendingCleanup,
               keyRole != role || inputMessage.isEmpty {
                Text(detail).font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }
        .id(keyRole)
    }

    private func resetInput(for newRole: CaptureHotKeyRole) {
        keys.cancelShortcutRecording()
        keys.settingsInteractionBlocked = false
        recording = false
        candidate = nil
        inputMessage = ""
        role = newRole
    }

    private func report(_ message: String) {
        inputMessage = message
        CaptureSettingsController.shared.announceKeySettingResult(message)
    }
}

private struct ShortcutKeycaps: View {
    let chord: HotKeyChord
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { caps }.fixedSize()
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    ForEach(Array(chord.keycapLabels.dropLast().enumerated()), id: \.offset) { _, label in
                        cap(label)
                    }
                }
                cap(chord.keycapLabels.last ?? "")
            }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(chord.displayName)
        .help(chord.displayName)
    }

    private var caps: some View {
        ForEach(Array(chord.keycapLabels.enumerated()), id: \.offset) { _, label in cap(label) }
    }

    private func cap(_ label: String) -> some View {
        Text(label).font(.system(.body, design: .rounded).weight(.medium))
            .padding(.horizontal, 8).frame(minWidth: 28, minHeight: 28)
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(colorScheme.yohaku.chip)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(contrast == .increased ? colorScheme.yohaku.controlBorder : Color.clear)
            }
    }
}

/// A local first responder. No event tap, arbitrary-key observer or Accessibility access.
private struct ShortcutRecorder: NSViewRepresentable {
    let keys: ProductHotKeyController
    @Binding var recording: Bool
    @Binding var candidate: HotKeyChord?
    @Binding var message: String

    func makeNSView(context: Context) -> ShortcutRecorderView { ShortcutRecorderView() }
    func updateNSView(_ view: ShortcutRecorderView, context: Context) {
        view.label = recording ? "組合せを押してください（Escで取消）" : candidate?.displayName ?? "新しいキーはまだ選んでいません"
        view.onCancel = {
            keys.settingsInteractionBlocked = false
            recording = false
            message = "キー入力を取り消しました。現在の設定は変えていません。"
        }
        view.onCandidate = { chord in
            if let reason = chord.validationMessage { message = reason; return }
            candidate = chord
            recording = false
            message = "候補です。「このキーに決める」で登録します。"
        }
        view.needsDisplay = true
        view.setRecording(recording, keys: keys)
        if recording {
            let generation = view.focusGeneration
            DispatchQueue.main.async { [weak view] in
                guard let view, view.recording, view.focusGeneration == generation,
                      NSApp.isActive, CaptureSettingsController.shared.isRecordingWindow(view.window) else { return }
                view.window?.makeFirstResponder(view)
                view.armIfNeeded()
            }
        }
    }

    static func dismantleNSView(_ view: ShortcutRecorderView, coordinator: ()) {
        view.tearDown()
    }
}

private final class ShortcutRecorderView: NSView {
    private(set) var recording = false
    private(set) var focusGeneration = UUID()
    private weak var keys: ProductHotKeyController?
    private var recordingIdentifier: UUID?
    var label = ""
    var onCandidate: ((HotKeyChord) -> Void)?
    var onCancel: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }

    func setRecording(_ value: Bool, keys: ProductHotKeyController) {
        self.keys = keys
        if !value { cancelRecording(notify: false); return }
        if !recording { focusGeneration = UUID(); recording = true }
        armIfNeeded()
    }

    private var canRecord: Bool {
        recording && NSApp.isActive && CaptureSettingsController.shared.isRecordingWindow(window)
            && window?.firstResponder === self
    }

    func armIfNeeded() {
        guard recordingIdentifier == nil, canRecord else { return }
        let generation = focusGeneration
        recordingIdentifier = keys?.beginShortcutRecording(allowed: { [weak self] in
            guard let self else { return false }
            return self.focusGeneration == generation && self.canRecord
        }, candidate: { [weak self] chord in
            guard let self, self.focusGeneration == generation, self.canRecord else { return }
            // Do this before SwiftUI's asynchronous update, so local/Carbon duplicates cannot win.
            self.recordingIdentifier = nil
            self.recording = false
            self.focusGeneration = UUID()
            self.onCandidate?(chord)
        })
    }

    private func cancelRecording(notify: Bool) {
        if let recordingIdentifier { keys?.cancelShortcutRecording(recordingIdentifier) }
        recordingIdentifier = nil
        let wasRecording = recording
        recording = false
        focusGeneration = UUID()
        if notify && wasRecording { onCancel?() }
    }

    func tearDown() {
        cancelRecording(notify: false)
        NotificationCenter.default.removeObserver(self)
        keys = nil
        onCandidate = nil
        onCancel = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self)
        if let window {
            center.addObserver(self, selector: #selector(contextLost), name: NSWindow.didResignKeyNotification, object: window)
            center.addObserver(self, selector: #selector(contextLost), name: NSWindow.willCloseNotification, object: window)
            center.addObserver(self, selector: #selector(contextLost), name: NSApplication.didResignActiveNotification, object: NSApp)
        } else {
            cancelRecording(notify: true)
        }
    }

    @objc private func contextLost(_ notification: Notification) { cancelRecording(notify: true) }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { armIfNeeded() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { cancelRecording(notify: true) }
        return accepted
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard canRecord else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard canRecord else { super.keyDown(with: event); return }
        guard !event.isARepeat else { return }
        if event.keyCode == UInt16(kVK_Escape) { cancelRecording(notify: true); return }
        if event.keyCode == UInt16(kVK_Tab) { cancelRecording(notify: true); super.keyDown(with: event); return }
        var modifiers: UInt32 = 0
        if event.modifierFlags.contains(.control) { modifiers |= UInt32(controlKey) }
        if event.modifierFlags.contains(.option) { modifiers |= UInt32(optionKey) }
        if event.modifierFlags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if event.modifierFlags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        let chord = HotKeyChord(keyCode: UInt32(event.keyCode), modifiers: modifiers & HotKeyChord.supportedModifiers)
        if chord.validationMessage != nil { onCandidate?(chord); return }
        guard let recordingIdentifier else { return }
        keys?.submitShortcutCandidate(chord, occurredAt: event.timestamp, recording: recordingIdentifier)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor.labelColor]
        (label as NSString).draw(at: NSPoint(x: 12, y: 12), withAttributes: attributes)
        setAccessibilityLabel(label)
        setAccessibilityRole(.textField)
    }
}
