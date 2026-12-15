import AppKit
import SwiftUI

@MainActor
extension NativeCaptureInterface {
    func showCollectionPermission() {
        permissionOwner = .collection
        guard let collectionCoordinator else { return }
        if permissionWindow == nil {
            permissionWindow = makeWindow(title: "OneClip — 画面収録の許可", size: NSSize(width: 460, height: 340))
        }
        permissionWindow?.contentView = NSHostingView(rootView: CollectionPermissionView(coordinator: collectionCoordinator,
            contentSizeChanged: { [weak self] in self?.refitPermissionContent(owner: .collection) }))
        show(permissionWindow)
    }

    func showPermission() {
        permissionOwner = .single
        guard let coordinator else { return }
        if permissionWindow == nil {
            permissionWindow = makeWindow(title: "OneClip — 画面収録の許可", size: NSSize(width: 460, height: 340))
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
            permissionWindow = makeWindow(title: "OneClip — 画面収録の許可", size: NSSize(width: 460, height: 340))
        }
        permissionWindow?.contentView = NSHostingView(rootView: RecordingPermissionView(coordinator: recordingCoordinator,
            contentSizeChanged: { [weak self] in self?.refitPermissionContent(owner: .recording) }))
        show(permissionWindow)
    }

    func hideRecordingPermission() { hidePermission(owner: .recording) }

    /// 許可画面が他のウィンドウの後ろに隠れた時、前面へ戻す。
    func focusRecordingPermission() {
        guard permissionOwner == .recording, let window = permissionWindow else { return }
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
        CapturePermissionContent(status: coordinator.permissionStatus, message: coordinator.permissionMessage,
                                 tone: .single, simulated: simulated,
                                 requested: { coordinator.requestPermission() },
                                 selected: { coordinator.retryPermission() },
                                 cancelled: { coordinator.cancel() }, contentSizeChanged: contentSizeChanged,
                                 checked: { coordinator.refreshPermissionStatus() })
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
        CapturePermissionContent(status: coordinator.permissionStatus, message: coordinator.permissionMessage,
                                 tone: .collection, simulated: simulated,
                                 requested: { coordinator.requestPermission() },
                                 selected: { coordinator.retryPermission() },
                                 cancelled: { coordinator.cancelOperation() }, contentSizeChanged: contentSizeChanged,
                                 checked: { coordinator.refreshPermissionStatus() })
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
        CapturePermissionContent(status: coordinator.permissionStatus, message: coordinator.permissionMessage,
                                 tone: .neutral, simulated: simulated, purpose: .recording,
                                 requested: { coordinator.requestPermission() },
                                 selected: { coordinator.retryPermission() },
                                 cancelled: { coordinator.cancel() }, contentSizeChanged: contentSizeChanged,
                                 checked: { coordinator.refreshPermissionStatus(explicit: true) })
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

/// 許可画面の用途。見出しの副題と保存の説明だけが変わる。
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

    var systemName: String { self == .recording ? "record.circle" : "rectangle.on.rectangle" }

    /// 設定から戻った後の案内。録画は許可を確かめても自動では始めない。
    var returnNote: String {
        let action = self == .recording ? "録画" : "撮影"
        return "システム設定から戻っても、\(action)は始まりません。「許可を確認」を押し、確認できたら「範囲を選ぶ」を押してください。"
    }
}

/// Shared presentation never interprets an unconfirmed preflight as a denied request.
private struct CapturePermissionContent: View {
    let status: CapturePermissionStatus
    let message: String
    let tone: OneClipTone
    let simulated: Bool
    let purpose: CapturePermissionPurpose
    let requested: () -> Void
    let selected: () -> Void
    let cancelled: () -> Void
    let contentSizeChanged: () -> Void
    let checked: () -> Void
    @State private var showsHelp = false
    @Environment(\.colorScheme) private var colorScheme

    init(status: CapturePermissionStatus, message: String, tone: OneClipTone, simulated: Bool,
         purpose: CapturePermissionPurpose? = nil, requested: @escaping () -> Void, selected: @escaping () -> Void, cancelled: @escaping () -> Void,
         contentSizeChanged: @escaping () -> Void, checked: @escaping () -> Void = {}) {
        self.status = status; self.message = message; self.tone = tone; self.simulated = simulated
        self.purpose = purpose ?? (tone == .collection ? .collection : .single)
        self.requested = requested; self.selected = selected; self.cancelled = cancelled
        self.contentSizeChanged = contentSizeChanged; self.checked = checked
    }

    private var needsSettings: Bool { status == .requestUnconfirmed || status == .noLongerAvailable }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            OneClipHeading(title: "画面収録の許可", subtitle: purpose.subtitle,
                           systemName: purpose.systemName, tone: tone)
            VStack(alignment: .leading, spacing: 12) {
                Text(message).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                Label(purpose.storageNote, systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .oneClipCard()
            if simulated {
                Text("試験用の画面です。許可の要求と確認は見せかけで、macOSの設定は変わりません。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("許可したのに進めない時は", isExpanded: $showsHelp) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("「システム設定」→「プライバシーとセキュリティ」→「画面収録」を開き、OneClipがオンになっているか確認してください。")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("下のボタンで開けない時は、上の順に自分で開いてください。macOSから「OneClipを終了して開き直してください」と表示された時だけ、その通りにしてください。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !simulated && !needsSettings {
                        Button("画面収録の設定を開く", action: openSettings)
                    }
                    if needsSettings { Button("もう一度、許可の画面を表示", action: requested) }
                    Button("許可を確認", action: checked)
                    Text(purpose.returnNote)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout).lineSpacing(3).padding(.top, 10)
            }
            .font(.callout)
            HStack {
                Button("やめる", action: cancelled).keyboardShortcut(.cancelAction)
                Spacer()
                if status == .granted {
                    Button("範囲を選ぶ", action: selected).buttonStyle(.borderedProminent)
                } else if needsSettings {
                    Button("画面収録の設定を開く", action: openSettings).buttonStyle(.borderedProminent)
                        .disabled(simulated)
                } else {
                    Button("許可の画面を表示", action: requested).buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.large).buttonBorderShape(.capsule).tint(tone.color(for: colorScheme))
        }
        .oneClipWindow().frame(width: 460, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { showsHelp = needsSettings }
        .onChange(of: showsHelp) { _, _ in contentSizeChanged() }
        .onChange(of: message) { _, _ in contentSizeChanged() }
        .onChange(of: status) { _, newStatus in
            showsHelp = newStatus == .requestUnconfirmed || newStatus == .noLongerAvailable
            contentSizeChanged()
        }
    }

    private func openSettings() {
        guard !simulated else { return }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"),
           NSWorkspace.shared.open(url) { return }
        // If this OS does not accept the destination URL, keep the written route available.
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }
}
