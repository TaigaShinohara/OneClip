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
enum CapturePermissionPurpose {
    case single, collection, recording

    var subtitle: String {
        switch self {
        case .single: return "範囲をコピー"
        case .collection: return "集めてコピー"
        case .recording: return "範囲を録画"
        }
    }

    var storageNote: String {
        self == .recording ? "録画した動画はこのMacにだけ保存します。インターネットへは送りません。"
            : "撮った画像はこのMacにだけ保存します。インターネットへは送りません。"
    }

    var reason: String {
        self == .recording
            ? "選んだ範囲を動画にするには、macOSの「画面収録」の許可が必要です。"
            : "スクリーンショットにも、macOSの「画面収録」の許可が必要です。動画は録画しません。"
    }

    var nextAction: String {
        switch self {
        case .single: return "ドラッグで囲んで指を離すと、画像をコピーして保存します。"
        case .collection: return "ドラッグで囲むと1枚追加されます。最後にパネルの「コピー」を押してください。"
        case .recording: return "範囲を決めると、3秒後に音声なしで録画が始まります。"
        }
    }

    var menuEntry: String {
        switch self {
        case .single: return "範囲をコピー"
        case .collection: return "集めてコピー…"
        case .recording: return "範囲を録画…"
        }
    }
}

/// Opening System Settings never counts as a grant. Only a successful preflight
/// offers selection, and the coordinator checks permission again on that click.
enum CapturePermissionStep: Equatable {
    case request, settings, verify, ready

    init(status: CapturePermissionStatus, openedSettings: Bool) {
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
        case .verify: return "許可を確認"
        case .ready: return "範囲を選ぶ"
        }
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
    @State private var showsHelp = false
    @State private var openedSettings = false
    @State private var checkedManually = false

    private var step: CapturePermissionStep {
        CapturePermissionStep(status: status, openedSettings: openedSettings)
    }

    private var title: String {
        switch step {
        case .request: return "画面収録の許可"
        case .settings: return "OneClip をオンにする"
        case .verify: return "許可をもう一度確認"
        case .ready: return "許可を確認できました"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: YohakuDimens.sectionGap) {
            OneClipHeading(title: title, subtitle: purpose.subtitle,
                           systemName: step == .ready ? "checkmark.circle" : "lock", tone: tone)
            VStack(alignment: .leading, spacing: 14) {
                instructions
            }
            .lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true)
            .oneClipCard()
            VStack(alignment: .leading, spacing: 12) {
                Label(purpose.storageNote, systemImage: "internaldrive")
                    .foregroundStyle(OneClipSecondary())
                if simulated {
                    Text("試験用の画面です。macOSの設定は変わりません。")
                }
                if step != .ready { help }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button("やめる", action: cancelled).keyboardShortcut(.cancelAction)
                Spacer(minLength: 4)
                if step == .settings {
                    Button("許可を確認", action: check)
                } else if step == .verify {
                    Button("設定を開く", action: openSettings).disabled(simulated)
                }
                Button(step.actionTitle, action: advance)
                    .buttonStyle(OneClipPrimary())
                    .disabled(simulated && step == .settings)
            }
            .oneClipActions()
        }
        .oneClipWindow().frame(width: 500, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: showsHelp) { _, _ in contentSizeChanged() }
        .onChange(of: checkedManually) { _, _ in contentSizeChanged() }
        .onChange(of: step) { _, newStep in
            if newStep == .ready {
                AccessibilityNotification.Announcement("許可を確認できました。「範囲を選ぶ」で進めます。").post()
                showsHelp = false
                openedSettings = false
                checkedManually = false
            }
            contentSizeChanged()
        }
        .onChange(of: status) { _, _ in contentSizeChanged() }
    }

    @ViewBuilder private var instructions: some View {
        switch step {
        case .request:
            Text(purpose.reason).font(.title3.weight(.medium))
            Text("次にMacの確認画面が出たら、OneClip の画面収録を許可してください。")
            Text(purpose == .recording ? "許可だけで録画は始まりません。" : "許可だけで撮影は始まりません。")
                .font(.callout).foregroundStyle(OneClipSecondary())
        case .settings, .verify:
            if checkedManually {
                Label("まだ許可を確認できません。OneClip がオンでも進めないときは、下の案内を開いてください。", systemImage: "info.circle")
            } else if status == .noLongerAvailable {
                Text("以前の許可を確認できません。設定をもう一度確認してください。")
            }
            if step == .settings {
                Label("システム設定で「画面収録」または「画面収録とシステムオーディオ録音」を開きます。", systemImage: "1.circle")
                Label("一覧の「OneClip」をオンにします。", systemImage: "2.circle")
                    .font(.body.weight(.semibold))
                Label("OneClip に戻ります。「範囲を選ぶ」が出ないときは「許可を確認」を押します。", systemImage: "3.circle")
            } else {
                Text("設定で OneClip をオンにしたら、「許可を確認」を押してください。")
                    .font(.title3.weight(.medium))
                Text("確認だけでは\(purpose == .recording ? "録画" : "撮影")は始まりません。")
            }
            Text("「終了して再度開く」と表示されたら、OneClip を開き直し、メニューバーから「\(purpose.menuEntry)」を選びます。")
                .font(.callout).foregroundStyle(OneClipSecondary())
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
                Text("一覧に OneClip がない場合は、もう一度許可の画面を表示してください。")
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
        case .verify: check()
        case .ready: selected()
        }
    }

    private func request() {
        checkedManually = false
        requested()
    }

    private func check() {
        checkedManually = checked() != .granted
        if checkedManually {
            AccessibilityNotification.Announcement("まだ許可を確認できません。システム設定で OneClip がオンか確認してください。").post()
        }
    }

    private func openSettings() {
        guard !simulated else { return }
        checkedManually = false
        openedSettings = true
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
           NSWorkspace.shared.open(url) { return }
        showsHelp = true
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}
