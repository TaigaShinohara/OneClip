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
            VStack(alignment: .leading, spacing: 8) {
                Text("必要なところを集めて、ひと貼り").oneClipTitle()
                Label("次回はメニューバーの OneClip から「範囲をコピー」を選べます。", systemImage: "menubar.rectangle")
                    .font(.callout).foregroundStyle(OneClipSecondary())
            }
            VStack(alignment: .leading, spacing: 20) {
                step(1, "lock", "画面収録の許可を確認", "必要な場合だけ、次の画面で設定方法をご案内します。")
                step(2, "viewfinder", "コピーしたい範囲をドラッグ", "指を離すと、今コピーしている内容が画像に置き換わります。選択中は Esc で取り消せます。")
                step(3, "doc.on.clipboard", "⌘V で貼り付け", "チャットやメールの入力欄で貼り付けます。")
                step(4, "square.stack", "足して、指して、1枚で伝える", "右下の小窓から、もう1か所を足したり、吹き出しや囲みで「ここ」と示したりできます。")
            }
            .oneClipCard()
            VStack(alignment: .leading, spacing: 12) {
                Label("画像はこのMacにだけ自動保存され、自動では消えません。", systemImage: "internaldrive")
                    .foregroundStyle(OneClipSecondary())
                if !missingKeys.isEmpty || !shortcutMessage.isEmpty {
                    DisclosureGroup("ショートカットを設定する（任意）", isExpanded: $showsShortcuts) {
                        shortcutOptions.padding(.top, 10)
                    }
                }
            }
            .font(.callout)
            HStack {
                Button("あとで", action: later)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityHint("メニューの「使い方…」からいつでも見直せます")
                Spacer()
                Button("範囲をコピーしてみる", action: startCapture)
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

    private func step(_ number: Int, _ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 24, height: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title3.weight(.semibold))
                Text(detail).font(.callout).foregroundStyle(OneClipSecondary()).lineSpacing(2)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("手順\(number)。\(title)。\(detail)")
    }
}
