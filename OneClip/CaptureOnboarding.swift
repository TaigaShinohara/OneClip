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
    /// （「範囲を選んでコピー」を押した時だけ、通常の範囲をコピーを始める）。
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

/// 初回の案内。3つの手順と「あとで」だけを見せ、何かを選ばなくても閉じられる。
struct OneClipOnboardingView: View {
    let startCapture: () -> Void
    let later: () -> Void
    var contentSizeChanged: () -> Void = {}

    @ObservedObject private var keys = ProductHotKeyController.shared
    @State private var shortcutMessage = ""
    @Environment(\.colorScheme) private var colorScheme

    private var tone: OneClipTone { .single }
    private var needsShortcut: Bool {
        [CaptureHotKeyRole.single, .collection].contains { keys.desiredChord(for: $0) == nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("画面の一部をコピーして貼り付ける").oneClipTitle()
            VStack(alignment: .leading, spacing: 14) {
                step(1, symbol: "menubar.rectangle", text: "メニューバーのOneClipで「範囲をコピー」を選びます。")
                step(2, symbol: "viewfinder", text: "ドラッグで範囲を囲み、指を離します。")
                step(3, symbol: "doc.on.clipboard", text: "チャットやメールで⌘Vを押して貼り付けます。")
            }
            .oneClipCard()
            Text("撮影にはmacOSの「画面収録」の許可が必要です。撮った画像はこのMacの中にだけ保存されます。")
                .font(.callout).foregroundStyle(.secondary).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
            // 設定に成功するとボタンは要らなくなるが、何を設定したかの文は残す。
            if needsShortcut || !shortcutMessage.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if needsShortcut {
                        Button("おすすめのキーを設定する") { applyRecommendedKeys() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .accessibilityHint("範囲をコピーに Control・Option・Command と 1、集めてコピーに 2 を組み合わせたキーを設定します")
                    }
                    Text(shortcutMessage.isEmpty
                         ? "範囲をコピー ⌃⌥⌘1　集めてコピー ⌃⌥⌘2。あとで変更できます。"
                         : shortcutMessage)
                        .font(.caption).foregroundStyle(.secondary).lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 12) {
                Button(action: later) {
                    Text("あとで").frame(minWidth: 96)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityHint("案内を閉じます。使い方はメニューの「使い方…」からいつでも開けます")
                Spacer(minLength: 0)
                Button(action: startCapture) {
                    Text("範囲を選んでコピー")
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
            .buttonBorderShape(.capsule).controlSize(.large).tint(tone.color(for: colorScheme))
        }
        .oneClipWindow()
        .frame(width: 500, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: shortcutMessage) { _, _ in contentSizeChanged() }
        .onChange(of: needsShortcut) { _, _ in contentSizeChanged() }
        .onExitCommand(perform: later)
    }

    private func step(_ number: Int, symbol: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(tone.color(for: colorScheme))
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("手順\(number)。\(text)")
    }

    private func applyRecommendedKeys() {
        shortcutMessage = keys.applyRecommendedChords().message
        AccessibilityNotification.Announcement(shortcutMessage).post()
    }
}
