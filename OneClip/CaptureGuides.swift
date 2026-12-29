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
    func showUsageGuide() {
        if usageGuideWindow?.isVisible == true {
            show(usageGuideWindow)
            return
        }
        let replacingOnboarding = onboardingWindow?.isVisible == true
        guard !captureEntryBlocked || usageGuideWindow?.isVisible == true || replacingOnboarding,
              coordinator?.isWorking != true, collectionCoordinator?.isWorking != true,
              coordinator?.phase != .selecting, coordinator?.phase != .permission,
              collectionCoordinator?.phase != .selecting, collectionCoordinator?.phase != .permission else { return }
        if replacingOnboarding {
            CapturePreferences.shared.recordOnboardingFinished()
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
        usageGuideWindow?.contentView = NSHostingView(rootView: CaptureUsageGuideView(
            collection: false,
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

/// 初回の案内を見ていない場合だけ使う、短い撮影前の案内。
private struct CaptureGuideInstructions: View {
    let collection: Bool
    var body: some View {
        CaptureSteps(collection: collection)
        VStack(alignment: .leading, spacing: 10) {
            if collection {
                Label("最大4枚。「コピー」を押すまでコピー内容は変わりません。", systemImage: "square.stack")
                Label("スリープ・ロック・ユーザー切替・画面の接続変更で、集めた画像は消えます。", systemImage: "exclamationmark.triangle")
            } else {
                Label("指を離すと、今のコピー内容を置き換えます。", systemImage: "doc.on.doc")
                Label("矢印で移動、Shift＋矢印でサイズ変更。Return で決定、Esc で取消。", systemImage: "keyboard")
            }
            Label("コピーした画像はこのMacに自動保存され、終了後も残ります。", systemImage: "internaldrive")
        }
        .font(.callout).fixedSize(horizontal: false, vertical: true)
    }
}

/// Shared, optional detail for settings and the first-use/reviewable guide.
/// Expanding this explanation does not change capture, save, or acknowledgement policy.
struct CaptureDataNotice: View {
    var isActionDisabled = false
    var title = "保存とデータの扱い"
    var includesPermissionNotice = false
    var showsFolderButton = true
    var contentSizeChanged: () -> Void = {}
    @ObservedObject private var preferences = CapturePreferences.shared
    @ObservedObject private var result = CaptureResultController.shared
    @ObservedObject private var annotation = CaptureAnnotationController.shared
    @State private var showsDetails = false

    var body: some View {
        DisclosureGroup(title, isExpanded: $showsDetails) {
            VStack(alignment: .leading, spacing: 10) {
                if includesPermissionNotice {
                    Text("撮影に必要な場合だけ、画面収録の許可をお願いします。")
                }
                Text("撮った画像、コメントを付けた画像、「プレビュー」アプリ用の編集コピーは、アプリを終了したりロックしたりしても残ります。自動では消しません。")
                Text("保存先はOneClip専用のフォルダです。要らない画像は、保存フォルダで自分で消してください。")
                if showsFolderButton {
                    Button("保存フォルダを開く") { result.openFolder() }
                        .disabled(isActionDisabled)
                }
                if UnreleasedFeatures.isVisible { PostLatestImageMenu(destinations: preferences.postDestinations,
                    disabled: isActionDisabled || result.latestURL == nil || result.isSaving
                        || result.hasPendingSave || annotation.blocksCapture) }
                Text("コメントや囲みは、説明するための機能です。写った大事な情報を隠すことはできず、元の画像も残ります。")
                Text("画像やコメントをインターネットへ送ることはなく、選んだ範囲や集めた画像の記録も残しません。コピーした後の画像は、貼り付け先や「プレビュー」アプリの扱いに従います。")
                Link("プライバシーポリシー", destination: URL(string: "https://github.com/TaigaShinohara/OneClip/blob/main/PRIVACY.md")!)
                    .disabled(isActionDisabled)
            }
            .foregroundStyle(OneClipSecondary()).lineSpacing(3)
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
    private var tone: OneClipTone { collection ? .collection : .single }

    var body: some View {
        VStack(alignment: .leading, spacing: YohakuDimens.sectionGap) {
            OneClipHeading(title: collection ? "集めてコピー" : "範囲をコピー",
                           systemName: collection ? "square.stack" : "viewfinder", tone: tone)
            CaptureGuideInstructions(collection: collection)
            HStack {
                Button("やめる", action: cancelled).keyboardShortcut(.cancelAction)
                Spacer()
                Button(collection ? "最初の範囲を選ぶ" : "範囲を選ぶ", systemImage: "viewfinder", action: started)
                    .keyboardShortcut(.defaultAction).buttonStyle(OneClipPrimary())
            }
            .oneClipActions()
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
                Picker("使い方の種類", selection: $collection) {
                    Text("範囲をコピー").tag(false)
                    Text("集めてコピー").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)

                VStack(alignment: .leading, spacing: 10) {
                    Text(collection
                         ? "最大4枚を並べて「コピー」を押します。"
                         : "ドラッグで囲み、指を離すとコピーします。")
                    CaptureUsageDiagram(collection: collection)
                        .frame(height: 82)
                        .frame(maxWidth: .infinity)
                        .accessibilityHidden(true)
                    Label("右下の小窓で範囲やコメントを追加。閉じた後はメニューから。", systemImage: "text.bubble")
                        .foregroundStyle(OneClipSecondary())
                    if !collection && UnreleasedFeatures.isVisible {
                        Label("「範囲を録画…」は停止後の編集画面でカット・分割して保存できます。", systemImage: "record.circle")
                            .foregroundStyle(OneClipSecondary())
                    }
                }
                .font(.callout)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .oneClipCard()
            }

            VStack(alignment: .leading, spacing: 10) {
                noticeRow(systemName: "menubar.rectangle",
                          text: "メニューバーの OneClip から撮影")
                noticeRow(systemName: "doc.on.clipboard",
                          text: collection
                          ? "「コピー」でコピー内容を置き換えます。"
                          : "決定するとコピー内容を置き換えます。")
                noticeRow(systemName: "internaldrive",
                          text: "このMacに自動保存。終了後も残ります。")
            }

            VStack(alignment: .leading, spacing: 10) {
                DisclosureGroup(collection ? "集めた画像の扱い" : "キーボードでの操作",
                                isExpanded: $showsOperationDetails) {
                    operationDetails.padding(.top, 8)
                }
                CaptureDataNotice(title: "保存と許可の詳しい説明", includesPermissionNotice: true,
                                  contentSizeChanged: contentSizeChanged)
            }
            .font(.callout)


            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Button("はじめの案内をもう一度見る…", action: reopenOnboarding)
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                Spacer(minLength: 0)
                Button("閉じる") { closed(viewedModes.union([collection])) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(OneClipPrimary())
            }
            .oneClipActions()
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
                .foregroundStyle(OneClipSecondary())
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
            Text("矢印のキーで範囲を作って動かし、Shiftを押しながら矢印で大きさを変えます。Enterで決定、Escで取り消せます。")
            if !collection && UnreleasedFeatures.isVisible {
                Text("録画の編集画面：Spaceで再生・停止、←→で1フレーム、Shift + ←→で1秒、I／Oで始点・終点、Sで分割、Deleteで区間の削除、⌘Sで保存してコピーします。")
            }
            if collection {
                Text("範囲を選ぶたびに、画像が1枚ずつ集まります。ほかのアプリを操作しながら集められます。")
                Text("↑↓で並び順を入れ替えられます。撮り直しは、新しい画像を見比べてから差し替えます。")
                Text("パネルを閉じても、集めた画像は残ります。集め直しや全削除は「その他」から選べます。未コピーの画像やコピー後の変更がある場合は、消す前に確認します。")
                Text("スリープ・ロック・ユーザーの切り替え・ディスプレイの接続や設定の変更があると、集めた画像は消えます（安全のため、画面の内容を残さない仕組みです）。コピーして保存した画像は残ります。")
            }
        }
        .font(.callout).foregroundStyle(OneClipSecondary()).lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A schematic made entirely from shapes; it never reads a screen or a captured image.
private struct CaptureUsageDiagram: View {
    let collection: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private var accent: Color { colorScheme.yohaku.ink }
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
                .foregroundStyle(OneClipSecondary())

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
