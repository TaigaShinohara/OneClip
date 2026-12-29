import AppKit
import SwiftUI

/// ツールバーのツール。並び順が数字キー（左から1、2、3…）の割り当てになる。
/// ツールを足す時はこの配列に追加するだけで、ボタンと数字キーの両方へ反映される。
enum EditorTool {
    struct Item {
        let kind: CaptureAnnotation.Kind?; let title: String; let symbol: String
        /// 注釈ではなくトリミング枠を開くツール。
        var isCrop = false
    }
    static let all: [Item] = [
        Item(kind: nil, title: "選択", symbol: "cursorarrow"),
        Item(kind: .comment, title: "コメント", symbol: "text.bubble"),
        Item(kind: .rectangle, title: "四角囲み", symbol: "rectangle"),
        Item(kind: .freehand, title: "手書き囲み", symbol: "scribble"),
        Item(kind: .number, title: "番号", symbol: "number.circle"),
        Item(kind: nil, title: "トリミング", symbol: "crop", isCrop: true),
    ]

    /// 修飾キーなしの数字キー1〜9に対応するツール。範囲外はnil。
    static func item(forKey characters: String?) -> Item? {
        guard let characters, characters.count == 1, let digit = Int(characters),
              digit >= 1, digit <= 9, digit <= all.count else { return nil }
        return all[digit - 1]
    }
}

/// A single annotation document; the canvas and export share the pixel renderer.
struct CaptureAnnotationEditorView: View {
    @ObservedObject var controller: CaptureAnnotationController
    /// 画像1pxを画面1pxで表示する状態を100%とする。nilは全体表示。
    @State private var zoomPercent: Int?
    @State private var fitPercent: Int?
    @State private var showPrivacyNotice = false
    private static let zoomChoices = [25, 50, 75, 100, 150, 200, 400]
    @FocusState private var commentFocused: Bool
    @AccessibilityFocusState(for: .voiceOver) private var spokenCommentFocus: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let preview = controller.commentPreview
        VStack(spacing: 0) {
            toolbar
            Divider()
            workspace(preview)
            Divider()
            footer(preview)
        }
        .frame(minWidth: 740, minHeight: 480)
        .disabled(controller.interactionBlocked())
        .oneClipGround()
        // 超過文字数が打鍵ごとに変わっても読み上げを繰り返さない。
        .onChange(of: preview.error != nil) { _, invalid in
            if invalid, let error = preview.error { Self.announce(error) }
        }
        .onChange(of: controller.commentFocusRequest) { _, request in
            // メニューやツールボタンのフォーカス処理が終わり、本文欄が表示されてから移す。
            let canvasRequest = controller.canvasFocusRequest
            DispatchQueue.main.async {
                guard controller.isOpen, !controller.isWorking, canEditComment,
                      !controller.editingOnCanvas, controller.commentFocusRequest == request,
                      controller.canvasFocusRequest == canvasRequest else { return }
                commentFocused = true
                if NSWorkspace.shared.isVoiceOverEnabled { spokenCommentFocus = true }
            }
        }
        .onChange(of: controller.isOpen) { _, open in
            if !open { commentFocused = false }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            toolGroup.labelStyle(.titleAndIcon)
                .disabled(controller.isCropping)
            Spacer(minLength: 12)
            editorButton { controller.undo(); controller.requestCanvasFocus() } label: { Image(systemName: "arrow.uturn.backward").frame(width: 28, height: 30).contentShape(Rectangle()) }
                .disabled(!controller.canUndo || controller.isWorking)
                .help("元に戻す（⌘Z）").accessibilityLabel("元に戻す")
            editorButton { controller.redo(); controller.requestCanvasFocus() } label: { Image(systemName: "arrow.uturn.forward").frame(width: 28, height: 30).contentShape(Rectangle()) }
                .disabled(!controller.canRedo || controller.isWorking)
                .help("やり直す（⇧⌘Z）").accessibilityLabel("やり直す")
            Button { showPrivacyNotice.toggle() } label: { Image(systemName: "info.circle").frame(width: 28, height: 30).contentShape(Rectangle()) }
                .buttonStyle(.borderless)
                .help("原本と機密情報についての注意")
                .accessibilityLabel("原本と機密情報についての注意")
                .popover(isPresented: $showPrivacyNotice, arrowEdge: .bottom) {
                    Text("原本は残ります。コメントや囲みで、写った機密情報を隠すことはできません。")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                        .frame(width: 260).padding(12)
                }
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private var toolGroup: some View {
        HStack(spacing: 4) {
            ForEach(Array(EditorTool.all.enumerated()), id: \.offset) { index, item in
                if item.isCrop {
                    cropButton(item, number: index + 1)
                } else {
                    toolButton(item.kind, title: item.title, symbol: item.symbol, number: index + 1)
                }
            }
        }
        .fixedSize()
        .buttonStyle(.plain)
    }

    private func toolLabel(_ title: String, symbol: String, selected: Bool) -> some View {
        Label(title, systemImage: symbol)
            .font(.callout.weight(.medium))
            .foregroundStyle(selected ? scheme.yohaku.onAccent : scheme.yohaku.ink)
            .padding(.horizontal, 8)
            .frame(minWidth: 32, minHeight: 30)
            .contentShape(Rectangle())
            .background {
                Capsule()
                    .fill(scheme.yohaku.accent)
                    .opacity(selected ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
            }
            .accessibilityLabel(title)
    }

    private var colorPalette: some View {
        HStack(spacing: 6) {
            ForEach(AnnotationColor.presets, id: \.displayName) { color in
                Button {
                    controller.setColor(color)
                    if !canEditComment { controller.requestCanvasFocus() }
                } label: { swatch(color, selected: controller.selectedColor == color) }
                .buttonStyle(.plain)
                .help(color.displayName)
                .accessibilityLabel(color.displayName)
                .accessibilityAddTraits(controller.selectedColor == color ? .isSelected : [])
            }
            customSwatch
        }
    }

    private func swatch(_ color: AnnotationColor, selected: Bool) -> some View {
        ZStack {
            Circle().fill(Color(cgColor: color.cgColor)).frame(width: 18, height: 18)
            Circle().strokeBorder(Color.gray.opacity(0.5), lineWidth: 1).frame(width: 18, height: 18)
            if selected {
                Circle().strokeBorder(Color.primary, lineWidth: 2.5).frame(width: 24, height: 24)
            }
        }
        .frame(width: 24, height: 24)
    }

    /// 丸い見本を押すとシステムの色パネルが開く。選んだ色はそのまま注釈へ適用する。
    private var customSwatch: some View {
        let selected = controller.selectedColor.isCustom
        return ZStack {
            ColorPicker("カスタム", selection: Binding(
                get: { Color(cgColor: controller.customColor.cgColor) },
                set: { if let rgb = Self.rgb(from: $0) { controller.setCustomColor(rgb) } }
            ), supportsOpacity: false)
            .labelsHidden().opacity(0.02).frame(width: 24, height: 24)
            swatch(.custom(controller.customColor), selected: selected).allowsHitTesting(false)
            // 色を選ぶボタンだと分かるよう、虹色の輪とスポイトのアイコンを重ねる
            Circle()
                .strokeBorder(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center), lineWidth: 2)
                .frame(width: 18, height: 18)
                .allowsHitTesting(false)
            Image(systemName: "eyedropper")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(Color(cgColor: AnnotationColor.custom(controller.customColor).contrastColor))
                .allowsHitTesting(false)
        }
        .frame(width: 24, height: 24)
        .help("カスタム（\(controller.customColor.hexString)）")
        .accessibilityLabel("カスタム")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private static func rgb(from color: Color) -> AnnotationRGB? {
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return AnnotationRGB(red: Double(c.redComponent), green: Double(c.greenComponent), blue: Double(c.blueComponent))
    }

    private func cropButton(_ item: EditorTool.Item, number: Int) -> some View {
        editorButton {
            controller.beginCrop()
            if controller.isCropping { commentFocused = false }
        } label: {
            toolLabel(item.title, symbol: item.symbol, selected: controller.isCropping)
        }
        .disabled(!(controller.canBeginCrop || controller.isCropping))
        .accessibilityValue(controller.isCropping ? "調整中" : (controller.crop != nil ? "適用済み" : ""))
        .accessibilityHint("数字キーの\(number)でも開けます")
        .help("残す範囲を選んで切り抜きます。注釈の位置は変わりません。（\(number)）")
    }

    // クリックとショートカットは同期のまま、アクセシビリティの実行だけを次の周回へ送る。
    private func editorButton<Content: View>(role: ButtonRole? = nil, action: @escaping @MainActor () -> Void,
                                             @ViewBuilder label: () -> Content) -> some View {
        Button(role: role, action: action, label: label)
            .accessibilityAction(.default) { controller.performAfterAXPress(action) }
    }

    private func toolButton(_ kind: CaptureAnnotation.Kind?, title: String, symbol: String, number: Int) -> some View {
        editorButton {
            controller.selectTool(kind)
            if kind != .comment, controller.tool == kind, !controller.hasDraftChanges, !controller.hasMarkedComposition {
                commentFocused = false
                controller.requestCanvasFocus()
            }
        } label: {
            toolLabel(title, symbol: symbol, selected: !controller.isCropping && controller.tool == kind)
        }
        .disabled(controller.isWorking || controller.image == nil)
        .help(number <= 9 ? "\(title)（\(number)）" : title)
        .accessibilityValue(!controller.isCropping && controller.tool == kind ? "選択中" : "")
        .accessibilityHint(number <= 9 ? "数字キーの\(number)でも選べます" : "")
    }

    private func workspace(_ preview: CaptureAnnotationController.CommentPreview) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ZStack {
                if controller.image != nil {
                    CaptureAnnotationCanvas(controller: controller, notes: preview.notes, zoomPercent: zoomPercent,
                                            onFitPercent: { fitPercent = $0 })
                } else {
                    VStack(spacing: 12) {
                        if controller.isWorking || controller.isOpen { ProgressView() }
                        Text(controller.isOpen ? "画像を準備しています…" : "編集する画像はありません")
                            .foregroundStyle(OneClipSecondary())
                    }
                }
            }
            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            inspector(preview).frame(width: 224).padding(12)
        }
    }

    private var canEditComment: Bool {
        controller.pendingCommentPoint != nil || controller.selectedAnnotation?.kind == .comment
    }

    private func inspector(_ preview: CaptureAnnotationController.CommentPreview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: canEditComment ? 8 : 12) {
                if !controller.isCropping, controller.image != nil {
                    HStack {
                        Text(colorTarget).font(.callout.weight(.medium))
                        Spacer()
                        colorPalette
                    }
                    .disabled(controller.isWorking)
                    Divider()
                }
                if canEditComment {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(controller.pendingCommentPoint == nil ? "コメントを編集" : "コメントを追加", systemImage: "text.bubble").font(.headline)
                        if let error = preview.error {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.callout).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(commentHelp).font(.callout).foregroundStyle(OneClipSecondary())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if controller.pendingCommentPoint != nil {
                        positionPicker
                    }
                    if !controller.editingOnCanvas {
                        TextEditor(text: $controller.commentDraft)
                            .font(.body).focused($commentFocused)
                            .accessibilityFocused($spokenCommentFocus)
                            .frame(height: controller.pendingCommentPoint == nil ? 76 : 62).padding(6)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(scheme.yohaku.controlBorder))
                            .overlay(alignment: .topLeading) {
                                if controller.commentDraft.isEmpty {
                                    Text("コメントを入力").font(.body).foregroundStyle(OneClipSecondary())
                                        .padding(.leading, 12).padding(.top, 6)
                                        .allowsHitTesting(false).accessibilityHidden(true)
                                }
                            }
                            .disabled(!canEditComment || controller.isWorking)
                            .accessibilityLabel(controller.pendingCommentPoint == nil ? "画像に付けるコメント"
                                : "画像に付けるコメント。指す位置は" + controller.commentPositionName + "です。")
                            .accessibilityHint(Text(preview.error ?? "CommandとReturnで適用、CommandとSで入力中の文も保存してコピーします。"))
                            .onExitCommand {
                                controller.cancelEditing()
                                commentFocused = false
                            }
                    }
                    if controller.selectedAnnotation?.kind == .comment {
                        editorButton {
                            controller.focusSelectedComment(onCanvas: !controller.editingOnCanvas)
                        } label: {
                            Label(controller.editingOnCanvas ? "右欄で編集" : "画像上で編集",
                                  systemImage: controller.editingOnCanvas ? "sidebar.right" : "pencil")
                        }
                        .disabled(controller.isWorking)
                    }
                    if controller.editingOnCanvas || controller.pendingCommentPoint != nil || controller.hasDraftChanges {
                        commentActions(disabled: controller.isWorking || preview.error != nil || (!controller.editingOnCanvas && !controller.hasDraftChanges))
                    }
                }
                if controller.isCropping {
                    cropPanel
                } else if controller.hasUntouchedPlacement, let selected = controller.selectedAnnotation {
                    Label(selected.kind.editorTitle + "を仮置き中", systemImage: "pin").font(.headline)
                    Text(selected.kind == .rectangle
                         ? "枠線をドラッグして移動、四隅でサイズ変更。枠の外からドラッグして描き直せます。"
                         : "置きたい場所をクリック。ドラッグでも移動できます。")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("この位置に置く（↩）") { controller.keepPlacement() }
                        .keyboardShortcut(.return, modifiers: [])
                    Button("仮置きを取り消す（Esc）") { controller.cancelEditing() }
                    Text("仮置きのままツールを切り替えると消えます。移動・色変更・保存で確定します。")
                        .font(.callout).foregroundStyle(OneClipSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                } else if let selected = controller.selectedAnnotation {
                    if selected.kind != .comment {
                        Label(selected.kind.editorTitle + "を選択中", systemImage: "checkmark.circle").font(.headline)
                        Text(selectionHelp(selected.kind))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !controller.hasDraftChanges && !controller.editingOnCanvas {
                        editorButton(role: .destructive) {
                            controller.deleteSelected()
                            controller.requestCanvasFocus()
                        } label: { Text("選択した注釈を削除") }
                        .disabled(controller.isWorking)
                    }
                } else if !canEditComment, controller.image != nil {
                    Label(toolTitle, systemImage: "cursorarrow.click").font(.headline)
                    Text(toolHelp).fixedSize(horizontal: false, vertical: true)
                    if controller.tool == .comment { positionPicker }
                }
                if let image = controller.image, !controller.isCropping {
                    if !controller.annotations.isEmpty && !controller.hasUntouchedPlacement &&
                        (controller.annotations.count > 1 || controller.selectedID == nil) {
                        keyboardActions.disabled(preview.error != nil)
                    }
                    if !canEditComment {
                        if controller.crop != nil { cropAppliedPanel }
                        Text(sizeText(image))
                            .font(.caption.monospacedDigit()).foregroundStyle(OneClipSecondary())
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.automatic)
    }

    private var colorTarget: String {
        if controller.pendingCommentPoint != nil { return "コメントの色" }
        if controller.selectedID != nil && (controller.tool == nil || controller.hasUntouchedPlacement) {
            return "選択中の色"
        }
        return "次の注釈の色"
    }

    private var positionPicker: some View {
        Picker("指す位置", selection: Binding(
            get: { controller.commentPosition },
            set: { if let position = $0 { controller.placeComment(at: position) } }
        )) {
            if controller.commentPosition == nil {
                Text(controller.pendingCommentPoint == nil ? "位置を選ぶ" : controller.commentPositionName).tag(CaptureAnnotationController.CommentPosition?.none)
                Divider()
            }
            ForEach(CaptureAnnotationController.CommentPosition.allCases, id: \.self) { position in
                Text(position.title).tag(Optional(position))
            }
        }
        .pickerStyle(.menu)
        .disabled(controller.isWorking)
        .accessibilityHint("選んだ場所に吹き出しの先端を移します。")
    }

    private func commentActions(disabled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            editorButton { controller.applyComment() } label: {
                HStack(spacing: 8) {
                    Label("コメントを適用", systemImage: "checkmark")
                    Spacer(minLength: 0)
                    HStack(spacing: 3) {
                        keyCap("⌘")
                        keyCap("↩")
                    }
                    .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity)
            }
                .buttonStyle(OneClipPrimary())
                .controlSize(.large)
                .keyboardShortcut(.return, modifiers: .control)
                .help("コメントを適用（⌘Return または ⌃Return）")
                .disabled(disabled)
                .background {
                    Button("") { controller.applyComment() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(disabled)
                        .opacity(0).frame(width: 0, height: 0)
                        .accessibilityHidden(true)
                }
            if !disabled {
                editorButton { controller.applyComment(addAnother: true) } label: {
                    HStack {
                        Label("適用して次を追加", systemImage: "plus.bubble")
                        Text("⇧⌘↩").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }
                    .accessibilityHint("Shift、Command、Returnで続けて追加")
                    .help("適用して次の吹き出しへ（⇧⌘Return）")
            }
            editorButton {
                controller.cancelEditing()
                commentFocused = false
            } label: { Text("入力を取り消す") }
            .disabled(!canEditComment || controller.isWorking)
        }
    }

    private func sizeText(_ image: M0ImageAsset) -> String {
        let original = "\(image.image.width) × \(image.image.height) px"
        guard let out = controller.outputPixelSize, controller.crop != nil else { return original }
        return "元 " + original + "\n出力 \(Int(out.width)) × \(Int(out.height)) px"
    }

    private var cropPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("トリミング中", systemImage: "crop").font(.headline)
            Text("角や辺をドラッグしてサイズ変更、内側をドラッグして移動。")
                .font(.callout).foregroundStyle(OneClipSecondary()).fixedSize(horizontal: false, vertical: true)
            if let size = controller.cropDraftPixelSize {
                Text("\(Int(size.width)) × \(Int(size.height)) px")
                    .font(.callout.monospacedDigit())
            }
            Button { controller.applyCrop() } label: {
                HStack(spacing: 8) {
                    Text("切り抜きを適用"); Spacer(minLength: 0); keyCap("↩").accessibilityHidden(true)
                }.frame(maxWidth: .infinity)
            }
            .buttonStyle(OneClipPrimary()).controlSize(.large)
            .help("この範囲に切り抜く（Return）")
            Button("取り消す（Esc）") { controller.cancelCrop() }
                .help("トリミングの調整をやめる（Esc）")
        }
    }

    private var cropAppliedPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("トリミング済み", systemImage: "crop").font(.callout.weight(.medium))
            Text("暗い部分は保存・コピーされません。元に戻す（⌘Z）でも戻せます。")
                .font(.caption).foregroundStyle(OneClipSecondary()).fixedSize(horizontal: false, vertical: true)
            Button("トリミングを解除") { controller.resetCrop() }
                .disabled(controller.isWorking)
        }
    }

    private func keyCap(_ symbol: String) -> some View {
        Text(symbol)
            .font(.callout.weight(.semibold))
            .frame(minWidth: 20, minHeight: 18)
            .background(scheme.yohaku.onAccent.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(scheme.yohaku.onAccent.opacity(0.45)))
    }

    private var keyboardActions: some View {
        HStack {
            editorButton { controller.selectAdjacent(-1) } label: { Label("前へ", systemImage: "chevron.left") }
                .keyboardShortcut("[", modifiers: .command)
                .accessibilityLabel("前の注釈を選択").help("前の注釈を選択（⌘[）")
                .disabled(controller.annotations.isEmpty || controller.isWorking)
            Text(controller.selectedPosition)
                .font(.caption.monospacedDigit())
                .accessibilityLabel("注釈 \(controller.selectedPosition)")
            editorButton { controller.selectAdjacent(1) } label: { Label("次へ", systemImage: "chevron.right") }
                .keyboardShortcut("]", modifiers: .command)
                .accessibilityLabel("次の注釈を選択").help("次の注釈を選択（⌘]）")
                .disabled(controller.annotations.isEmpty || controller.isWorking)
        }
        .font(.callout)
    }

    private var commentHelp: String {
        if controller.editingOnCanvas { return "Return で改行、Esc で取消。右欄に移ると仕上がりを確認できます。" }
        if controller.pendingCommentPoint != nil {
            return "メニューで選ぶか画像をクリック。"
        }
        if controller.hasDraftChanges { return "変更をプレビュー中です。保存すると変更も反映されます。" }
        return "ダブルクリックか Return で画像上で編集。丸印をドラッグで移動。"
    }

    private var toolTitle: String {
        if let tool = controller.tool { return tool.editorTitle }
        return controller.annotations.isEmpty ? "画像に書き込む" : "注釈を選択"
    }

    private var toolHelp: String {
        switch controller.tool {
        case .comment: return "次の位置を選ぶか、画像をクリックしてください。"
        case .rectangle: return "画像をドラッグして囲みます。"
        case .freehand: return "画像をドラッグして線を描きます。"
        case .number: return "クリックするたびに番号を追加します。"
        case nil: return controller.annotations.isEmpty
            ? "「コメント」を選び、メニューか画像のクリックで指す位置を決めます。"
            : "画像の文字や線をクリックすると、位置や色を変えられます。"
        }
    }

    private func selectionHelp(_ kind: CaptureAnnotation.Kind) -> String {
        if controller.tool == .number { return "クリックで次の番号を追加。「選択」に戻ると位置や色を変えられます。" }
        return kind == .rectangle ? "枠線をドラッグして移動、四隅でサイズ変更。" : "ドラッグか矢印キーで移動できます。"
    }

    /// 保存・コピーの結果を VoiceOver に読み上げさせる（画面の文言だけでは通知されないため）。
    private static func announce(_ text: String) {
        guard !text.isEmpty else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func footer(_ preview: CaptureAnnotationController.CommentPreview) -> some View {
        let active = controller.pendingCommentPoint != nil
            ? (controller.hasDraftChanges && preview.error == nil ? preview.notes.last : nil)
            : preview.notes.first { $0.id == controller.selectedID }
        let clipped = active.map(controller.extendsBeyondCrop) ?? false
        let warning = "注釈のうち暗い部分は保存されません。"
        let status = clipped && controller.canExport
            ? (controller.statusText.isEmpty ? warning : controller.editorMessage + " " + warning)
            : controller.editorMessage
        let includesDraft = controller.hasDraftChanges && preview.error == nil && controller.canExport
            && controller.statusText.isEmpty && !clipped
        let message = includesDraft ? "入力中の文も含めて別のPNGに保存します。原本は残ります。" : status
        return HStack(spacing: 16) {
            Picker("表示倍率", selection: $zoomPercent) {
                Text(fitPercent.map { "全体（\($0)%）" } ?? "全体").tag(Int?.none)
                Divider()
                ForEach(Self.zoomChoices, id: \.self) { Text("\($0)%").tag(Int?.some($0)) }
            }
            .pickerStyle(.menu).fixedSize()
            .help("100%は画像1pxを画面1pxで表示します。保存・コピーする画素数は変わりません。")
            .disabled(controller.image == nil || controller.isWorking)
            VStack(alignment: .leading, spacing: 3) {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                    .onChange(of: message) { _, text in Self.announce(text) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if controller.isWorking { ProgressView().controlSize(.small) }
            editorButton { _ = controller.requestClose() } label: { Text("閉じる") }
                .disabled(controller.isWorking || controller.isCropping)
            editorButton { controller.saveAndCopy() } label: { Label("保存してコピー", systemImage: "doc.on.doc") }
                .buttonStyle(OneClipPrimary()).oneClipActions().disabled(!controller.canExport || controller.isWorking || preview.error != nil)
                .keyboardShortcut("s", modifiers: .command)
                .help("注釈を焼き込んだPNGを別に保存してコピーします（⌘S）。原本は残ります。")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }
}

@MainActor
private struct CaptureAnnotationCanvas: NSViewRepresentable {
    @ObservedObject var controller: CaptureAnnotationController
    let notes: [CaptureAnnotation]
    let zoomPercent: Int?
    let onFitPercent: (Int) -> Void

    func makeNSView(context: Context) -> AnnotationScrollView {
        let scroll = AnnotationScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .underPageBackgroundColor
        let canvas = AnnotationCanvasView()
        canvas.controller = controller
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.image)
        scroll.documentView = canvas
        return scroll
    }

    func updateNSView(_ scroll: AnnotationScrollView, context: Context) {
        guard let canvas = scroll.documentView as? AnnotationCanvasView else { return }
        canvas.controller = controller
        canvas.onFitPercent = onFitPercent
        let zoomChanged = canvas.zoomPercent != zoomPercent
        if zoomChanged {
            canvas.zoomPercent = zoomPercent
            scroll.contentView.scroll(to: .zero)
        }
        canvas.cancelGestureIfUnavailable()
        canvas.setAccessibilityLabel("注釈を付ける画像。" + controller.canvasDescription)
        if canvas.focusRequest != controller.canvasFocusRequest {
            canvas.focusRequest = controller.canvasFocusRequest
            // SwiftUIが本文欄を閉じ終えてから入力先を移す。
            let revision = controller.commentFocusRequest
            DispatchQueue.main.async { [weak canvas] in
                guard let canvas, let document = canvas.controller, document.isOpen,
                      document.commentFocusRequest == revision, !document.editingOnCanvas,
                      !document.hasMarkedComposition else { return }
                canvas.window?.makeFirstResponder(canvas)
            }
        }
        let currentImageID = controller.image.map { ObjectIdentifier($0.image) }
        let layoutChanged = zoomChanged || canvas.lastImageID != currentImageID
        canvas.syncBlurredBackdrop(for: controller.image?.image)
        if layoutChanged {
            canvas.lastImageID = currentImageID
            scroll.needsLayout = true
            scroll.layoutSubtreeIfNeeded()
        }
        let renderState = AnnotationCanvasView.RenderState(
            imageID: currentImageID, zoomPercent: zoomPercent, annotations: notes,
            selectedID: controller.selectedID, pendingCommentPoint: controller.pendingCommentPoint,
            isCropping: controller.isCropping, crop: controller.crop, cropDraft: controller.cropDraft,
            isOpen: controller.isOpen, isWorking: controller.isWorking
        )
        if canvas.lastRenderState != renderState {
            canvas.lastRenderState = renderState
            canvas.needsDisplay = true
        }
        canvas.syncCommentEditor()
        canvas.revealNewSelection()
        let cursorState = AnnotationCanvasView.CursorState(
            isOpen: controller.isOpen, isWorking: controller.isWorking,
            isCropping: controller.isCropping, tool: controller.tool
        )
        if canvas.lastCursorState != cursorState {
            canvas.lastCursorState = cursorState
            canvas.window?.invalidateCursorRects(for: canvas)
        }
    }

    static func dismantleNSView(_ scroll: AnnotationScrollView, coordinator: ()) {
        if let canvas = scroll.documentView as? AnnotationCanvasView {
            canvas.finishGesture()
            canvas.removeCommentEditor()
            canvas.syncBlurredBackdrop(for: nil)
            canvas.controller = nil
        }
        scroll.documentView = nil
    }
}

@MainActor
private final class AnnotationScrollView: NSScrollView {
    override func layout() {
        super.layout()
        updateCanvasLayout()
    }

    override func tile() {
        super.tile()
        updateCanvasLayout()
    }

    override func reflectScrolledClipView(_ cView: NSClipView) {
        super.reflectScrolledClipView(cView)
        updateCanvasLayout()
    }

    private func updateCanvasLayout() {
        guard let canvas = documentView as? AnnotationCanvasView else { return }
        let size = contentView.bounds.size
        if size.width > 0 && size.height > 0 {
            canvas.viewportSize = size
            canvas.resizeCanvas()
        }
    }
}

/// A flipped, top-left canvas that never owns an image outside its controller.
@MainActor
private final class AnnotationCanvasView: NSView, NSMenuItemValidation, NSTextViewDelegate {
    struct RenderState: Equatable {
        let imageID: ObjectIdentifier?
        let zoomPercent: Int?
        let annotations: [CaptureAnnotation]
        let selectedID: UUID?
        let pendingCommentPoint: CGPoint?
        let isCropping: Bool
        let crop: CGRect?
        let cropDraft: CGRect
        let isOpen: Bool
        let isWorking: Bool
    }
    struct CursorState: Equatable {
        let isOpen: Bool
        let isWorking: Bool
        let isCropping: Bool
        let tool: CaptureAnnotation.Kind?
    }
    weak var controller: CaptureAnnotationController?
    var zoomPercent: Int?
    var onFitPercent: ((Int) -> Void)?
    var lastImageID: ObjectIdentifier?
    var lastRenderState: RenderState?
    var lastCursorState: CursorState?
    private var blurredBackdropID: ObjectIdentifier?
    private var blurredBackdrop: CGImage?
    private var reportedFitPercent: Int?
    var focusRequest = 0
    var viewportSize = CGSize(width: 480, height: 360)
    private var zoom: CGFloat = 1

    /// 原画像が変わったとき・失効したときに即座にぼかしキャッシュを破棄する。
    func syncBlurredBackdrop(for image: CGImage?) {
        guard let image else {
            blurredBackdropID = nil
            blurredBackdrop = nil
            return
        }
        let id = ObjectIdentifier(image)
        if blurredBackdropID != id {
            blurredBackdropID = id
            blurredBackdrop = nil
        }
    }

    private func cachedBlurredBackdrop(for image: CGImage, annotations: [CaptureAnnotation]) -> CGImage? {
        guard annotations.contains(where: { $0.kind == .comment }) else { return nil }
        let id = ObjectIdentifier(image)
        if blurredBackdropID != id {
            blurredBackdropID = id
            blurredBackdrop = nil
        }
        if blurredBackdrop == nil {
            blurredBackdrop = CaptureAnnotationRenderer.makeBlurredBackdrop(for: image)
        }
        return blurredBackdrop
    }
    private var gestureStart: CGPoint?
    private var gestureEnd: CGPoint?
    private var previousPoint: CGPoint?
    private var gestureTool: CaptureAnnotation.Kind?
    private var moving = false
    private var movingTail = false
    private var draggingTail = false
    private var resizingRectAnchor: CGPoint?
    private var freehandPoints: [CGPoint] = []
    private enum CropDrag { case move, edges(left: Bool, right: Bool, top: Bool, bottom: Bool) }
    private var cropDrag: CropDrag?
    private var cropDragOrigin = CGPoint.zero
    private var cropDragRect = CGRect.zero

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private var imageSize: CGSize? {
        guard let image = controller?.image?.image else { return nil }
        return CGSize(width: image.width, height: image.height)
    }

    private var imageRect: CGRect {
        guard let imageSize else { return .zero }
        let size = CGSize(width: imageSize.width * zoom, height: imageSize.height * zoom)
        let backing = window?.backingScaleFactor ?? 1
        return CGRect(x: (max(0, (bounds.width - size.width) / 2) * backing).rounded() / backing,
                      y: (max(0, (bounds.height - size.height) / 2) * backing).rounded() / backing,
                      width: size.width, height: size.height)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        resizeCanvas()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        resizeCanvas()
    }

    func resizeCanvas() {
        guard let imageSize else { needsDisplay = true; return }
        let backing = window?.backingScaleFactor ?? 1
        let fit = min(1 / backing, max(1, viewportSize.width - 48) / imageSize.width,
                      max(1, viewportSize.height - 48) / imageSize.height)
        zoom = zoomPercent.map { CGFloat($0) / 100 / backing } ?? fit
        let percent = max(1, Int((fit * backing * 100).rounded()))
        if reportedFitPercent != percent {
            reportedFitPercent = percent
            // レイアウト中にSwiftUIの状態を変えないよう、次の周回で伝える。
            DispatchQueue.main.async { [weak self] in self?.onFitPercent?(percent) }
        }
        let size = CGSize(width: max(viewportSize.width, imageSize.width * zoom + 48),
                          height: max(viewportSize.height, imageSize.height * zoom + 48))
        if frame.size != size { setFrameSize(size) }
        positionCommentEditor()
        needsDisplay = true
    }

    private var revealedID: UUID?

    /// 拡大中も、前後の注釈へ移った時だけ対象を表示領域に戻す。
    func revealNewSelection() {
        guard let controller else { return }
        guard let note = controller.selectedAnnotation else { revealedID = nil; return }
        guard revealedID != note.id, let imageSize,
              let pixels = try? CaptureAnnotationRenderer.bounds(for: note, imageSize: imageSize) else { return }
        revealedID = note.id
        let target = CGRect(x: imageRect.minX + pixels.minX * zoom, y: imageRect.minY + pixels.minY * zoom,
                            width: pixels.width * zoom, height: pixels.height * zoom).insetBy(dx: -12, dy: -12)
        if !visibleRect.contains(target) { scrollToVisible(target) }
    }

    private var editorScroll: NSScrollView?
    private var editingID: UUID?
    private let textUndo = UndoManager()

    func undoManager(for view: NSTextView) -> UndoManager? { textUndo }

    func syncCommentEditor() {
        guard let controller, controller.editingOnCanvas, let selected = controller.selectedAnnotation,
              selected.kind == .comment, !controller.isWorking else {
            removeCommentEditor()
            return
        }
        guard editingID != selected.id else { return }
        removeCommentEditor()
        editingID = selected.id
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 220, height: 68))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        let input = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        input.isRichText = false
        input.importsGraphics = false
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.isAutomaticTextReplacementEnabled = false
        input.isAutomaticSpellingCorrectionEnabled = false
        input.isContinuousSpellCheckingEnabled = false
        input.font = .systemFont(ofSize: 15)
        input.textContainerInset = NSSize(width: 6, height: 7)
        input.autoresizingMask = [.width]
        input.isVerticallyResizable = true
        input.isHorizontallyResizable = false
        input.textContainer?.widthTracksTextView = true
        input.string = controller.commentDraft
        input.delegate = self
        input.allowsUndo = true
        input.setAccessibilityLabel("画像上のコメント本文")
        input.setAccessibilityHelp("Returnで改行、CommandとReturnで適用、CommandとSで入力中の文も保存してコピー、Escapeで取り消します。")
        scroll.documentView = input
        editorScroll = scroll
        addSubview(scroll)
        setAccessibilityElement(false)
        positionCommentEditor()
        needsDisplay = true
        DispatchQueue.main.async { [weak self, weak input] in
            guard let self, let input, self.editorScroll?.documentView === input,
                  self.controller?.editingOnCanvas == true else { return }
            self.scrollToVisible(self.editorScroll?.frame ?? .zero)
            self.window?.makeFirstResponder(input)
            input.setSelectedRange(NSRange(location: input.string.utf16.count, length: 0))
            input.scrollRangeToVisible(input.selectedRange())
        }
    }

    private func positionCommentEditor() {
        guard let scroll = editorScroll, let selected = controller?.selectedAnnotation, let imageSize,
              let origin = try? CaptureAnnotationRenderer.commentBodyOrigin(selected, imageSize: imageSize) else { return }
        let width = min(260, max(120, viewportSize.width - 32))
        let tipY = imageRect.minY + selected.start.y * imageSize.height * zoom
        let height = min(62, max(44, viewportSize.height - 32))
        let x = min(max(8, imageRect.minX + origin.x * zoom), bounds.width - width - 8)
        var y = imageRect.minY + origin.y * zoom
        if y < tipY && y + height > tipY - 12 {
            y = tipY - height - 14 >= 8 ? tipY - height - 14 : tipY + 14
        }
        y = min(max(8, y), bounds.height - height - 8)
        scroll.frame = NSRect(x: x, y: y, width: width, height: height).integral
    }

    func removeCommentEditor() {
        guard let scroll = editorScroll else { return }
        if let input = scroll.documentView as? NSTextView {
            input.delegate = nil
            input.string = ""
        }
        scroll.removeFromSuperview()
        textUndo.removeAllActions()
        editorScroll = nil
        editingID = nil
        setAccessibilityElement(true)
        needsDisplay = true
    }

    func textDidChange(_ notification: Notification) {
        guard let input = notification.object as? NSTextView, input === editorScroll?.documentView,
              let controller, controller.editingOnCanvas, controller.selectedID == editingID else { return }
        controller.commentDraft = input.string
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText(), let controller else { return false }
        switch selector {
        case #selector(NSResponder.cancelOperation(_:)): controller.cancelEditing()
        case #selector(NSResponder.insertTab(_:)): window?.selectNextKeyView(textView)
        case #selector(NSResponder.insertBacktab(_:)): window?.selectPreviousKeyView(textView)
        default: return false
        }
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let controller, let image = controller.image?.image, let imageSize,
              let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: imageRect.minX, y: imageRect.minY)
        context.scaleBy(x: zoom, y: zoom)
        context.saveGState()
        context.translateBy(x: 0, y: imageSize.height)
        context.scaleBy(x: 1, y: -1)
        // 等倍以上は画素をそのまま、縮小時は読みやすさを優先する。
        context.interpolationQuality = zoom * (window?.backingScaleFactor ?? 1) >= 0.999 ? .none : .high
        context.draw(image, in: CGRect(origin: .zero, size: imageSize))
        context.restoreGState()
        let notes = lastRenderState?.imageID == ObjectIdentifier(image)
            ? (lastRenderState?.annotations ?? controller.annotations) : controller.annotations
        let visibleNotes = editorScroll == nil ? notes : notes.filter { $0.id != controller.selectedID }
        let blurred = cachedBlurredBackdrop(for: image, annotations: visibleNotes)
        try? CaptureAnnotationRenderer.draw(visibleNotes, in: context, imageSize: imageSize,
                                              backdrop: image, blurredBackdrop: blurred)
        controller.recordImageDraw()
        drawCrop(controller, in: context, imageSize: imageSize)

        if let scroll = editorScroll, let selected = controller.selectedAnnotation {
            // 編集中の枠と先端を表示倍率に依存しない画面座標で描く。出力には含めない。
            context.saveGState()
            context.scaleBy(x: 1 / zoom, y: 1 / zoom)
            context.translateBy(x: -imageRect.minX, y: -imageRect.minY)
            let tip = CGPoint(x: imageRect.minX + selected.start.x * imageRect.width,
                              y: imageRect.minY + selected.start.y * imageRect.height)
            let body = scroll.frame.insetBy(dx: -2, dy: -2)
            let visibleTip = CaptureAnnotationRenderer.visibleCommentTip(rect: body, target: tip)
            context.addPath(CaptureAnnotationRenderer.createBubblePath(rect: body, tailTip: visibleTip))
            context.setFillColor(NSColor.textBackgroundColor.cgColor)
            context.setStrokeColor(selected.color.cgColor)
            context.setLineJoin(.round)
            context.setLineWidth(2)
            context.drawPath(using: .fillStroke)
            context.restoreGState()
        }
        context.setStrokeColor(NSColor.controlAccentColor.cgColor)
        context.setLineWidth(1.5 / zoom)
        context.setLineDash(phase: 0, lengths: [5 / zoom, 3 / zoom])
        if editorScroll == nil, let selected = notes.first(where: { $0.id == controller.selectedID }) {
            if selected.kind == .comment,
               let selection = try? CaptureAnnotationRenderer.commentSelection(selected, imageSize: imageSize) {
                context.stroke(selection.body.insetBy(dx: -3 / zoom, dy: -3 / zoom))
                let tail = draggingTail ? pixelPoint(selected.start, size: imageSize) : selection.handle
                let ring = CGRect(x: tail.x - 5 / zoom, y: tail.y - 5 / zoom, width: 10 / zoom, height: 10 / zoom)
                context.setLineDash(phase: 0, lengths: [])
                context.setStrokeColor(NSColor.white.cgColor)
                context.setLineWidth(3 / zoom)
                context.strokeEllipse(in: ring)
                context.setStrokeColor(NSColor.controlAccentColor.cgColor)
                context.setLineWidth(1.5 / zoom)
                context.strokeEllipse(in: ring)
            } else if let rect = try? CaptureAnnotationRenderer.bounds(for: selected, imageSize: imageSize) {
                context.stroke(rect.insetBy(dx: -3 / zoom, dy: -3 / zoom))
                if selected.kind == .rectangle {
                    let r = 4.5 / zoom
                    context.setLineDash(phase: 0, lengths: [])
                    context.setLineWidth(1.5 / zoom)
                    for corner in [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                                   CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)] {
                        let handle = CGRect(x: corner.x - r, y: corner.y - r, width: 2 * r, height: 2 * r)
                        context.setFillColor(NSColor.white.cgColor); context.fill(handle)
                        context.setStrokeColor(NSColor.controlAccentColor.cgColor); context.stroke(handle)
                    }
                }
            }
        }
        if let point = controller.pendingCommentPoint, notes.count == controller.annotations.count {
            let point = pixelPoint(point, size: imageSize)
            context.setLineDash(phase: 0, lengths: [])
            context.strokeEllipse(in: CGRect(x: point.x - 5 / zoom, y: point.y - 5 / zoom,
                                             width: 10 / zoom, height: 10 / zoom))
        }
        if gestureTool == .freehand, freehandPoints.count >= 2 {
            context.setLineDash(phase: 0, lengths: [])
            let path = CGMutablePath()
            let first = pixelPoint(freehandPoints[0], size: imageSize)
            path.move(to: first)
            for pt in freehandPoints.dropFirst() {
                path.addLine(to: pixelPoint(pt, size: imageSize))
            }
            context.addPath(path)
            context.setStrokeColor(controller.selectedColor.contrastColor)
            context.setLineWidth(4 / zoom)
            context.strokePath()
            context.addPath(path)
            context.setStrokeColor(controller.selectedColor.cgColor)
            context.setLineWidth(2 / zoom)
            context.strokePath()
        }
        guard let start = gestureStart, let end = gestureEnd else { return }
        let a = pixelPoint(start, size: imageSize), b = pixelPoint(end, size: imageSize)
        if gestureTool == .rectangle {
            context.setLineDash(phase: 0, lengths: [4 / zoom, 2 / zoom])
            context.setStrokeColor(controller.selectedColor.cgColor)
            context.stroke(CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                  width: abs(b.x - a.x), height: abs(b.y - a.y)))
        }
    }

    /// 切り抜き範囲の外を暗くし、調整中は枠と8つのつまみを描く。
    private func drawCrop(_ controller: CaptureAnnotationController, in context: CGContext, imageSize: CGSize) {
        let active = controller.isCropping
        guard active || controller.crop != nil else { return }
        let normalized = active ? controller.cropDraft : controller.crop!
        let rect = CGRect(x: normalized.minX * imageSize.width, y: normalized.minY * imageSize.height,
                          width: normalized.width * imageSize.width, height: normalized.height * imageSize.height)
        context.saveGState()
        context.setLineDash(phase: 0, lengths: [])
        context.setFillColor(NSColor.black.withAlphaComponent(0.5).cgColor)
        let whole = CGRect(origin: .zero, size: imageSize)
        context.addRect(whole); context.addRect(rect)
        context.fillPath(using: .evenOdd)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.5 / zoom)
        context.stroke(rect)
        if active {
            context.setStrokeColor(NSColor.controlAccentColor.cgColor)
            context.setLineWidth(1 / zoom)
            context.stroke(rect.insetBy(dx: 1 / zoom, dy: 1 / zoom))
            let r = 5 / zoom
            for p in cropHandlePoints(rect) {
                let handle = CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)
                context.setFillColor(NSColor.white.cgColor); context.fill(handle)
                context.setStrokeColor(NSColor.controlAccentColor.cgColor)
                context.setLineWidth(1.5 / zoom); context.stroke(handle)
            }
        }
        context.restoreGState()
    }

    private func cropHandlePoints(_ r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
         CGPoint(x: r.minX, y: r.midY), CGPoint(x: r.maxX, y: r.midY),
         CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
    }

    /// 画面上で約12pt以内にある辺・角をつかむ。枠の中なら移動。
    private func cropHit(_ point: CGPoint, rect: CGRect) -> CropDrag? {
        let tolerance = 12 / zoom
        let nearL = abs(point.x - rect.minX) <= tolerance, nearR = abs(point.x - rect.maxX) <= tolerance
        let nearT = abs(point.y - rect.minY) <= tolerance, nearB = abs(point.y - rect.maxY) <= tolerance
        let inX = point.x >= rect.minX - tolerance && point.x <= rect.maxX + tolerance
        let inY = point.y >= rect.minY - tolerance && point.y <= rect.maxY + tolerance
        let left = nearL && inY, right = nearR && inY && !left
        let top = nearT && inX, bottom = nearB && inX && !top
        if left || right || top || bottom { return .edges(left: left, right: right, top: top, bottom: bottom) }
        return rect.contains(point) ? .move : nil
    }

    private func cropMouseDown(_ controller: CaptureAnnotationController, _ point: CGPoint, _ imageSize: CGSize) {
        let draft = controller.cropDraft
        let rect = CGRect(x: draft.minX * imageSize.width, y: draft.minY * imageSize.height,
                          width: draft.width * imageSize.width, height: draft.height * imageSize.height)
        let pixel = pixelPoint(point, size: imageSize)
        cropDragOrigin = point
        cropDragRect = draft
        if let hit = cropHit(pixel, rect: rect) {
            cropDrag = hit
        } else {
            // 枠の外から新しく描き直す。
            cropDrag = .edges(left: false, right: true, top: false, bottom: true)
            cropDragRect = CGRect(origin: point, size: .zero)
            controller.updateCropDraft(CGRect(origin: point, size: CGSize(width: 0.001, height: 0.001)))
        }
    }

    private func cropMouseDragged(_ controller: CaptureAnnotationController, _ point: CGPoint) {
        guard let drag = cropDrag else { return }
        var r = cropDragRect
        let dx = point.x - cropDragOrigin.x, dy = point.y - cropDragOrigin.y
        switch drag {
        case .move:
            r.origin.x += dx; r.origin.y += dy
        case let .edges(left, right, top, bottom):
            // 反対側を越えたら反転して扱う。
            var x0 = r.minX, x1 = r.maxX, y0 = r.minY, y1 = r.maxY
            if left { x0 += dx }; if right { x1 += dx }
            if top { y0 += dy }; if bottom { y1 += dy }
            r = CGRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0))
        }
        controller.updateCropDraft(r)
    }

    override func resetCursorRects() {
        guard controller?.isWorking == false, controller?.isOpen == true else { return }
        let cursor: NSCursor
        if controller?.isCropping == true { cursor = ModeCursor.cursor(symbol: "crop") }
        else if let kind = controller?.tool { cursor = ModeCursor.cursor(for: kind) }
        else { cursor = .arrow }
        addCursorRect(imageRect, cursor: cursor)
    }

    private func normalizedPoint(_ event: NSEvent, clamped: Bool) -> CGPoint? {
        let point = convert(event.locationInWindow, from: nil)
        let rect = imageRect
        guard rect.width > 0, rect.height > 0, clamped || rect.contains(point) else { return nil }
        return CGPoint(x: min(1, max(0, (point.x - rect.minX) / rect.width)),
                       y: min(1, max(0, (point.y - rect.minY) / rect.height)))
    }

    private func pixelPoint(_ point: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(x: point.x * size.width, y: point.y * size.height)
    }

    /// 四角囲みの四隅ハンドルに当たった場合、対角の固定点（正規化座標）を返す。
    private func rectCornerAnchor(for annotation: CaptureAnnotation, at point: CGPoint, imageSize: CGSize) -> CGPoint? {
        guard annotation.kind == .rectangle else { return nil }
        let x0 = min(annotation.start.x, annotation.end.x), x1 = max(annotation.start.x, annotation.end.x)
        let y0 = min(annotation.start.y, annotation.end.y), y1 = max(annotation.start.y, annotation.end.y)
        let click = pixelPoint(point, size: imageSize)
        let corners: [(corner: CGPoint, opposite: CGPoint)] = [
            (CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y1)),
            (CGPoint(x: x1, y: y0), CGPoint(x: x0, y: y1)),
            (CGPoint(x: x0, y: y1), CGPoint(x: x1, y: y0)),
            (CGPoint(x: x1, y: y1), CGPoint(x: x0, y: y0))
        ]
        for item in corners {
            let px = pixelPoint(item.corner, size: imageSize)
            if hypot((click.x - px.x) * zoom, (click.y - px.y) * zoom) <= 12 {
                return item.opposite
            }
        }
        return nil
    }

    private func beginHandleDrag(_ controller: CaptureAnnotationController, at point: CGPoint) -> Bool {
        guard let selected = controller.selectedAnnotation, let imageSize else { return false }
        if selected.kind == .comment {
            let click = pixelPoint(point, size: imageSize)
            // 縮小時、丸印の当たり判定よりも本文のドラッグを優先する。
            guard let selection = try? CaptureAnnotationRenderer.commentSelection(selected, imageSize: imageSize),
                  !selection.body.contains(click) || selection.body.contains(selection.handle),
                  hypot(click.x - selection.handle.x, click.y - selection.handle.y) * zoom <= 14 else { return false }
            movingTail = true
        } else if let anchor = rectCornerAnchor(for: selected, at: point, imageSize: imageSize) {
            resizingRectAnchor = anchor
        } else {
            return false
        }
        controller.beginMove()
        needsDisplay = true
        return true
    }

    override func mouseDown(with event: NSEvent) {
        guard let controller, controller.isOpen, !controller.isWorking,
              let point = normalizedPoint(event, clamped: false) else { return }
        if let input = window?.firstResponder as? NSTextView, input.hasMarkedText() { return }
        if controller.editingOnCanvas {
            guard controller.select(at: point) else {
                window?.makeFirstResponder(editorScroll?.documentView)
                return
            }
            window?.makeFirstResponder(self)
            return
        }
        window?.makeFirstResponder(self)
        if controller.isCropping, let imageSize {
            cropMouseDown(controller, point, imageSize)
            needsDisplay = true
            return
        }
        if event.clickCount == 2, controller.tool == nil,
           controller.select(at: point), controller.selectedAnnotation?.kind == .comment {
            controller.focusSelectedComment()
            return
        }
        gestureStart = point
        gestureEnd = point
        previousPoint = point
        gestureTool = controller.tool
        if controller.tool == nil {
            if beginHandleDrag(controller, at: point) { return }
            guard controller.select(at: point) else {
                // 確定できない入力が残っている間は、旧選択をドラッグで動かさない。
                needsDisplay = true
                return
            }
            if beginHandleDrag(controller, at: point) { return }
            controller.beginMove()
            moving = true
        } else if controller.hasUntouchedPlacement, let selected = controller.selectedAnnotation, let imageSize,
                  let anchor = rectCornerAnchor(for: selected, at: point, imageSize: imageSize) {
            resizingRectAnchor = anchor
            controller.beginMove()
        } else if controller.beginMoveOfUntouchedPlacement(at: point) {
            moving = true
        } else if controller.tool == .freehand {
            freehandPoints = [point]
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        if let controller, controller.isCropping, cropDrag != nil, let point = normalizedPoint(event, clamped: true) {
            cropMouseDragged(controller, point)
            needsDisplay = true
            return
        }
        guard let controller, controller.isOpen, !controller.isWorking,
              gestureStart != nil, let point = normalizedPoint(event, clamped: true) else { return }
        if let anchor = resizingRectAnchor {
            controller.resizeSelectedRectangle(start: anchor, end: point)
        } else if movingTail, let start = gestureStart {
            if draggingTail || hypot((point.x - start.x) * imageRect.width, (point.y - start.y) * imageRect.height) >= 2 {
                draggingTail = true
                moveCommentTarget(to: point)
            }
        } else if moving, let previousPoint {
            controller.moveSelected(by: CGPoint(x: point.x - previousPoint.x, y: point.y - previousPoint.y))
        } else if gestureTool == .freehand {
            if let last = freehandPoints.last, let imageSize {
                let screenDist = hypot((point.x - last.x) * imageSize.width * zoom,
                                       (point.y - last.y) * imageSize.height * zoom)
                if screenDist >= 0.75 { freehandPoints.append(point) }
            } else {
                freehandPoints.append(point)
            }
        }
        previousPoint = point
        gestureEnd = point
        needsDisplay = true
    }

    // 丸印は指示点より内側に描く。ドラッグ後はマウスを離した位置そのものを指す。
    private func moveCommentTarget(to point: CGPoint) {
        guard let controller, let start = controller.selectedAnnotation?.start, start != point else { return }
        controller.moveSelectedTail(by: CGPoint(x: point.x - start.x, y: point.y - start.y))
    }

    override func mouseUp(with event: NSEvent) {
        if cropDrag != nil { cropDrag = nil; needsDisplay = true; return }
        guard let controller, controller.isOpen, !controller.isWorking else {
            finishGesture()
            return
        }
        if resizingRectAnchor != nil {
            controller.endMove()
            resizingRectAnchor = nil
        } else if movingTail {
            if draggingTail, let point = normalizedPoint(event, clamped: true) { moveCommentTarget(to: point) }
            controller.endMove()
            movingTail = false
        } else if !moving, gestureTool == .freehand {
            if freehandPoints.count >= 2 {
                controller.addFreehand(points: freehandPoints)
            }
            freehandPoints.removeAll()
        } else if !moving, let start = gestureStart, controller.tool == gestureTool,
                  let end = normalizedPoint(event, clamped: true) {
            controller.gesture(from: start, to: end)
        }
        finishGesture()
    }

    func finishGesture() {
        if moving || movingTail || resizingRectAnchor != nil { controller?.endMove() }
        moving = false
        movingTail = false
        draggingTail = false
        resizingRectAnchor = nil
        gestureStart = nil
        gestureEnd = nil
        previousPoint = nil
        gestureTool = nil
        freehandPoints.removeAll()
        needsDisplay = true
    }

    func cancelGestureIfUnavailable() {
        if controller?.isOpen != true || controller?.isWorking != false { finishGesture() }
    }

    // メニューバーを持たない常駐アプリでも、標準の「編集」メニュー（⌘Z／⇧⌘Z）が先にキーを受けて
    // キャンバスへ届かなくなる。メニューの「取り消し／やり直し」をキャンバスの履歴に結び付ける。
    @objc func undo(_ sender: Any?) { controller?.undo() }
    @objc func redo(_ sender: Any?) { controller?.redo() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(undo(_:)): return controller?.canUndo ?? false
        case #selector(redo(_:)): return controller?.canRedo ?? false
        default: return true
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let controller, controller.isOpen, !controller.isWorking else { super.keyDown(with: event); return }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            if modifiers.contains(.shift) { controller.redo() } else { controller.undo() }
            return
        }
        if controller.isCropping {
            if event.keyCode == 53 { controller.cancelCrop(); return }
            if event.keyCode == 36 || event.keyCode == 76 { controller.applyCrop(); return }
            super.keyDown(with: event)
            return
        }
        // 数字キーでツール切替。キャンバスが入力先の時だけ届くため、コメント入力中は通常の入力になる。
        if modifiers.subtracting(.numericPad).isEmpty, !event.isARepeat,
           let item = EditorTool.item(forKey: event.charactersIgnoringModifiers) {
            if item.isCrop { controller.beginCrop() } else { controller.selectTool(item.kind) }
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.subtracting(.numericPad).isEmpty,
           controller.selectedAnnotation?.kind == .comment {
            controller.focusSelectedComment()
            return
        }
        if (event.keyCode == 36 || event.keyCode == 76), modifiers.subtracting(.numericPad).isEmpty,
           controller.hasUntouchedPlacement, controller.pendingCommentPoint == nil {
            controller.keepPlacement()
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 {
            controller.deleteSelected()
            return
        }
        if event.keyCode == 53 {
            controller.cancelEditing()
            return
        }
        if let imageSize, controller.selectedID != nil, modifiers.isDisjoint(with: [.command, .control, .option]),
           [UInt16(123), 124, 125, 126].contains(event.keyCode) {
            let step: CGFloat = modifiers.contains(.shift) ? 10 : 1
            var delta = CGPoint.zero
            switch event.keyCode {
            case 123: delta.x = -step / imageSize.width
            case 124: delta.x = step / imageSize.width
            case 125: delta.y = step / imageSize.height
            case 126: delta.y = -step / imageSize.height
            default: break
            }
            controller.nudgeSelected(by: delta)
            return
        }
        super.keyDown(with: event)
    }
}

/// ツールごとのマウスカーソル。ツールバーのアイコンと同じSF Symbolを、白縁付きで描く。
@MainActor
enum ModeCursor {
    private static var cache: [String: NSCursor] = [:]

    static func cursor(for kind: CaptureAnnotation.Kind) -> NSCursor {
        switch kind {
        case .comment: return cursor(symbol: "text.bubble")
        case .rectangle: return cursor(symbol: "rectangle")
        case .freehand: return cursor(symbol: "pencil.tip")
        case .number: return cursor(symbol: "number.circle")
        }
    }

    static func cursor(symbol: String) -> NSCursor {
        if let cached = cache[symbol] { return cached }
        let size = NSSize(width: 28, height: 28)
        let config = NSImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else {
            return .crosshair
        }
        func tinted(_ color: NSColor) -> NSImage {
            NSImage(size: base.size, flipped: false) { rect in
                base.draw(in: rect)
                color.set()
                rect.fill(using: .sourceIn)
                return true
            }
        }
        let white = tinted(.white), black = tinted(.black)
        let image = NSImage(size: size, flipped: false) { rect in
            let origin = NSPoint(x: (rect.width - base.size.width) / 2, y: (rect.height - base.size.height) / 2)
            for d in [(-1.0, 0.0), (1, 0), (0, -1), (0, 1), (-1, -1), (1, 1), (-1, 1), (1, -1)] {
                white.draw(at: NSPoint(x: origin.x + d.0, y: origin.y + d.1), from: .zero, operation: .sourceOver, fraction: 1)
            }
            black.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        let cursor = NSCursor(image: image, hotSpot: NSPoint(x: size.width / 2, y: size.height / 2))
        cache[symbol] = cursor
        return cursor
    }
}
