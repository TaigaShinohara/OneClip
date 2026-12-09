import AppKit
import SwiftUI

@MainActor
extension NativeCaptureInterface {
    func showCollectionGuide(started: @escaping @MainActor () -> Void,
                             cancelled: @escaping @MainActor () -> Void) {
        captureGuideOwner = .collection
        captureGuideCancelled = cancelled
        if captureGuideWindow == nil {
            captureGuideWindow = makeWindow(title: "OneClip — 集めてコピー", size: NSSize(width: 480, height: 390))
        }
        captureGuideWindow?.title = "OneClip — 集めてコピー"
        captureGuideWindow?.contentView = NSHostingView(rootView:
            CaptureGuideView(collection: true, started: { [weak self] in
                self?.expandedSelectionHelp = true
                started()
            }, cancelled: cancelled))
        show(captureGuideWindow)
    }

    func showCaptureGuide(started: @escaping @MainActor () -> Void,
                          cancelled: @escaping @MainActor () -> Void) {
        captureGuideOwner = .single
        captureGuideCancelled = cancelled
        if captureGuideWindow == nil {
            captureGuideWindow = makeWindow(title: "OneClip — はじめての範囲コピー", size: NSSize(width: 480, height: 390))
        }
        captureGuideWindow?.title = "OneClip — はじめての範囲コピー"
        captureGuideWindow?.contentView = NSHostingView(rootView:
            CaptureGuideView(collection: false, started: { [weak self] in
                self?.expandedSelectionHelp = true
                started()
            }, cancelled: cancelled))
        show(captureGuideWindow)
    }

    func hideCaptureGuide() { hideCaptureGuide(owner: .single) }
    func hideCollectionGuide() { hideCaptureGuide(owner: .collection) }
    private func hideCaptureGuide(owner: CaptureUIOwner) {
        guard captureGuideOwner == owner else { return }
        captureGuideCancelled = nil
        captureGuideOwner = nil
        captureGuideWindow?.orderOut(nil)
    }

    /// Reading this guide never starts an operation or changes either retained-image owner.
    func showUsageGuide(initialCollection: Bool? = nil, fromOnboarding: Bool = false) {
        if usageGuideWindow?.isVisible == true && initialCollection == nil && !fromOnboarding {
            show(usageGuideWindow)
            return
        }
        let replacingOnboarding = onboardingWindow?.isVisible == true
        guard !captureEntryBlocked || usageGuideWindow?.isVisible == true || replacingOnboarding,
              coordinator?.isWorking != true, collectionCoordinator?.isWorking != true,
              coordinator?.phase != .selecting, coordinator?.phase != .permission,
              collectionCoordinator?.phase != .selecting, collectionCoordinator?.phase != .permission else { return }
        if replacingOnboarding {
            CapturePreferences.shared.recordOnboardingSkip(fromPage: onboardingActivePage)
            if usageReturnWindow == nil {
                usageReturnWindow = onboardingReturnWindow
            }
            onboardingReturnWindow = nil
            onboardingWindow?.orderOut(nil)
        } else if usageReturnWindow == nil {
            usageReturnWindow = NSApp.keyWindow
        }
        if usageGuideWindow == nil {
            usageGuideWindow = makeWindow(title: "OneClip — 使い方", size: NSSize(width: 500, height: 560))
        }
        let preferredMode = initialCollection ?? CapturePreferences.shared.preferredInitialCollectionMode
        usageGuideWindow?.contentView = NSHostingView(rootView: CaptureUsageGuideView(
            collection: preferredMode,
            reopenOnboarding: { [weak self] in self?.showOnboarding() },
            closed: { [weak self] modes in self?.closeUsageGuide(seenModes: modes) },
            contentSizeChanged: { [weak self] in self?.refitContent { $0.usageGuideWindow } }))
        show(usageGuideWindow)
        notifyEntryGateChanged()
    }

    func closeUsageGuide(seenModes: Set<Bool> = []) {
        CapturePreferences.shared.hasSeenWelcome = true
        if seenModes.contains(false) { CapturePreferences.shared.hasSeenCaptureGuide = true }
        if seenModes.contains(true) { CapturePreferences.shared.hasSeenCollectionGuide = true }
        usageGuideWindow?.orderOut(nil)
        if NSApp.isActive, let window = usageReturnWindow, window.isVisible { window.makeKeyAndOrderFront(nil) }
        usageReturnWindow = nil
        notifyEntryGateChanged()
    }
}

/// First-use instructions retain the consequences of the next capture action.
private struct CaptureGuideInstructions: View {
    let collection: Bool
    @Environment(\.colorScheme) private var colorScheme
    private var tone: OneClipTone { collection ? .collection : .single }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            guideStep(symbol: collection ? "1.circle" : "cursorarrow", title: collection ? "必要な箇所を、最大4枚" : "ドラッグで範囲を選択",
                      message: collection
                        ? "範囲を選ぶと素材が追加されます。別のアプリを操作しながら集められます。"
                        : "1つの画面内でドラッグし、離すとコピー・保存します。")
            Divider()
            guideStep(symbol: collection ? "doc.on.clipboard" : "keyboard", title: collection ? "完成画像を確認してコピー" : "矢印でも選べます",
                      message: collection
                        ? "収集中はクリップボードを変更しません。撮影順に並ぶ完成画像を確認し、最後に「コピー」でコピー・保存します。"
                        : "矢印で範囲を作成・移動し、Shift + 矢印で大きさを変えます。Enterで確定、Escapeで取り消せます。")
        }
        .oneClipCard()
        VStack(alignment: .leading, spacing: 8) {
            if collection {
                Label("取り直しは新旧を確認してから差し替えます。取消なら元の素材を残します。", systemImage: "arrow.uturn.backward")
                Text("パネルを閉じても素材は残ります。未コピーの素材や変更の破棄は確認します。スリープ・ロック・ユーザー切替・画面構成変更では破棄します。")
                    .foregroundStyle(.secondary)
            } else {
                Label("確定すると、今のクリップボードを置き換えます。", systemImage: "doc.on.clipboard")
                Text("撮影に必要な場合だけ画面収録の許可を案内します。")
                    .foregroundStyle(.secondary)
            }
            Text("完成画像はこのMacに自動保存し、終了やロック後も残ります。保存期限はありません。")
                .foregroundStyle(.secondary)
        }
        .font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    }

    private func guideStep(symbol: String, title: String, message: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 18, weight: .medium))
                .foregroundStyle(tone.color(for: colorScheme)).frame(width: 24, height: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(message).font(.callout).foregroundStyle(.secondary)
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Shared, optional detail for settings and the first-use/reviewable guide.
/// Expanding this explanation does not change capture, save, or acknowledgement policy.
struct CaptureDataNotice: View {
    var isActionDisabled = false
    var title = "保存とデータの扱い"
    var includesPermissionNotice = false
    var contentSizeChanged: () -> Void = {}
    @ObservedObject private var preferences = CapturePreferences.shared
    @ObservedObject private var result = CaptureResultController.shared
    @ObservedObject private var annotation = CaptureAnnotationController.shared
    @State private var showsDetails = false

    var body: some View {
        DisclosureGroup(title, isExpanded: $showsDetails) {
            VStack(alignment: .leading, spacing: 10) {
                if includesPermissionNotice {
                    Text("撮影に必要な場合だけ画面収録の許可を案内します。")
                }
                Text("撮影原本・注釈入りPNG・標準「プレビュー」用の編集コピーは、終了・ロック・素材の破棄後も残ります。自動削除は行いません。")
                Text("保存先はこのアプリ専用のフォルダです。不要な画像は保存フォルダで管理してください。")
                Button("保存フォルダを開く") { CaptureResultController.shared.openFolder() }
                    .disabled(isActionDisabled)
                PostLatestImageMenu(destinations: preferences.postDestinations,
                    disabled: isActionDisabled || result.latestURL == nil || result.isSaving
                        || result.hasPendingSave || annotation.blocksCapture)
                Text("コメントや囲みは画像を説明するための機能です。写った機密情報を隠すことはできず、原本も残ります。")
                Text("画像やコメントを外部送信せず、選択範囲や収集セッションも保存しません。コピー後の画像や、標準「プレビュー」・貼り付け先での扱いは、各アプリとOSに従います。")
                Link("プライバシーポリシー", destination: URL(string: "https://github.com/TaigaShinohara/OneClip/blob/main/PRIVACY.md")!)
                    .disabled(isActionDisabled)
            }
            .foregroundStyle(.secondary).lineSpacing(3)
            .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
        }
        .font(.callout)
        .onChange(of: showsDetails) { _, _ in contentSizeChanged() }
    }
}

struct CaptureGuideView: View {
    let collection: Bool
    let started: () -> Void
    let cancelled: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    private var tone: OneClipTone { collection ? .collection : .single }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            OneClipHeading(title: collection ? "集めてコピー" : "範囲をコピー",
                           systemName: collection ? "square.stack" : "viewfinder", tone: tone)
            CaptureGuideInstructions(collection: collection)
            HStack {
                Button("取消", action: cancelled).keyboardShortcut(.cancelAction)
                Spacer()
                Button(collection ? "最初の範囲を選ぶ" : "範囲選択を始める", action: started)
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .buttonBorderShape(.capsule).controlSize(.large).tint(tone.color(for: colorScheme))
        }
        .oneClipWindow().frame(width: 500, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CaptureUsageGuideView: View {
    let reopenOnboarding: () -> Void
    let closed: (Set<Bool>) -> Void
    let contentSizeChanged: () -> Void
    @State private var collection: Bool
    @State private var viewedModes: Set<Bool>
    @State private var showsOperationDetails = false
    @Environment(\.colorScheme) private var colorScheme

    init(collection: Bool = false,
         reopenOnboarding: @escaping () -> Void = {},
         closed: @escaping (Set<Bool>) -> Void,
         contentSizeChanged: @escaping () -> Void = {}) {
        self.reopenOnboarding = reopenOnboarding
        self.closed = closed
        self.contentSizeChanged = contentSizeChanged
        _collection = State(initialValue: collection)
        _viewedModes = State(initialValue: [collection])
    }

    private var activeTone: OneClipTone {
        collection ? .collection : .single
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            OneClipHeading(title: "OneClipの使い方",
                           systemName: collection ? "square.stack" : "viewfinder",
                           tone: activeTone)

            VStack(alignment: .leading, spacing: 10) {
                Picker("撮影の使い方", selection: $collection) {
                    Text("範囲をコピー").tag(false)
                    Text("集めてコピー").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 10) {
                    Text(collection ? "集めて、一枚に" : "ドラッグして、離すだけ")
                        .font(.title3.weight(.semibold))
                    Text(collection
                         ? "1つの画面内で範囲を選び、最大4枚を追加します。"
                         : "1つの画面内で範囲を選択。離すとコピー・保存します。")
                    CaptureUsageDiagram(collection: collection)
                        .frame(height: 82)
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                    if collection {
                        Text("撮影順に並ぶ完成画像を確認し、最後に「コピー」でコピー・保存します。")
                    }
                    Label("撮影後の小画像から注釈を追加できます。", systemImage: "text.bubble")
                        .foregroundStyle(.secondary)
                    if !collection {
                        Label("「範囲を録画…」は停止後の編集画面でカット・分割して保存できます。", systemImage: "record.circle")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .oneClipCard(padding: 18)
            }

            VStack(alignment: .leading, spacing: 10) {
                noticeRow(systemName: "menubar.rectangle",
                          text: "メニューバーから撮影。キーの変更は「設定…」へ。")
                noticeRow(systemName: "doc.on.clipboard",
                          text: collection
                          ? "収集中はクリップボードを変更しません。最後の「コピー」で置き換えます。"
                          : "確定すると、今のクリップボードを置き換えます。")
                noticeRow(systemName: "internaldrive",
                          text: "画像はこのMacに自動保存され、終了・ロック後も残ります。保存期限はありません。")
            }

            VStack(alignment: .leading, spacing: 10) {
                Divider()
                DisclosureGroup(collection ? "操作と素材の扱い" : "キーボードでの操作",
                                isExpanded: $showsOperationDetails) {
                    operationDetails.padding(.top, 8)
                }
                Divider()
                CaptureDataNotice(title: "保存・権限の詳細", includesPermissionNotice: true,
                                  contentSizeChanged: contentSizeChanged)
            }
            .font(.callout)

            Divider()

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Button("初回ガイドをもう一度見る…", action: reopenOnboarding)
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                Spacer(minLength: 0)
                Button("わかりました") { closed(viewedModes.union([collection])) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(activeTone.color(for: colorScheme))
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
        .oneClipWindow().frame(width: 500, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: collection) { _, value in
            viewedModes.insert(value)
            contentSizeChanged()
        }
        .onChange(of: showsOperationDetails) { _, _ in contentSizeChanged() }
    }

    private func noticeRow(systemName: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemName)
                .foregroundStyle(.secondary)
                .frame(width: 18, alignment: .center)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(text)
                .font(.callout)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var operationDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("矢印で範囲を作成・移動し、Shift + 矢印で大きさを変えます。Enterで確定、Escapeで取り消せます。")
            if !collection {
                Text("録画の編集画面：Spaceで再生・停止、←→で1フレーム、Shift + ←→で1秒、I／Oで始点・終点、Sで分割、Deleteで区間の削除、⌘Sで保存してコピーします。")
            }
            if collection {
                Text("範囲を選ぶと素材が追加されます。別のアプリを操作しながら集められます。")
                Text("取り直しは、新しい範囲を確認してから差し替えます。途中で取り消すと旧素材を残します。")
                Text("収集パネルを閉じても素材は残ります。未コピーの素材・変更の破棄や、未コピー画像を残して終了する時は確認します。")
                Text("スリープ・ロック・ユーザー切替・画面構成変更では素材を破棄します。保存済みの完成画像は残ります。")
            }
        }
        .font(.callout).foregroundStyle(.secondary).lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A schematic made entirely from shapes; it never reads a screen or a captured image.
private struct CaptureUsageDiagram: View {
    let collection: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var accent: Color { (collection ? OneClipTone.collection : .single).color(for: colorScheme) }
    private var outline: Color { .primary.opacity(contrast == .increased ? 0.65 : 0.25) }

    var body: some View {
        HStack(spacing: 20) {
            if collection {
                HStack(alignment: .center, spacing: 6) {
                    ForEach(1..<4) { number in
                        VStack(spacing: 5) {
                            Text("\(number)").font(.caption2.monospacedDigit())
                            RoundedRectangle(cornerRadius: 2, style: .continuous).fill(accent.opacity(0.35))
                                .frame(width: 21, height: CGFloat(12 + number * 4))
                        }
                        .padding(7)
                        .frame(width: 38, height: 60)
                        .background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(outline))
                    }
                }
            } else {
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.035))
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(0..<3) { index in
                            Capsule().fill(Color.primary.opacity(0.14))
                                .frame(width: CGFloat(95 - index * 12), height: 5)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).padding(14)
                    Rectangle().fill(accent.opacity(0.12))
                        .frame(width: 83, height: 46)
                        .overlay(Rectangle().stroke(accent, style: StrokeStyle(lineWidth: 2, dash: [5, 4])))
                        .padding(.trailing, 15).padding(.bottom, 12)
                    Image(systemName: "cursorarrow").font(.system(size: 20))
                        .foregroundStyle(Color.primary).padding(.trailing, 4).padding(.bottom, 1)
                }
                .frame(width: 146, height: 78)
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(outline))
            }

            Image(systemName: "arrow.right").font(.system(size: 18, weight: .medium))
                .foregroundStyle(.secondary)

            ZStack {
                Image(systemName: "clipboard").font(.system(size: 66, weight: .ultraLight))
                    .foregroundStyle(outline)
                VStack(spacing: 3) {
                    ForEach(0..<(collection ? 3 : 1), id: \.self) { _ in
                        Rectangle().fill(accent.opacity(0.25))
                            .frame(width: 25, height: collection ? 11 : 30)
                    }
                }
                .padding(.top, 7)
            }
            .frame(width: 64, height: 78)
        }
    }
}
