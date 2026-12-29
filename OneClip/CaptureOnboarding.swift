import Accessibility
import AppKit
import SwiftUI

@MainActor
extension NativeCaptureInterface {
    func showWelcomeIfNeeded() {
        guard CapturePreferences.shared.shouldPresentOnboardingOnLaunch else { return }
        showOnboarding()
    }

    /// 初回の案内を1枚だけ表示する。選択は必須にせず、撮影・画面収録の許可要求・コピーは行わない
    /// （「範囲をコピーしてみる」を押した時だけ、通常の範囲をコピーを始める）。
    func showOnboarding() {
        if onboardingWindow?.isVisible == true { show(onboardingWindow); return }
        let replacingUsageGuide = usageGuideWindow?.isVisible == true
        guard !captureEntryBlocked || replacingUsageGuide,
              coordinator?.isWorking != true, collectionCoordinator?.isWorking != true,
              coordinator?.phase != .selecting, coordinator?.phase != .permission,
              collectionCoordinator?.phase != .selecting, collectionCoordinator?.phase != .permission else { return }
        if replacingUsageGuide {
            onboardingReturnWindow = usageReturnWindow
            usageReturnWindow = nil
            usageGuideWindow?.orderOut(nil)
        } else {
            onboardingReturnWindow = NSApp.keyWindow
        }
        if onboardingWindow == nil {
            onboardingWindow = makeWindow(title: "OneClip — はじめに", size: NSSize(width: 500, height: 420))
        }
        onboardingWindow?.contentView = NSHostingView(rootView: OneClipOnboardingView(
            startCapture: { [weak self] in self?.finishOnboarding(startCapture: true) },
            later: { [weak self] in self?.finishOnboarding(startCapture: false) },
            contentSizeChanged: { [weak self] in self?.refitContent { $0.onboardingWindow } }
        ))
        show(onboardingWindow)
        notifyEntryGateChanged()
    }

    private func finishOnboarding(startCapture: Bool) {
        CapturePreferences.shared.recordOnboardingFinished()
        onboardingWindow?.orderOut(nil)
        if NSApp.isActive, let window = onboardingReturnWindow, window.isVisible { window.makeKeyAndOrderFront(nil) }
        onboardingReturnWindow = nil
        notifyEntryGateChanged()
        // 案内を閉じた後の最初の操作は、利用者が押した場合だけ。使い方ウインドウは開かない。
        if startCapture { OneClipModeActions.single() }
    }
}

/// Start with the capture task. Shortcut registration is optional and explicit.
struct OneClipOnboardingView: View {
    let startCapture: () -> Void
    let later: () -> Void
    var contentSizeChanged: () -> Void = {}

    @ObservedObject private var keys = ProductHotKeyController.shared
    @State private var shortcutMessage = ""
    @State private var showsShortcuts = false

    private var missingKeys: [CaptureHotKeyRole] {
        [CaptureHotKeyRole.single, .collection].filter { keys.desiredChord(for: $0) == nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: YohakuDimens.sectionGap) {
            Text("画面の一部をコピー").oneClipTitle()
            CaptureSteps(collection: false)
            VStack(alignment: .leading, spacing: 10) {
                Label("画像でコピー内容を置き換えます。画像はMacに自動保存（自動削除なし）。", systemImage: "internaldrive")
                Label("右下の小窓で最大4か所を1枚に。コメントも追加できます。", systemImage: "square.stack")
                Label("次回はメニューバーの OneClip から。", systemImage: "menubar.rectangle")
                if !missingKeys.isEmpty || !shortcutMessage.isEmpty {
                    DisclosureGroup("ショートカット（任意）", isExpanded: $showsShortcuts) {
                        shortcutOptions.padding(.top, 10)
                    }
                }
                Label("必要に応じて画面収録の許可を確認します。範囲選択の取消は Esc。", systemImage: "lock.open")
                    .foregroundStyle(OneClipSecondary())
            }
            .font(.callout)
            HStack {
                Button("あとで", action: later)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("メニューの「使い方…」からいつでも見直せます")
                Spacer()
                Button("範囲をコピーしてみる", systemImage: "viewfinder", action: startCapture)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(OneClipPrimary())
                    .accessibilityHint("許可を確認し、許可済みなら範囲選択に進みます")
            }
            .oneClipActions()
        }
        .fixedSize(horizontal: false, vertical: true)
        .oneClipWindow()
        .frame(width: 500, alignment: .leading)
        .onChange(of: showsShortcuts) { _, _ in contentSizeChanged() }
        .onChange(of: shortcutMessage) { _, _ in contentSizeChanged() }
        .onChange(of: missingKeys) { _, _ in contentSizeChanged() }
        .onExitCommand(perform: later)
    }

    private var shortcutOptions: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !missingKeys.isEmpty {
                ForEach(missingKeys) { role in
                    if let chord = role.recommendedChord {
                        HStack {
                            Text(role.title)
                            Spacer()
                            Text(chord.keycapLabels.joined(separator: " ")).font(.body.weight(.medium))
                                .accessibilityLabel(chord.displayName)
                        }
                    }
                }
                Text("未設定のキーだけを登録します。あとで「設定…」から変更できます。")
                    .foregroundStyle(OneClipSecondary())
                Button("おすすめのキーを設定する") {
                    shortcutMessage = keys.applyRecommendedChords().message
                    AccessibilityNotification.Announcement(shortcutMessage).post()
                }
                .buttonStyle(.bordered)
            }
            if !shortcutMessage.isEmpty {
                Text(shortcutMessage).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
