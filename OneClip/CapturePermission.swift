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

/// Shared presentation never interprets an unconfirmed preflight as a denied request.
private struct CapturePermissionContent: View {
    let status: CapturePermissionStatus
    let message: String
    let tone: OneClipTone
    let simulated: Bool
    let requested: () -> Void
    let selected: () -> Void
    let cancelled: () -> Void
    let contentSizeChanged: () -> Void
    let checked: () -> Void
    @State private var showsHelp = false
    @Environment(\.colorScheme) private var colorScheme

    init(status: CapturePermissionStatus, message: String, tone: OneClipTone, simulated: Bool,
         requested: @escaping () -> Void, selected: @escaping () -> Void, cancelled: @escaping () -> Void,
         contentSizeChanged: @escaping () -> Void, checked: @escaping () -> Void = {}) {
        self.status = status; self.message = message; self.tone = tone; self.simulated = simulated
        self.requested = requested; self.selected = selected; self.cancelled = cancelled
        self.contentSizeChanged = contentSizeChanged; self.checked = checked
    }

    private var needsSettings: Bool { status == .requestUnconfirmed || status == .noLongerAvailable }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            OneClipHeading(title: "画面収録の許可", subtitle: tone == .collection ? "集めてコピー" : "範囲をコピー",
                           systemName: "rectangle.on.rectangle", tone: tone)
            VStack(alignment: .leading, spacing: 12) {
                Text(message).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                Label("撮影した画像はこのMacに保存します。外部送信は行いません。", systemImage: "lock")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .oneClipCard()
            if simulated {
                Text("安全な試験：許可要求と確認は模擬です。macOSの設定は変更しません。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup("許可済み・許可を確認できない場合", isExpanded: $showsHelp) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("システム設定 → プライバシーとセキュリティ → 画面収録（画面とシステムオーディオの収録）で、OneClipを確認します。")
                        .fixedSize(horizontal: false, vertical: true)
                    Text("目的の画面が開かなければ、上の順に開いてください。OSがアプリの終了や再起動を求めた時だけ、その案内に従ってください。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !simulated && !needsSettings {
                        Button("画面収録の設定を開く", action: openSettings)
                    }
                    if needsSettings { Button("もう一度許可を求める", action: requested) }
                    Button("許可を確認", action: checked)
                    Text("設定から戻っても撮影は始まりません。「許可を確認」で状態を確かめ、許可を確認できたら「範囲を選ぶ」で進みます。")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .font(.callout).lineSpacing(3).padding(.top, 10)
            }
            .font(.callout)
            HStack {
                Button("キャンセル", action: cancelled).keyboardShortcut(.cancelAction)
                Spacer()
                if status == .granted {
                    Button("範囲を選ぶ", action: selected).buttonStyle(.borderedProminent)
                } else if needsSettings {
                    Button("画面収録の設定を開く", action: openSettings).buttonStyle(.borderedProminent)
                        .disabled(simulated)
                } else {
                    Button("許可を求める", action: requested).buttonStyle(.borderedProminent)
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
