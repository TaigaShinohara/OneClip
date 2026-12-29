import AppKit
import SwiftUI
import CoreText

/// Only the active presentation may answer or consume a sheet response.
/// No source image or completed output is part of this state.
struct CollectionDecisionState {
    private(set) var identifier: UUID?
    private var answered = false

    mutating func begin() -> UUID? {
        guard identifier == nil else { return nil }
        let value = UUID()
        identifier = value; answered = false
        return value
    }

    mutating func answer(_ value: UUID) -> Bool {
        guard identifier == value, !answered else { return false }
        answered = true
        return true
    }

    mutating func consume(_ value: UUID) -> Bool {
        guard identifier == value else { return false }
        invalidate()
        return true
    }

    mutating func invalidate() { identifier = nil; answered = false }
}

@MainActor
final class CollectionPanelController: NSObject, NSWindowDelegate {
    static let shared = CollectionPanelController()
    private var window: NSWindow?
    private var sheet: NSWindow?
    private weak var coordinator: CollectionCaptureCoordinator?
    private weak var interface: NativeCaptureInterface?
    private var decisionState = CollectionDecisionState()
    private var decisionCompletion: (@MainActor (Bool) -> Void)?

    /// Same product content, without a window or external interaction; used by ownership tests.
    static func makeDiagnosticContent(coordinator: CollectionCaptureCoordinator,
                                      interface: NativeCaptureInterface) -> NSView {
        NSHostingView(rootView: CollectionPanelView(coordinator: coordinator, interface: interface))
    }
    var diagnosticPresentationIsVisible: Bool { window?.isVisible == true }
    var diagnosticHasContent: Bool { window?.contentView != nil }
    func diagnosticDisplayIfNeeded() { window?.displayIfNeeded() }

    func show(coordinator: CollectionCaptureCoordinator, interface: NativeCaptureInterface, activate: Bool) {
        coordinator.securityTrace.record(.viewShown, mode: .collection)
        self.coordinator = coordinator; self.interface = interface
        if window == nil {
            let available = NSScreen.main?.visibleFrame.size ?? NSSize(width: 900, height: 700)
            let initialSize = NSSize(width: min(520, available.width - 40),
                                     height: min(640, available.height - 60))
            let window = NSPanel(contentRect: NSRect(origin: .zero, size: initialSize),
                                 styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.title = "OneClip — 集めてコピー"
            window.isRestorable = false; window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.minSize = NSSize(width: min(480, initialSize.width), height: min(480, initialSize.height))
            window.contentView = nil
            window.delegate = self; window.center()
            self.window = window
        }
        if window?.contentView == nil {
            window?.contentView = NSHostingView(rootView: CollectionPanelView(coordinator: coordinator, interface: interface))
        }
        interface.collectionExpanded = coordinator.previewExpanded && coordinator.pendingReplacement == nil
        if activate { NSApp.activate(ignoringOtherApps: true); window?.makeKeyAndOrderFront(nil) }
        else { window?.orderFront(nil) }
    }

    func hide() {
        coordinator?.securityTrace.record(.viewHidden, mode: .collection)
        decisionState.invalidate()
        let completion = decisionCompletion; decisionCompletion = nil
        if let sheet {
            window?.endSheet(sheet, returnCode: .cancel)
            sheet.contentView = nil
        }
        sheet = nil
        window?.orderOut(nil)
        window?.contentView = nil
        interface?.collectionExpanded = false
        interface?.collectionConfirmationPending = false
        completion?(false)
    }

    func requestClose(completion: (@MainActor (Bool) -> Void)? = nil) {
        guard sheet == nil, let coordinator else { completion?(false); return }
        guard coordinator.canEndSession else { completion?(false); return }
        if coordinator.isWorking {
            coordinator.cancelOperation(); completion?(false); return
        }
        coordinator.prepareToQuit()
        guard coordinator.hasRetainedImages else {
            coordinator.discard(); completion?(true); return
        }
        guard coordinator.needsEndConfirmation else {
            coordinator.discard(); completion?(true); return
        }
        // Adding/replacing hides the panel. An explicit close/quit must still present its decision.
        if window?.isVisible != true { coordinator.showPanel() }
        guard coordinator.hasRetainedImages else {
            coordinator.discard(); completion?(true); return
        }
        let session = coordinator.sessionID
        let revision = coordinator.revision
        presentConfirmation(title: "集めた画像をすべて消しますか？",
                            message: "消した画像は元に戻せません。クリップボードの内容は変わりません。",
                            keepTitle: "消さずに続ける", deleteTitle: "すべて消す") { [weak coordinator] answer in
            let confirmed = answer && session != nil && coordinator?.sessionID == session
                && coordinator?.revision == revision
            if confirmed { coordinator?.discard() }
            completion?(confirmed)
        }
    }

    func requestDelete(at index: Int, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard let item = coordinator?.items.first(where: { $0.index == index }) else { return }
        requestDelete(assetID: item.id, completion: completion)
    }

    func requestNewSession() {
        guard sheet == nil, let coordinator, coordinator.canEdit else { return }
        guard coordinator.needsEndConfirmation else { coordinator.beginNewSession(); return }
        let session = coordinator.sessionID
        let revision = coordinator.revision
        presentConfirmation(title: "今の画像を消して、最初から集め直しますか？",
                            message: "集めた画像は消えます。まだコピーしていない画像や、コピー後に変えた分は元に戻せません。クリップボードの内容は変わりません。",
                            keepTitle: "今の画像を続ける", deleteTitle: "消して最初から集める") { [weak coordinator] answer in
            guard answer, session != nil, coordinator?.sessionID == session,
                  coordinator?.revision == revision else { return }
            coordinator?.beginNewSession(discardConfirmed: true)
        }
    }

    func requestDelete(assetID: UUID, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard sheet == nil, let coordinator, window?.isVisible == true,
              let target = coordinator.deletionTarget(assetID: assetID),
              let item = coordinator.items.first(where: { $0.id == assetID }) else { return }
        let index = item.index
        presentConfirmation(title: "\(index + 1)枚目の画像を削除しますか？",
                            message: "削除した画像は元に戻せません。同じ画面をもう一度撮れないことがあります。ほかの画像は残ります。",
                            keepTitle: "残す", deleteTitle: "\(index + 1)枚目を削除",
                            image: item.image, imageLabel: "削除する\(index + 1)枚目の画像") { [weak self, weak coordinator] answer in
            guard let self, let coordinator, self.window?.isVisible == true,
                  coordinator.sessionID == target.sessionID, coordinator.revision == target.revision else { return }
            let deleted = answer && coordinator.delete(target)
            guard self.window?.isVisible == true, coordinator.sessionID == target.sessionID else { return }
            completion?(deleted)
        }
    }

    private func presentConfirmation(title: String, message: String, keepTitle: String, deleteTitle: String,
                                     image: CGImage? = nil, imageLabel: String = "",
                                     completion: @escaping @MainActor (Bool) -> Void) {
        guard sheet == nil, let window, window.isVisible, let decision = decisionState.begin() else {
            completion(false)
            return
        }
        decisionCompletion = completion
        interface?.collectionConfirmationPending = true
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 210), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isRestorable = false; sheet.isReleasedWhenClosed = false
        sheet.contentView = NSHostingView(rootView: CollectionConfirmationView(
            title: title, message: message, keepTitle: keepTitle, deleteTitle: deleteTitle,
            image: image, imageLabel: imageLabel, securityTrace: coordinator?.securityTrace ?? .disabled,
            onKeep: { [weak self] in self?.answer(false, decision: decision) },
            onDelete: { [weak self] in self?.answer(true, decision: decision) }))
        if let content = sheet.contentView { sheet.setContentSize(content.fittingSize) }
        self.sheet = sheet
        window.beginSheet(sheet) { [weak self] response in
            Task { @MainActor in
                guard let self, self.decisionState.consume(decision) else { return }
                self.sheet?.contentView = nil
                self.sheet = nil
                self.interface?.collectionConfirmationPending = false
                let completion = self.decisionCompletion; self.decisionCompletion = nil
                completion?(response == .OK)
            }
        }
    }
    private func answer(_ confirmed: Bool, decision: UUID) {
        guard let sheet, decisionState.answer(decision) else { return }
        window?.endSheet(sheet, returnCode: confirmed ? .OK : .cancel)
    }
    /// Closing the panel preserves the collection. Discard and app termination use requestClose.
    func closePanel() {
        guard sheet == nil, let coordinator else { return }
        switch coordinator.phase {
        case .writing, .cancelling: return
        case .selecting, .capturing, .encoding, .permission: coordinator.cancelOperation()
        default:
            if coordinator.invalidationNotice != nil { coordinator.acknowledgeInvalidation() }
            hide()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { closePanel(); return false }
}

struct CollectionConfirmationView: View {
    let title: String
    let message: String
    let keepTitle: String
    let deleteTitle: String
    var image: CGImage? = nil
    var imageLabel: String = ""
    var securityTrace: CaptureSecurityTrace = .disabled
    let onKeep: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            OneClipHeading(title: title, systemName: "trash", tone: .warning)
            if let image {
                CollectionSourceImage(image: image, securityTrace: securityTrace)
                    .frame(height: 130)
                    .accessibilityLabel(imageLabel)
            }
            Text(message).font(.callout).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 12) {
                Button(deleteTitle, role: .destructive, action: onDelete)
                    .onKeyPress(.return) { onKeep(); return .handled }
                Spacer(minLength: 8)
                Button(keepTitle, action: onKeep)
                    .buttonStyle(OneClipPrimary()).keyboardShortcut(.defaultAction)
            }
            .buttonStyle(.bordered).oneClipActions()
        }
        .oneClipWindow().frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand(perform: onKeep)
        .onKeyPress(.return) { onKeep(); return .handled }
    }
}

struct CollectionPanelView: View {
    @ObservedObject var coordinator: CollectionCaptureCoordinator
    let interface: NativeCaptureInterface
    private var showReplacementCandidate: Bool { coordinator.replacementShowsCandidate }
    @StateObject private var replacementActions = CollectionPreviewActions()
    @StateObject private var previewActions = CollectionPreviewActions()
    @FocusState private var focusedAction: String?

    private var expanded: Bool { coordinator.previewExpanded }
    private var actualPixels: Bool { coordinator.previewActualPixels }
    static let zoomChoices = [25, 50, 75, 100, 150, 200, 400]
    static func zoomPicker(_ title: String, selection: Binding<Int?>) -> some View {
        Picker(title, selection: selection) {
            Text("全体").tag(Int?.none)
            Divider()
            ForEach(zoomChoices, id: \.self) { Text("\($0)%").tag(Int?.some($0)) }
        }
        .pickerStyle(.menu).labelsHidden().fixedSize()
    }
    private var hasStatus: Bool {
        !coordinator.latestResultText.isEmpty && coordinator.latestResultText != coordinator.contentStatusText
    }
    private var comparisonID: UUID? { coordinator.pendingReplacement?.id }

    var body: some View {
        VStack(alignment: .leading, spacing: YohakuDimens.sectionGap) {
            header
            if let notice = coordinator.invalidationNotice {
                invalidationContent(notice)
            } else if coordinator.pendingReplacement != nil {
                replacementContent
            } else {
                GeometryReader { geometry in
                    noticeScrollView {
                        if let plan = coordinator.plan {
                            previewCard(plan: plan, availableHeight: geometry.size.height)
                        }
                        if !expanded { assetList }
                    }
                }
                actionFooter
            }
        }
        .buttonStyle(.bordered)
        .oneClipWindow().frame(minWidth: 440, minHeight: 400)
        .focusable()
        .focused($focusedAction, equals: "panel")
        .onAppear {
            interface.collectionExpanded = expanded && comparisonID == nil
            focusedAction = comparisonID == nil ? "panel" : "keep-old"
        }
        .onChange(of: comparisonID) { _, value in
            interface.collectionExpanded = value == nil && expanded
            focusedAction = value == nil ? "panel" : "keep-old"
        }
        .onExitCommand {
            if let pending = coordinator.pendingReplacement {
                coordinator.keepOriginalReplacement(id: pending.id)
            } else {
                switch coordinator.phase {
                case .selecting, .capturing, .encoding, .permission: coordinator.cancelOperation()
                case .writing, .cancelling: break
                default:
                    if expanded { collapse() }
                    else { CollectionPanelController.shared.closePanel() }
                }
            }
        }
        .onKeyPress(.return) {
            // Return is never adoption or an expanded-preview copy action.
            guard coordinator.pendingReplacement == nil, !expanded else { return .handled }
            guard focusedAction == "panel" || focusedAction == "copy", coordinator.canCopy else { return .ignored }
            coordinator.copy(); return .handled
        }
        .onDisappear { interface.collectionExpanded = false }
    }

    // Keep the footer fixed. A failed action must surface its message even when
    // the user has scrolled down to edit the last image.
    private func noticeScrollView<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        let details = content()
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    externalOperationNotice
                    if hasStatus { statusNotice }
                    details
                }
                .padding(.horizontal, 4).padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id("collection-top")
            }
            .onChange(of: coordinator.latestResultText) { _, _ in
                proxy.scrollTo("collection-top", anchor: .top)
            }
            .onChange(of: coordinator.blockedOperationMessage) { _, _ in
                proxy.scrollTo("collection-top", anchor: .top)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            OneClipHeading(title: "集めてコピー", subtitle: coordinator.assets.isEmpty ? nil : coordinator.contentStatusText,
                           systemName: "square.stack", tone: .collection)
            if expanded && coordinator.pendingReplacement == nil && coordinator.invalidationNotice == nil {
                Button("一覧に戻る") { collapse() }
                    .focused($focusedAction, equals: "back")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var statusNotice: some View {
        Label(coordinator.latestResultText, systemImage: "info.circle")
            .font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.updatesFrequently)
            .padding(.horizontal, 4)
    }

    @ViewBuilder private var externalOperationNotice: some View {
        if let message = coordinator.blockedOperationMessage {
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "pause.circle")
                    .font(.callout).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                Button("範囲をコピーの画像を確認…") { coordinator.recoverExternalOperation() }
            }
            .padding(.horizontal, 4)
        }
    }

    private func invalidationContent(_ notice: String) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    externalOperationNotice
                    Label("集めた画像が消えました", systemImage: "exclamationmark.triangle")
                        .font(.headline)
                    Text(notice).font(.callout).lineSpacing(4)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("もう一度、範囲を選んで集めてください。")
                        .font(.callout).foregroundStyle(OneClipSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
                .oneClipCard()
            }
            HStack {
                Button("閉じる") { CollectionPanelController.shared.closePanel() }
                Spacer(minLength: 0)
                Button("最初から集める") { coordinator.beginNewSession() }
                    .buttonStyle(OneClipPrimary())
            }
            .oneClipActions()
        }
    }

    private var assetList: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(coordinator.items) { item in
                HStack(spacing: 12) {
                    CollectionSourceImage(image: item.image, securityTrace: coordinator.securityTrace)
                        .frame(width: 72, height: 52)
                        .accessibilityLabel("\(item.index + 1)枚目の画像のサムネイル")
                    VStack(alignment: .leading, spacing: 4) {
                        DisclosureGroup("\(item.index + 1)枚目") {
                            Text("\(item.width) × \(item.height) px")
                                .font(.caption).foregroundStyle(OneClipSecondary())
                            Text("\(Double(item.width) / item.scale, specifier: "%g") × \(Double(item.height) / item.scale, specifier: "%g") pt・\(item.scale, specifier: "%g")倍")
                                .font(.caption).foregroundStyle(OneClipSecondary())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.body.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        if coordinator.items.count > 1 {
                            moveButton(item, by: -1)
                            moveButton(item, by: 1)
                        }
                        Button("撮り直す") { coordinator.replace(assetID: item.id) }
                            .focused($focusedAction, equals: "replace-\(item.id)")
                            .accessibilityLabel("\(item.index + 1)枚目の画像を撮り直す")
                        Button("削除…", role: .destructive) {
                            CollectionPanelController.shared.requestDelete(assetID: item.id) { deleted in
                                focusedAction = deleted ? "add" : "delete-\(item.id)"
                            }
                        }
                        .buttonStyle(.borderless)
                        .focused($focusedAction, equals: "delete-\(item.id)")
                        .accessibilityLabel("\(item.index + 1)枚目の画像の削除を確認。元に戻せません")
                    }
                    .fixedSize(horizontal: true, vertical: false) // 操作名を「撮…」と省略させない。
                }
                .disabled(!coordinator.canEdit)
            }
            if coordinator.assets.isEmpty {
                HStack(spacing: 14) {
                    OneClipBadge(systemName: "plus.viewfinder", tone: .collection, size: 40)
                    Text("最大4か所を1枚にまとめます。")
                        .font(.body).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 8)
            }
        }
        .padding(.horizontal, 4)
    }

    private func moveButton(_ item: CollectionItemMetadata, by offset: Int) -> some View {
        let title = offset < 0 ? "ひとつ上へ" : "ひとつ下へ"
        return Button { coordinator.move(assetID: item.id, by: offset) } label: {
            Image(systemName: offset < 0 ? "arrow.up" : "arrow.down")
        }
        .disabled(!coordinator.canMove(assetID: item.id, by: offset))
        .focused($focusedAction, equals: "move\(offset)-\(item.id)")
        .help(title)
        .accessibilityLabel("\(item.index + 1)枚目の画像を\(title)")
    }

    private func previewCard(plan: M0CompositionPlan, availableHeight: CGFloat) -> some View {
        // 狭いパネルでも先頭の画像と操作行をプレビューの下に残す。
        let rowAndChrome = hasStatus ? 198.0 : 168.0
        let height = expanded
            ? max(150, availableHeight - (hasStatus ? 144 : 104))
            : max(80, min(320, availableHeight * 0.44, availableHeight - rowAndChrome))
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("コピーする画像").font(.callout.weight(.semibold))
                    Text("\(plan.width) × \(plan.height) px").font(.caption).foregroundStyle(OneClipSecondary())
                }
                Spacer(minLength: 6)
                if expanded {
                    Self.zoomPicker("表示", selection: $coordinator.previewZoomPercent)
                    .focused($focusedAction, equals: "zoom")
                    .help("全体は表示だけを縮小。100%は画像1pxを画面1pxで表示します。コピーする画素数は変わりません。")
                } else {
                    Button("大きく確認", systemImage: "plus.magnifyingglass") {
                        coordinator.preparePreview()
                        coordinator.previewExpanded = true
                        coordinator.previewActualPixels = false
                        interface.collectionExpanded = true
                        focusedAction = "back"
                    }.focused($focusedAction, equals: "expand")
                }
            }
            CollectionPreview(coordinator: coordinator, plan: plan, zoomPercent: expanded ? coordinator.previewZoomPercent : nil,
                              actions: previewActions)
                .frame(height: height)
                .focusable(expanded && actualPixels)
                .focused($focusedAction, equals: "preview")
                .overlay {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(focusedAction == "preview" ? Color.accentColor : .clear, lineWidth: 2)
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("上から順に並んだ完成画像。\(plan.width)かける\(plan.height)ピクセル")
                .help("全体は表示だけを縮小。100%は画像1pxを画面1pxで表示します。矢印で移動、Homeで先頭へ戻ります。コピーする画素数は変わりません。")
                .accessibilityHint("100%では矢印で移動、Homeで先頭、Tabで画像から移動できます")
                .onKeyPress(keys: CollectionPreviewNavigation.keys) { press in
                    guard let command = CollectionPreviewNavigation.command(
                        for: press.key, modifiers: press.modifiers, expanded: expanded,
                        actualPixels: actualPixels, focused: focusedAction == "preview",
                        confirmationPending: interface.collectionConfirmationPending) else { return .ignored }
                    return previewActions.pan(command) ? .handled : .ignored
                }
        }
        .oneClipCard()
    }

    private var replacementContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let pending = coordinator.pendingReplacement {
                let image = showReplacementCandidate ? pending.candidate.image : pending.original.image
                let label = showReplacementCandidate ? "撮り直した画像" : "今の画像"
                noticeScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("\(pending.index + 1)枚目の撮り直しを確認").font(.headline)
                        Text("差し替えるまで、今の画像は変わりません。")
                            .font(.caption).foregroundStyle(OneClipSecondary())
                        Picker("比較する画像", selection: $coordinator.replacementShowsCandidate) {
                            Text("今の画像").tag(false)
                            Text("撮り直した画像").tag(true)
                        }
                        .pickerStyle(.segmented).labelsHidden()
                        .focused($focusedAction, equals: "comparison-image")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text("\(label)・\(image.width) × \(image.height) px")
                                .font(.caption.weight(.semibold))
                            Spacer(minLength: 0)
                            Self.zoomPicker("表示倍率", selection: $coordinator.replacementZoomPercent)
                                .focused($focusedAction, equals: "comparison-zoom")
                        }
                        CollectionSourcePreview(image: image, zoomPercent: coordinator.replacementZoomPercent,
                                                actions: replacementActions, securityTrace: coordinator.securityTrace)
                            .frame(height: 230)
                            .focusable(coordinator.replacementActualPixels)
                            .focused($focusedAction, equals: "comparison-preview")
                            .accessibilityLabel("\(pending.index + 1)枚目の\(label)")
                            .accessibilityHint("100%では矢印で移動、Homeで先頭、Tabで画像から移動できます")
                            .onKeyPress(keys: CollectionPreviewNavigation.keys) { press in
                                guard let command = CollectionPreviewNavigation.command(for: press.key,
                                    modifiers: press.modifiers, expanded: true, actualPixels: coordinator.replacementActualPixels,
                                    focused: focusedAction == "comparison-preview", confirmationPending: interface.collectionConfirmationPending)
                                else { return .ignored }
                                return replacementActions.pan(command) ? .handled : .ignored
                            }
                        Text(coordinator.replacementZoomPercent.map { "\($0)%：100%は画像1pxを画面1pxで表示。矢印で移動、Homeで先頭" } ?? "全体：表示だけを縮小。採用する画像の画素数は変わりません")
                            .font(.caption).foregroundStyle(OneClipSecondary())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .oneClipCard()
                    Text("画像を切り替えて比較できます。Esc で今の画像を残します。")
                        .font(.caption).foregroundStyle(OneClipSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Button("今の画像を残す") { coordinator.keepOriginalReplacement(id: pending.id) }
                            .focused($focusedAction, equals: "keep-old")
                            .disabled(coordinator.isWorking)
                        Spacer(minLength: 0)
                        Button("撮り直した画像に差し替える") {
                            coordinator.acceptReplacement(id: pending.id)
                        }
                        .buttonStyle(OneClipPrimary())
                        .focused($focusedAction, equals: "adopt-replacement")
                        .onKeyPress(.return) { .handled }
                        .disabled(coordinator.isWorking || interface.collectionCopyBlocked || coordinator.externalOperationBlocked())
                    }
                    Button("もう一度撮り直す…") { coordinator.retryReplacement(id: pending.id) }
                        .focused($focusedAction, equals: "retry-replacement")
                        .disabled(coordinator.isWorking || interface.collectionCopyBlocked || coordinator.externalOperationBlocked())
                }
                .oneClipActions()
            }
        }
    }

    private var actionFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !expanded && coordinator.assets.count == 4 {
                Text("上限の4枚です。削除または撮り直しができます。")
                    .font(.caption).foregroundStyle(OneClipSecondary()).fixedSize(horizontal: false, vertical: true)
            }
            if coordinator.assets.isEmpty && !coordinator.isWorking && !expanded {
                HStack {
                    Spacer()
                    Button("最初の範囲を選ぶ", systemImage: "plus.viewfinder") { coordinator.beginOrAdd() }
                        .buttonStyle(OneClipPrimary())
                        .disabled(!coordinator.canAdd)
                        .focused($focusedAction, equals: "add")
                }
            } else {
                populatedActions
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var populatedActions: some View {
        HStack(spacing: 12) {
            if coordinator.isWorking {
                Button(coordinator.phase == .cancelling ? "やめています…" : "やめる（集めた画像は残ります）") {
                    coordinator.cancelOperation()
                }
                .disabled(!coordinator.canEndSession)
                .focused($focusedAction, equals: "cancel")
            } else {
                if !expanded {
                    Button("追加…", systemImage: "plus") { coordinator.beginOrAdd() }
                        .disabled(!coordinator.canAdd)
                        .focused($focusedAction, equals: "add")
                }
                Menu("その他") {
                    if !expanded {
                        Button(coordinator.needsEndConfirmation ? "最初から集め直す…" : "最初から集め直す") {
                            CollectionPanelController.shared.requestNewSession()
                        }
                        .disabled(!coordinator.canEdit)
                        Divider()
                    }
                    Button(coordinator.needsEndConfirmation ? "すべて消す…" : "すべて消す", role: .destructive) {
                        CollectionPanelController.shared.requestClose()
                    }
                    .disabled(!coordinator.canEndSession)
                }
                .fixedSize()
                .focused($focusedAction, equals: "more")
                .accessibilityLabel("集めた画像のその他の操作")
            }
            Spacer(minLength: 8)
            Button("コピーしてコメント…") { coordinator.copy(thenAnnotate: true) }
                .disabled(!coordinator.canCopy)
                .focused($focusedAction, equals: "copy-annotate")
                .help("コピーと保存をして、続けて吹き出しや囲みを書き込みます")
            Button("コピー") { coordinator.copy() }
                .disabled(!coordinator.canCopy)
                .buttonStyle(OneClipPrimary())
                .focused($focusedAction, equals: "copy")
                .onKeyPress(.return) {
                    guard !expanded, coordinator.canCopy else { return .handled }
                    coordinator.copy(); return .handled
                }
        }
        .oneClipActions()
    }

    private func collapse() {
        coordinator.previewExpanded = false
        coordinator.previewActualPixels = false
        interface.collectionExpanded = false
        focusedAction = "expand"
    }
}

/// A small view of an existing immutable source. It never allocates a thumbnail raster or PNG.
private struct CollectionSourceImage: NSViewRepresentable {
    let image: CGImage
    var securityTrace: CaptureSecurityTrace = .disabled

    func makeNSView(context: Context) -> CollectionSourceImageView {
        let view = CollectionSourceImageView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.image)
        return view
    }

    func updateNSView(_ view: CollectionSourceImageView, context: Context) {
        view.securityTrace = securityTrace
        view.image = image
        view.needsDisplay = true
    }

    static func dismantleNSView(_ view: CollectionSourceImageView, coordinator: ()) { view.image = nil }
}

private final class CollectionSourceImageView: NSView {
    var image: CGImage?
    var securityTrace: CaptureSecurityTrace = .disabled

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(rect: bounds).fill()
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        securityTrace.record(.viewDraw, mode: .collection)
        let zoom = min(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let size = CGSize(width: CGFloat(image.width) * zoom, height: CGFloat(image.height) * zoom)
        let rect = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        context.saveGState()
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        context.restoreGState()
        NSColor.separatorColor.setStroke()
        NSBezierPath(rect: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}

/// Full-source comparison uses one borrowed CGImage, including a true pixel-to-display mode.
private struct CollectionSourcePreview: NSViewRepresentable {
    let image: CGImage
    let zoomPercent: Int?
    let actions: CollectionPreviewActions
    var securityTrace: CaptureSecurityTrace = .disabled
    func makeCoordinator() -> CollectionPreviewActions { actions }
    func makeNSView(context: Context) -> CollectionScrollView {
        let scroll = CollectionScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true // 全体表示で、使わないバーの角を残さない。
        scroll.drawsBackground = true; scroll.backgroundColor = .windowBackgroundColor
        scroll.documentView = CollectionSourcePixelCanvas()
        context.coordinator.attach(scroll)
        return scroll
    }
    func updateNSView(_ scroll: CollectionScrollView, context: Context) {
        guard let canvas = scroll.documentView as? CollectionSourcePixelCanvas else { return }
        canvas.securityTrace = securityTrace
        canvas.image = image; canvas.zoomPercent = zoomPercent
        scroll.setActualPixels(zoomPercent != nil)
        scroll.needsLayout = true; scroll.layoutSubtreeIfNeeded()
    }
    static func dismantleNSView(_ scroll: CollectionScrollView, coordinator: CollectionPreviewActions) {
        coordinator.detach(scroll)
        (scroll.documentView as? CollectionSourcePixelCanvas)?.image = nil
        scroll.documentView = nil
    }
}

private final class CollectionSourcePixelCanvas: NSView {
    var image: CGImage?
    var securityTrace: CaptureSecurityTrace = .disabled
    var zoomPercent: Int? { didSet { if zoomPercent != oldValue { resizeCanvas() } } }
    var fitSize = NSSize(width: 380, height: 230)
    private var zoom: CGFloat = 1
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); resizeCanvas() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resizeCanvas() }
    func resizeCanvas() {
        guard let image else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        zoom = zoomPercent.map { CGFloat($0) / 100 / scale } ?? min(1 / scale,
            max(1, fitSize.width - 8) / CGFloat(image.width), max(1, fitSize.height - 8) / CGFloat(image.height))
        let size = NSSize(width: max(fitSize.width, CGFloat(image.width) * zoom),
                          height: max(fitSize.height, CGFloat(image.height) * zoom))
        if frame.size != size { setFrameSize(size) }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        securityTrace.record(.viewDraw, mode: .collection)
        NSColor.controlBackgroundColor.setFill(); bounds.fill()
        context.saveGState(); defer { context.restoreGState() }
        context.interpolationQuality = zoom * (window?.backingScaleFactor ?? 1) >= 0.999 ? .none : .high
        let size = CGSize(width: CGFloat(image.width) * zoom, height: CGFloat(image.height) * zoom)
        context.draw(image, in: CGRect(x: max(0, (bounds.width - size.width) / 2),
                                      y: max(0, (bounds.height - size.height) / 2), width: size.width, height: size.height))
    }
}

/// Draw immutable source aliases directly. No NSImage thumbnails or retained raster preview copy.
private struct CollectionPreview: NSViewRepresentable {
    let coordinator: CollectionCaptureCoordinator
    let plan: M0CompositionPlan
    let zoomPercent: Int?
    let actions: CollectionPreviewActions
    func makeCoordinator() -> CollectionPreviewActions { actions }
    func makeNSView(context: Context) -> CollectionScrollView {
        let scroll = CollectionScrollView()
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true // 全体表示で、使わないバーの角を残さない。
        scroll.drawsBackground = true; scroll.backgroundColor = .windowBackgroundColor
        let canvas = CollectionCanvas()
        canvas.setAccessibilityElement(true)
        canvas.setAccessibilityRole(.image)
        scroll.documentView = canvas
        context.coordinator.attach(scroll)
        return scroll
    }
    func updateNSView(_ scroll: CollectionScrollView, context: Context) {
        guard let canvas = scroll.documentView as? CollectionCanvas else { return }
        canvas.coordinator = coordinator; canvas.zoomPercent = zoomPercent
        canvas.setAccessibilityLabel("完成画像、\(plan.width) × \(plan.height)ピクセル。上から順に\(coordinator.assets.count)枚")
        scroll.setActualPixels(zoomPercent != nil)
        scroll.needsLayout = true
        scroll.layoutSubtreeIfNeeded()
    }
    static func dismantleNSView(_ scroll: CollectionScrollView, coordinator: CollectionPreviewActions) {
        coordinator.detach(scroll)
        (scroll.documentView as? CollectionCanvas)?.coordinator = nil
        scroll.documentView = nil
    }
}

private final class CollectionCanvas: NSView {
    weak var coordinator: CollectionCaptureCoordinator?
    var zoomPercent: Int? { didSet { if zoomPercent != oldValue { resizeCanvas() } } }
    var fitSize = NSSize(width: 380, height: 200)
    private var zoom: CGFloat = 1
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); resizeCanvas() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); resizeCanvas() }
    func resizeCanvas() {
        guard let plan = coordinator?.plan else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        zoom = zoomPercent.map { CGFloat($0) / 100 / scale } ?? min(1 / scale, max(1, fitSize.width - 8) / CGFloat(plan.width), max(1, fitSize.height - 8) / CGFloat(plan.height))
        let size = NSSize(width: max(fitSize.width, CGFloat(plan.width) * zoom),
                          height: max(fitSize.height, CGFloat(plan.height) * zoom))
        if frame.size != size { setFrameSize(size) }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let coordinator, let plan = coordinator.plan, let context = NSGraphicsContext.current?.cgContext else { return }
        coordinator.securityTrace.record(.viewDraw, mode: .collection)
        context.saveGState(); defer { context.restoreGState() }
        context.translateBy(x: max(0, (bounds.width - CGFloat(plan.width) * zoom) / 2),
                            y: max(0, (bounds.height - CGFloat(plan.height) * zoom) / 2))
        context.scaleBy(x: zoom, y: zoom)
        // Shrunk views stay readable; pixel-exact rendering is kept for 100% and above.
        context.interpolationQuality = zoom < 1 ? .high : .none
        context.setShouldAntialias(zoom < 1)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: plan.width, height: plan.height))
        if let completed = coordinator.completed {
            context.draw(completed.image, in: CGRect(x: 0, y: 0, width: plan.width, height: plan.height))
            return
        }
        for (asset, placement) in zip(coordinator.assets, plan.placements) {
            context.draw(asset.image, in: CGRect(x: placement.x, y: plan.height - placement.y - placement.height,
                                               width: placement.width, height: placement.height))
            if let label = M0ImageComposer.numberLabelMetrics(for: placement) {
                let font = CTFontCreateWithName("Helvetica-Bold" as CFString, label.fontSize, nil)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: "\(placement.index + 1)", attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
                ]) as CFAttributedString)
                context.saveGState(); context.setShouldAntialias(true); context.textMatrix = .identity
                context.textPosition = CGPoint(x: placement.x, y: plan.height - label.baselineFromTop)
                CTLineDraw(line, context); context.restoreGState()
            }
        }
    }
}

/// Image-free keyboard policy and geometry. The canvas remains unflipped: positive y moves up.
enum CollectionPreviewNavigation {
    enum Command: Equatable, Sendable { case left, right, up, down, home, end, pageUp, pageDown }
    static let keys: Set<KeyEquivalent> = [.leftArrow, .rightArrow, .upArrow, .downArrow,
                                          .home, .end, .pageUp, .pageDown]

    static func command(for key: KeyEquivalent, modifiers: EventModifiers, expanded: Bool,
                        actualPixels: Bool, focused: Bool, confirmationPending: Bool) -> Command? {
        // Caps Lock / numeric-pad metadata do not turn an arrow into an app shortcut.
        // Command/Control/Option/Shift, including VoiceOver input, continue through the existing path.
        guard expanded, actualPixels, focused, !confirmationPending,
              modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return nil }
        switch key {
        case .leftArrow: return .left
        case .rightArrow: return .right
        case .upArrow: return .up
        case .downArrow: return .down
        case .home: return .home
        case .end: return .end
        case .pageUp: return .pageUp
        case .pageDown: return .pageDown
        default: return nil
        }
    }

    static func clamped(_ point: CGPoint, document: CGSize, viewport: CGSize) -> CGPoint {
        CGPoint(x: min(max(0, point.x), max(0, document.width - viewport.width)),
                y: min(max(0, point.y), max(0, document.height - viewport.height)))
    }

    static func topLeft(document: CGSize, viewport: CGSize) -> CGPoint {
        clamped(CGPoint(x: 0, y: document.height), document: document, viewport: viewport)
    }

    static func origin(after command: Command, current: CGPoint, document: CGSize, viewport: CGSize) -> CGPoint {
        var point = clamped(current, document: document, viewport: viewport)
        // Scroll distances use window points. 100% image scaling is still determined by the backing scale.
        let line: CGFloat = 40
        let page = max(line, viewport.height * 0.9)
        switch command {
        case .left: point.x -= line
        case .right: point.x += line
        case .up: point.y += line
        case .down: point.y -= line
        case .home: return topLeft(document: document, viewport: viewport)
        case .end: point = CGPoint(x: document.width, y: 0)
        case .pageUp: point.y += page
        case .pageDown: point.y -= page
        }
        return clamped(point, document: document, viewport: viewport)
    }
}

/// A mode transition requests one reset. Ordinary layouts only constrain the current position.
struct CollectionPreviewViewport {
    private(set) var actualPixels = false
    private var resetToTop = false

    mutating func setActualPixels(_ value: Bool) {
        if value != actualPixels { resetToTop = value }
        actualPixels = value
    }

    mutating func originAfterLayout(current: CGPoint, document: CGSize, viewport: CGSize) -> CGPoint {
        if resetToTop {
            resetToTop = false
            return CollectionPreviewNavigation.topLeft(document: document, viewport: viewport)
        }
        return CollectionPreviewNavigation.clamped(current, document: document, viewport: viewport)
    }
}

/// A synchronous weak bridge avoids coalescing repeated key presses into one SwiftUI state update.
/// It never owns a canvas, a source asset or a completed image.
@MainActor
final class CollectionPreviewActions: ObservableObject {
    private weak var scroll: CollectionScrollView?
    func attach(_ value: CollectionScrollView) { scroll = value }
    func detach(_ value: CollectionScrollView) { if scroll === value { scroll = nil } }
    func pan(_ command: CollectionPreviewNavigation.Command) -> Bool { scroll?.pan(command) ?? false }
}

final class CollectionScrollView: NSScrollView {
    private var viewport = CollectionPreviewViewport()

    func setActualPixels(_ value: Bool) { viewport.setActualPixels(value) }

    func pan(_ command: CollectionPreviewNavigation.Command) -> Bool {
        guard viewport.actualPixels, documentView != nil, window?.attachedSheet == nil else { return false }
        layoutSubtreeIfNeeded()
        guard let documentView else { return false }
        let point = CollectionPreviewNavigation.origin(after: command, current: contentView.bounds.origin,
                                                       document: documentView.bounds.size, viewport: contentView.bounds.size)
        contentView.scroll(to: point)
        reflectScrolledClipView(contentView)
        return true
    }

    override func layout() {
        let origin = contentView.bounds.origin
        super.layout()
        if let canvas = documentView as? CollectionCanvas {
            canvas.fitSize = contentSize
            canvas.resizeCanvas()
        } else if let canvas = documentView as? CollectionSourcePixelCanvas {
            canvas.fitSize = contentSize
            canvas.resizeCanvas()
        }
        guard let documentView else { return }
        let point = viewport.originAfterLayout(current: origin, document: documentView.bounds.size,
                                               viewport: contentView.bounds.size)
        contentView.scroll(to: point)
        reflectScrolledClipView(contentView)
    }
}
