import Accessibility
import AppKit
import SwiftUI

@MainActor
extension NativeCaptureInterface {
    func showCollectionPermission() {
        permissionOwner = .collection
        guard let collectionCoordinator else { return }
        if permissionWindow == nil {
            permissionWindow = makeWindow(title: "OneClip — 画面収録の許可", size: NSSize(width: 500, height: 440))
        }
        permissionWindow?.contentView = NSHostingView(rootView: CollectionPermissionView(coordinator: collectionCoordinator,
            contentSizeChanged: { [weak self] in self?.refitPermissionContent(owner: .collection) }))
        show(permissionWindow)
    }

    func showPermission() {
        permissionOwner = .single
        guard let coordinator else { return }
        if permissionWindow == nil {
            permissionWindow = makeWindow(title: "OneClip — 画面収録の許可", size: NSSize(width: 500, height: 440))
        }
        permissionWindow?.contentView = NSHostingView(rootView: CapturePermissionView(coordinator: coordinator,
            contentSizeChanged: { [weak self] in self?.refitPermissionContent(owner: .single) }))
        show(permissionWindow)
    }

    /// 録画用の許可画面。表示と文言の構成は単発・まとめ撮りと共通で、主語だけを録画に変える。
    func showRecordingPermission() {
        permissionOwner = .recording
        guard let recordingCoordinator else { return }
        if permissionWindow == nil {
            permissionWindow = makeWindow(title: "OneClip — 画面収録の許可", size: NSSize(width: 500, height: 440))
        }
        permissionWindow?.contentView = NSHostingView(rootView: RecordingPermissionView(coordinator: recordingCoordinator,
            contentSizeChanged: { [weak self] in self?.refitPermissionContent(owner: .recording) }))
        show(permissionWindow)
    }

    func hideRecordingPermission() { hidePermission(owner: .recording) }

    /// 許可画面が他のウィンドウの後ろに隠れた時、前面へ戻す。
    func focusPermission(owner: CaptureUIOwner) {
        guard permissionOwner == owner, let window = permissionWindow else { return }
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func refitPermissionContent(owner: CaptureUIOwner) {
        // Never activate over System Settings when a status changes.
        refitContent { $0.permissionOwner == owner ? $0.permissionWindow : nil }
    }

    func hidePermission() { hidePermission(owner: .single) }
    func hideCollectionPermission() { hidePermission(owner: .collection) }
    func hidePermission(owner: CaptureUIOwner) {
        guard permissionOwner == owner else { return }
        permissionOwner = nil
        permissionWindow?.orderOut(nil)
        restorePermissionFrame()
    }

    func restorePermissionFrame() {
        permissionWindow?.level = .normal
        permissionWindow?.collectionBehavior.remove(.moveToActiveSpace)
        guard let frame = permissionFrameBeforePrompt else { return }
        permissionFrameBeforePrompt = nil
        permissionWindow?.setFrame(frame, display: false)
    }

    /// 設定の途中で開き直された時は、前回の続きを出す。出した場合は true。
    func resumePermissionSetupIfNeeded() -> Bool {
        guard let purpose = CapturePreferences.shared.pendingPermissionSetup else { return false }
        switch purpose {
        case .single: coordinator?.resumePermissionSetup()
        case .collection: collectionCoordinator?.resumePermissionSetup()
        case .recording: recordingCoordinator?.resumePermissionSetup()
        }
        return permissionOwner != nil
    }

    /// 許可は、開き直すまでアプリに伝わらないことがある。新しいOneClipを開いてから、今のものを終える。
    /// 保存していない画像などがあって終了を断る場合は、二重に開かず `failed` で知らせる。
    func relaunchForPermission(failed: @escaping @MainActor () -> Void) {
        let annotation = CaptureAnnotationController.shared
        let clipEditor = ClipEditorController.shared
        guard !CaptureResultController.shared.hasAnyUnsaved, !CaptureResultController.shared.isSaving,
              !annotation.isWorking, !annotation.isDirty, !annotation.hasDraftChanges,
              !clipEditor.isExporting, !clipEditor.isDirty,
              coordinator?.hasRetainedImage != true, collectionCoordinator?.hasRetainedImages != true else {
            failed()
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { application, error in
            let opened = application != nil && error == nil
            Task { @MainActor in
                if opened { NSApp.terminate(nil) } else { failed() }
            }
        }
    }
}

struct CapturePermissionView: View {
    @ObservedObject var coordinator: SingleCaptureCoordinator
    let contentSizeChanged: () -> Void
    var body: some View {
        CapturePermissionContent(status: coordinator.permissionStatus,
                                 tone: .single, simulated: simulated, purpose: .single,
                                 requested: { coordinator.requestPermission() },
                                 selected: { coordinator.retryPermission() },
                                 cancelled: { coordinator.cancel() }, contentSizeChanged: contentSizeChanged,
                                 checked: { coordinator.refreshPermissionStatus(); return coordinator.permissionStatus })
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                coordinator.refreshPermissionStatus()
            }
    }
    private var simulated: Bool {
        #if DEBUG
        M2FailureLab.isEnabled || M3FailureLab.isEnabled
        #else
        false
        #endif
    }
}

struct CollectionPermissionView: View {
    @ObservedObject var coordinator: CollectionCaptureCoordinator
    let contentSizeChanged: () -> Void
    var body: some View {
        CapturePermissionContent(status: coordinator.permissionStatus,
                                 tone: .collection, simulated: simulated, purpose: .collection,
                                 requested: { coordinator.requestPermission() },
                                 selected: { coordinator.retryPermission() },
                                 cancelled: { coordinator.cancelOperation() }, contentSizeChanged: contentSizeChanged,
                                 checked: { coordinator.refreshPermissionStatus(); return coordinator.permissionStatus })
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                coordinator.refreshPermissionStatus()
            }
    }
    private var simulated: Bool {
        #if DEBUG
        M3FailureLab.isEnabled
        #else
        false
        #endif
    }
}

struct RecordingPermissionView: View {
    @ObservedObject var coordinator: RecordingCoordinator
    let contentSizeChanged: () -> Void
    var body: some View {
        CapturePermissionContent(status: coordinator.permissionStatus,
                                 tone: .neutral, simulated: simulated, purpose: .recording,
                                 requested: { coordinator.requestPermission() },
                                 selected: { coordinator.retryPermission() },
                                 cancelled: { coordinator.cancel() }, contentSizeChanged: contentSizeChanged,
                                 checked: { coordinator.refreshPermissionStatus(explicit: true); return coordinator.permissionStatus })
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                coordinator.refreshPermissionStatus()
            }
    }
    private var simulated: Bool {
        #if DEBUG
        M7RecordingPermissionLab.isEnabled
        #else
        false
        #endif
    }
}

/// 許可画面の用途。保存の説明と、許可後の動作をモードごとに示す。
enum CapturePermissionPurpose: String {
    case single, collection, recording

    var subtitle: String {
        switch self {
        case .single: return "範囲をコピー"
        case .collection: return "集めてコピー"
        case .recording: return "範囲を録画"
        }
    }

    var storageNote: String {
        self == .recording ? "動画はこのMacにのみ保存"
            : "画像はこのMacにのみ保存"
    }

    var reason: String {
        self == .recording
            ? "選んだ範囲を録画するために必要です。許可だけでは始まりません。"
            : "スクリーンショットに必要な許可です。動画は撮りません。"
    }

    var nextAction: String {
        switch self {
        case .single: return "ドラッグで囲んで指を離すと、画像をコピーして保存します。"
        case .collection: return "ドラッグで囲むと1枚追加されます。最後にパネルの「コピー」を押してください。"
        case .recording: return "範囲を決めると、3秒後に音声なしで録画が始まります。"
        }
    }
}

/// Opening System Settings never counts as a grant. Only a successful preflight
/// offers selection, and the coordinator checks permission again on that click.
enum CapturePermissionStep: Equatable {
    case request, settings, verify, ready

    init(status: CapturePermissionStatus, openedSettings: Bool, verificationFailed: Bool = false) {
        if verificationFailed && status != .granted {
            self = .settings
            return
        }
        switch status {
        case .granted: self = .ready
        case .notChecked, .notConfirmed: self = openedSettings ? .verify : .request
        case .requestUnconfirmed, .noLongerAvailable: self = openedSettings ? .verify : .settings
        }
    }

    var actionTitle: String {
        switch self {
        case .request: return "許可の画面を表示"
        case .settings: return "画面収録の設定を開く"
        case .verify: return "OneClip を開き直す"
        case .ready: return "範囲を選ぶ"
        }
    }
}

/// Keep the centre of the display clear for the system-owned prompt.
struct PermissionPromptGuide: View {
    let tone: OneClipTone
    let fallback: () -> Void
    static let instruction = "Macの確認画面で「許可」を押してください"

    static func frame(size: CGSize, visible: CGRect) -> CGRect {
        let width = min(size.width, visible.width)
        let height = min(size.height, visible.height)
        return CGRect(x: visible.minX + min(16, visible.width - width),
                      y: visible.minY + min(16, visible.height - height),
                      width: width, height: height)
    }

    var body: some View {
        HStack(spacing: 12) {
            ActionGlyph(symbol: "hand.tap", tone: tone)
            VStack(alignment: .leading, spacing: 8) {
                Text(Self.instruction).font(.headline).fixedSize(horizontal: false, vertical: true)
                Button("操作を終えた・画面が出ないとき", action: fallback)
                    .buttonStyle(.link).font(.callout)
            }
        }
        .padding(16).frame(width: 390, alignment: .leading).oneClipGround()
    }
}

/// Export a concrete file on the drag pasteboard, without a file promise or a move operation.
private struct PermissionAppIcon: NSViewRepresentable {
    let url: URL
    let rejected: () -> Void

    func makeNSView(context: Context) -> AppDragView { AppDragView() }

    func updateNSView(_ view: AppDragView, context: Context) {
        view.appURL = url
        view.image = NSWorkspace.shared.icon(forFile: url.path)
        view.imageScaling = .scaleProportionallyUpOrDown
        view.rejected = rejected
        view.setAccessibilityLabel("OneClip を「＋」で開いた画面へドラッグ")
    }

    final class AppDragView: NSImageView, NSDraggingSource {
        var appURL: URL?
        var rejected: (() -> Void)?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            // Keep the first drag available even while System Settings is active.
        }

        override func mouseDragged(with event: NSEvent) {
            guard let appURL, let image else { return }
            let item = NSDraggingItem(pasteboardWriter: PermissionSettingsGuide.dragItem(for: appURL))
            item.setDraggingFrame(bounds, contents: image)
            beginDraggingSession(with: [item], event: event, source: self)
        }

        func draggingSession(_ session: NSDraggingSession,
                             sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

        func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint,
                             operation: NSDragOperation) {
            if operation.isEmpty { rejected?() }
        }
    }
}

/// Use only the visible System Settings window geometry. No titles, screenshots or AX permission.
enum SettingsGuideLayout {
    static func frame(size: CGSize, beside target: CGRect, visible: CGRect) -> CGRect {
        let left = target.minX - 12 - size.width
        let right = target.maxX + 12
        let fitsLeft = left >= visible.minX
        let fitsRight = right + size.width <= visible.maxX
        // If neither side fits, cover the sidebar rather than the list and its add button.
        let x = fitsLeft ? left : fitsRight ? right : visible.minX + 8
        let y = max(visible.minY, min(target.midY - size.height / 2, visible.maxY - size.height))
        return CGRect(origin: CGPoint(x: x, y: y), size: size).integral
    }

    @MainActor static func settingsFrame() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.apple.systempreferences",
              let top = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return nil }
        for row in windows {
            guard row[kCGWindowOwnerPID as String] as? Int == Int(app.processIdentifier),
                  let layer = row[kCGWindowLayer as String] as? Int,
                  layer == NSWindow.Level.normal.rawValue || layer == NSWindow.Level.modalPanel.rawValue,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 400, rect.height >= 280 else { continue }
            return CGRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        return nil
    }
}

struct PermissionSettingsGuide: View {
    let failed: Bool
    let back: () -> Void
    let check: () -> Void
    let rejected: () -> Void
    let relaunch: () -> Void
    let toggleHelp: () -> Void
    var pointsLeft = false
    var appURL: URL = Bundle.main.bundleURL
    @Environment(\.colorScheme) private var scheme

    static func dragItem(for url: URL) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString(url.path, forType: .string)
        return item
    }

    var body: some View {
        VStack(spacing: 14) {
            Label("一覧にあれば OneClip をオン", systemImage: "switch.2")
                .font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10) {
                Text("一覧にないとき").font(.callout).foregroundStyle(OneClipSecondary())
                Label("画面収録の一覧の下で「＋」を押す", systemImage: "1.circle.fill")
                HStack(spacing: 12) {
                    PermissionAppIcon(url: appURL, rejected: rejected)
                        .frame(width: 72, height: 72)
                        .padding(4)
                        .background(scheme.yohaku.ground, in: RoundedRectangle(cornerRadius: 16))
                        .overlay {
                            RoundedRectangle(cornerRadius: 16)
                                .stroke(OneClipTone.single.color(for: scheme), style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                                .allowsHitTesting(false)
                        }
                        .help("「＋」で開いたファイル選択画面へドラッグ")
                    VStack(alignment: .leading, spacing: 5) {
                        Label("開いた画面へ", systemImage: "2.circle.fill")
                        Text("アイコンをドラッグ").font(.headline)
                        Image(systemName: pointsLeft ? "arrow.left" : "arrow.right").font(.title2)
                            .foregroundStyle(OneClipTone.single.color(for: scheme)).accessibilityHidden(true)
                    }
                }
                Label("「追加」を押してオンにする", systemImage: "3.circle.fill")
            }
            .oneClipCard()
            HStack {
                Button("Finderで表示", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([appURL])
                }
                Spacer()
                Button(failed ? "手順に戻る" : "追加できないとき", action: toggleHelp)
            }
            .font(.callout).buttonStyle(.link)
            if !failed {
                Label("「終了して再度開く」と出たら、そのまま押します。続きから始まります。", systemImage: "arrow.clockwise")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if failed {
                VStack(alignment: .leading, spacing: 6) {
                    Text("追加できない・オンでも進めない場合").font(.headline)
                    Text("まず OneClip を開き直してください。続きから始まります。")
                    Button("OneClip を開き直す", systemImage: "arrow.clockwise", action: relaunch)
                    Text("改善しない場合は、一覧で OneClip だけを選び「−」で登録を外し、「＋」から下のアプリを追加し直してください。")
                    Text(appURL.path).font(.caption.monospaced()).textSelection(.enabled)
                }
                .font(.callout).fixedSize(horizontal: false, vertical: true)
                .oneClipCard()
            }
            HStack {
                Button("戻る", action: back).keyboardShortcut(.cancelAction)
                Spacer()
                Button("許可を確認", systemImage: "checkmark", action: check)
                    .buttonStyle(OneClipPrimary())
            }
        }
        .padding(16).frame(width: 348).fixedSize(horizontal: false, vertical: true)
        .oneClipGround()
    }
}

private struct CapturePermissionContent: View {
    let status: CapturePermissionStatus
    let tone: OneClipTone
    let simulated: Bool
    let purpose: CapturePermissionPurpose
    let requested: () -> Void
    let selected: () -> Void
    let cancelled: () -> Void
    let contentSizeChanged: () -> Void
    let checked: () -> CapturePermissionStatus
    @FocusState private var primaryFocused: Bool
    @State private var showsHelp = false
    @State private var openedSettings = false
    @State private var relaunchFailed = false
    @State private var verificationFailed = false
    @State private var waitingForPrompt = false
    @State private var requestSent = false
    @State private var showingSettingsGuide = false
    @State private var pointsLeft = false

    private var step: CapturePermissionStep {
        CapturePermissionStep(status: status, openedSettings: openedSettings, verificationFailed: relaunchFailed)
    }

    private var heading: (symbol: String, title: String) {
        switch step {
        case .request: return ("lock.open", "次の画面で「画面収録」を許可")
        case .settings, .verify: return ("switch.2", "設定で OneClip をオンにする")
        case .ready: return ("checkmark.circle", "範囲を選べます")
        }
    }

    var body: some View {
        Group {
            if showingSettingsGuide {
                PermissionSettingsGuide(failed: verificationFailed, back: dismissSettingsGuide, check: check,
                                        rejected: { verificationFailed = true },
                                        relaunch: relaunch, toggleHelp: { verificationFailed.toggle() },
                                        pointsLeft: pointsLeft)
                    .onExitCommand(perform: dismissSettingsGuide)
                    .task(id: verificationFailed) { await positionSettingsGuide() }
            } else if waitingForPrompt {
                PermissionPromptGuide(tone: tone, fallback: finishPrompt)
                    .task { await presentPrompt() }
                    .onExitCommand(perform: cancel)
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        if requestSent { finishPrompt() }
                    }
            } else {
                controls
            }
        }
        .onChange(of: status) { _, value in
            if value == .granted {
                let besideSettings = showingSettingsGuide
                finishPrompt()
                dismissSettingsGuide()
                // 設定の後ろに隠れないよう前へ出す。前面のアプリは切り替えない。
                if besideSettings { NativeCaptureInterface.shared.permissionWindow?.orderFrontRegardless() }
                AccessibilityNotification.Announcement("許可を確認できました。「範囲を選ぶ」で進めます。").post()
            }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { note in
            guard !simulated, NativeCaptureInterface.shared.permissionWindow?.isVisible == true,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let settings = app.bundleIdentifier == "com.apple.systempreferences"
            if showingSettingsGuide {
                let isOneClip = app.processIdentifier == ProcessInfo.processInfo.processIdentifier
                NativeCaptureInterface.shared.permissionWindow?.level = settings || isOneClip ? .floating : .normal
            } else if settings && (requestSent || step == .settings) && status != .granted {
                showSettingsGuide()
            }
        }
        .task(id: watchesPermission) {
            // オンになったら自動で次の表示へ進める。状態を見るだけで、撮影や許可要求は始めない。
            guard watchesPermission else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if checked() == .granted { return }
            }
        }
    }

    /// Macの確認画面を出した後と、設定を操作している間だけ、許可の状態を確かめ続ける。
    private var watchesPermission: Bool {
        waitingForPrompt || showingSettingsGuide || step == .settings || step == .verify
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                ActionGlyph(symbol: heading.symbol, tone: tone)
                VStack(alignment: .leading, spacing: 4) {
                    Text(purpose.subtitle).font(.callout).foregroundStyle(OneClipSecondary())
                    Text(heading.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                instructions
                Label(purpose.storageNote, systemImage: "internaldrive")
                    .font(.callout).foregroundStyle(OneClipSecondary())
                if simulated { Text("試験用の画面です。macOSの設定は変わりません。") }
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button("やめる", action: cancel).keyboardShortcut(.cancelAction)
                Spacer(minLength: 4)
                if step == .settings {
                    Button("OneClip を開き直す", action: relaunch).disabled(simulated)
                } else if step == .verify {
                    Button("設定を開く", action: openSettings).disabled(simulated)
                }
                Button(step.actionTitle, systemImage: step == .ready ? "viewfinder" : "arrow.right",
                       action: advance)
                    .buttonStyle(OneClipPrimary())
                    .focused($primaryFocused)
                    .disabled(simulated && (step == .settings || step == .verify))
            }
            .oneClipActions()
            if step != .ready {
                help.font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .oneClipWindow().frame(width: 500, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .defaultFocus($primaryFocused, true)
        .onChange(of: showsHelp) { _, _ in contentSizeChanged() }
        .onChange(of: relaunchFailed) { _, _ in contentSizeChanged() }
        .onChange(of: step) { _, newStep in
            if newStep == .ready {
                showsHelp = false
                openedSettings = false
                relaunchFailed = false
            }
            contentSizeChanged()
        }
        .onChange(of: status) { _, _ in contentSizeChanged() }
    }

    @ViewBuilder private var instructions: some View {
        switch step {
        case .request:
            Text(purpose.reason)
            Label("設定が開いたら、一覧の OneClip をオンにします。最初の1回だけです。", systemImage: "switch.2")
        case .settings, .verify:
            if relaunchFailed {
                Label("OneClip を開き直せませんでした。保存していない画像があれば保存し、メニューバーの OneClip を終了してから、もう一度開いてください。",
                      systemImage: "exclamationmark.triangle")
            } else if status == .noLongerAvailable {
                Label("以前の許可を確認できません。設定をもう一度確認してください。", systemImage: "exclamationmark.triangle")
            }
            Label("「終了して再度開く」と出たら、そのまま押します。続きはこの画面から始まります。", systemImage: "arrow.clockwise")
            Text("オンにしても変わらないときは「OneClip を開き直す」を押してください。")
        case .ready:
            Text(purpose.nextAction).font(.title3.weight(.medium))
            Label("範囲選択中は Esc で取り消せます。", systemImage: "escape")
                .font(.callout).foregroundStyle(OneClipSecondary())
        }
    }

    private var help: some View {
        DisclosureGroup("許可の画面が出ない・進めないとき", isExpanded: $showsHelp) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Appleメニュー → システム設定 → プライバシーとセキュリティで「画面収録」または「画面収録とシステムオーディオ録音」を開きます。")
                Text("一覧に OneClip がない場合は、許可の画面をもう一度表示してください。")
                if step == .request {
                    Button("画面収録の設定を開く", action: openSettings).disabled(simulated)
                } else {
                    Button("もう一度、許可の画面を表示", action: request)
                }
                Text("この画面が隠れたら、メニューバーの OneClip から「許可画面を表示…」を選べます。")
            }
            .foregroundStyle(OneClipSecondary())
            .lineSpacing(3).padding(.top, 10)
        }
    }

    private func advance() {
        switch step {
        case .request: request()
        case .settings: openSettings()
        case .verify: relaunch()
        case .ready:
            CapturePreferences.shared.pendingPermissionSetup = nil
            selected()
        }
    }

    private func cancel() {
        CapturePreferences.shared.pendingPermissionSetup = nil
        cancelled()
    }

    private func request() {
        guard !waitingForPrompt else { return }
        relaunchFailed = false
        rememberProgress()
        showsHelp = false
        openedSettings = false
        requestSent = false
        waitingForPrompt = true
    }

    // CGRequestScreenCaptureAccess can return before the user responds.
    // Draw first, and keep the guide until a grant, reactivation or manual fallback.
    private func presentPrompt() async {
        let interface = NativeCaptureInterface.shared
        guard let window = interface.permissionWindow, let content = window.contentView,
              window.isVisible, let screen = window.screen else {
            finishPrompt()
            return
        }
        interface.permissionFrameBeforePrompt = window.frame
        interface.resizeToFit(window)
        window.setFrame(PermissionPromptGuide.frame(size: window.frame.size, visible: screen.visibleFrame),
                        display: true)
        window.displayIfNeeded()
        await Task.yield()
        guard !Task.isCancelled, window.isVisible, window.contentView === content,
              waitingForPrompt, !requestSent else { return }
        requestSent = true
        AccessibilityNotification.Announcement(PermissionPromptGuide.instruction).post()
        requested()
        if simulated { finishPrompt() }
    }

    private func finishPrompt() {
        guard waitingForPrompt else { return }
        waitingForPrompt = false
        NativeCaptureInterface.shared.restorePermissionFrame()
        contentSizeChanged()
        if requestSent { _ = checked() }
    }

    /// macOSの「終了して再度開く」でも、ここから続けられるように残す。
    private func rememberProgress() {
        guard !simulated else { return }
        CapturePreferences.shared.pendingPermissionSetup = purpose
    }

    private func check() {
        verificationFailed = checked() != .granted
        if verificationFailed {
            AccessibilityNotification.Announcement("まだ許可を確認できません。システム設定で OneClip がオンか確認してください。").post()
        }
    }

    private func relaunch() {
        guard !simulated else { return }
        relaunchFailed = false
        rememberProgress()
        NativeCaptureInterface.shared.relaunchForPermission {
            // 理由は通常の案内に出す。
            dismissSettingsGuide()
            relaunchFailed = true
        }
    }

    private func showSettingsGuide() {
        guard !showingSettingsGuide else { return }
        waitingForPrompt = false
        requestSent = false
        showsHelp = false
        verificationFailed = false
        relaunchFailed = false
        rememberProgress()
        openedSettings = true
        showingSettingsGuide = true
    }

    private func positionSettingsGuide() async {
        await Task.yield()
        let interface = NativeCaptureInterface.shared
        guard !Task.isCancelled, showingSettingsGuide, let window = interface.permissionWindow,
              window.isVisible, let screen = window.screen else { return }
        if interface.permissionFrameBeforePrompt == nil { interface.permissionFrameBeforePrompt = window.frame }
        interface.resizeToFit(window)
        window.setFrame(PermissionPromptGuide.frame(size: window.frame.size, visible: screen.visibleFrame),
                        display: true)
        window.level = .floating
        window.collectionBehavior.insert(.moveToActiveSpace)
        while !Task.isCancelled && showingSettingsGuide && window.isVisible {
            if NSEvent.pressedMouseButtons == 0, let target = SettingsGuideLayout.settingsFrame(),
               let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: target.midX, y: target.midY)) }) {
                let frame = SettingsGuideLayout.frame(size: window.frame.size, beside: target, visible: screen.visibleFrame)
                if pointsLeft != (frame.midX > target.midX) { pointsLeft = frame.midX > target.midX }
                if !window.isOnActiveSpace { window.orderFrontRegardless() }
                if window.frame != frame { window.setFrame(frame, display: true) }
            }
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        }
    }

    private func dismissSettingsGuide() {
        guard showingSettingsGuide else { return }
        showingSettingsGuide = false
        NativeCaptureInterface.shared.restorePermissionFrame()
        contentSizeChanged()
    }

    private func openSettings() {
        guard !simulated else { return }
        relaunchFailed = false
        rememberProgress()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
           NSWorkspace.shared.open(url) {
            showSettingsGuide()
            return
        }
        showsHelp = true
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}
