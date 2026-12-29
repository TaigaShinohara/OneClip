import AppKit
import SwiftUI

@MainActor
extension NativeCaptureInterface {
    func showProblem(activate: Bool) {
        guard let coordinator else { return }
        if discardWindow != nil {
            if activate { show(problemWindow) }
            return
        }
        guard activate || NSApp.isActive else {
            showFeedback("コピーできませんでした。画面上の「OneClip」マークのメニューで内容を確認できます")
            return
        }
        if problemWindow == nil {
            problemWindow = makeWindow(title: "OneClip — コピーできませんでした", size: NSSize(width: 470, height: 400))
        }
        problemWindow?.contentView = NSHostingView(rootView: CaptureProblemView(coordinator: coordinator, interface: self))
        show(problemWindow)
    }

    func hideProblem() { problemWindow?.orderOut(nil) }

    func showFeedback(_ message: String) { showFeedback(message, duration: .seconds(2)) }

    func showFeedback(_ message: String, duration: Duration) {
        feedbackRevision &+= 1
        let revision = feedbackRevision
        if feedbackWindow == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 58),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.isRestorable = false
            panel.isReleasedWhenClosed = false
            panel.level = .floating
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            feedbackWindow = panel
        }
        feedbackWindow?.contentView = NSHostingView(rootView: CaptureFeedbackView(message: message))
        if let content = feedbackWindow?.contentView { feedbackWindow?.setContentSize(content.fittingSize) }
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main,
           let window = feedbackWindow {
            let frame = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: frame.midX - window.frame.width / 2,
                                          y: frame.maxY - window.frame.height - 32))
        }
        feedbackWindow?.orderFrontRegardless()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard self?.feedbackRevision == revision else { return }
            self?.feedbackWindow?.orderOut(nil)
        }
    }

    func closeProblem() {
        guard let coordinator else { return }
        guard discardWindow == nil, discardHandlers.isEmpty else { return }
        if coordinator.hasRetainedImage {
            confirmDiscard { [weak coordinator] confirmed in if confirmed { coordinator?.discard() } }
        } else { coordinator.cancel() }
    }

    func confirmDiscard(_ completion: @escaping @MainActor (Bool) -> Void) {
        discardHandlers.append(completion)
        guard discardHandlers.count == 1 else { return }
        showProblem(activate: true)
        guard let window = problemWindow else { finishDiscard(false); return }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 390, height: 180),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isRestorable = false
        sheet.isReleasedWhenClosed = false
        sheet.contentView = NSHostingView(rootView:
            CaptureDiscardConfirmationView(kept: { [weak self] in self?.answerDiscard(false) },
                                           discarded: { [weak self] in self?.answerDiscard(true) }))
        resizeToFit(sheet)
        discardWindow = sheet
        window.beginSheet(sheet) { [weak self] response in
            Task { @MainActor in
                self?.discardWindow = nil
                self?.finishDiscard(response == .OK)
            }
        }
    }

    private func answerDiscard(_ confirmed: Bool) {
        guard let sheet = discardWindow else { return }
        problemWindow?.endSheet(sheet, returnCode: confirmed ? .OK : .cancel)
    }

    private func finishDiscard(_ confirmed: Bool) {
        let handlers = discardHandlers
        discardHandlers.removeAll()
        for handler in handlers { handler(confirmed) }
    }

    func confirmEndAll(singleImage: Bool, collectionCount: Int, hasCandidate: Bool,
                       completion: @escaping @MainActor (Bool) -> Void) {
        guard !hasDiscardConfirmation else { completion(false); return }
        let window = makeWindow(title: "OneClip — 終了の確認", size: NSSize(width: 440, height: 300))
        endAllWindow = window
        endAllCompletion = completion
        window.contentView = NSHostingView(rootView: CaptureEndAllConfirmationView(
            singleImage: singleImage, collectionCount: collectionCount, hasCandidate: hasCandidate,
            kept: { [weak self] in self?.answerEndAll(false) },
            discarded: { [weak self] in self?.answerEndAll(true) }))
        show(window)
        notifyEntryGateChanged()
    }

    func answerEndAll(_ confirmed: Bool) {
        let completion = endAllCompletion
        endAllCompletion = nil
        endAllWindow?.orderOut(nil)
        endAllWindow = nil
        notifyEntryGateChanged()
        completion?(confirmed)
    }
}

struct CaptureFeedbackView: View {
    let message: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 12) {
            OneClipBadge(systemName: "info.circle", tone: .neutral, size: 24)
            Text(message).font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(minHeight: 58).frame(width: 420)
        .tint(scheme.yohaku.accent)
        .background(scheme.yohaku.surface, in: RoundedRectangle(cornerRadius: YohakuDimens.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: YohakuDimens.cardRadius, style: .continuous)
                .strokeBorder(contrast == .increased ? scheme.yohaku.controlBorder : scheme.yohaku.hairline)
        }
    }
}

struct CaptureDiscardConfirmationView: View {
    let kept: () -> Void
    let discarded: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: YohakuDimens.sectionGap) {
            OneClipHeading(title: "コピーできていない画像を消しますか？", systemName: "trash", tone: .warning)
            Text("消すと元に戻せません。")
                .font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("画像を消す", role: .destructive, action: discarded)
                    .onKeyPress(.return) { kept(); return .handled }
                Spacer()
                Button("消さずに残す", action: kept).keyboardShortcut(.defaultAction)
                    .buttonStyle(OneClipPrimary())
            }
            .oneClipActions()
        }
        .oneClipWindow().frame(width: 440, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand(perform: kept)
    }
}

private struct CaptureEndAllConfirmationView: View {
    let singleImage: Bool
    let collectionCount: Int
    let hasCandidate: Bool
    let kept: () -> Void
    let discarded: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: YohakuDimens.sectionGap) {
            OneClipHeading(title: "未コピーの画像を消して終了しますか？",
                           systemName: "exclamationmark.triangle", tone: .warning)
            VStack(alignment: .leading, spacing: 8) {
                if singleImage { Label("範囲をコピー　1枚", systemImage: "viewfinder") }
                if collectionCount > 0 { Label("集めてコピー　\(collectionCount)枚", systemImage: "square.stack") }
                if hasCandidate { Label("撮り直しの確認中　1枚", systemImage: "arrow.clockwise") }
                Text("終了すると、これらの画像は元に戻せません。今コピーしているものは変わりません。")
                    .foregroundStyle(OneClipSecondary())
            }
            .font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("画像を消して終了", role: .destructive, action: discarded)
                    .onKeyPress(.return) { kept(); return .handled }
                Spacer()
                Button("終了せずに戻る", action: kept).keyboardShortcut(.cancelAction)
                    .buttonStyle(OneClipPrimary())
            }
            .buttonStyle(.bordered).oneClipActions()
        }
        .oneClipWindow().frame(width: 440, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CaptureProblemView: View {
    @ObservedObject var coordinator: SingleCaptureCoordinator
    let interface: NativeCaptureInterface
    var body: some View {
        VStack(alignment: .leading, spacing: YohakuDimens.sectionGap) {
            OneClipHeading(title: coordinator.problem?.title ?? "うまくいきませんでした",
                           systemName: "exclamationmark.triangle", tone: .warning)
            VStack(alignment: .leading, spacing: 14) {
                Text(coordinator.problem?.message ?? "")
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                if coordinator.hasRetainedImage {
                    Label("画像は残っています。「もう一度コピー」で同じ画像を使います。", systemImage: "photo")
                        .font(.callout).foregroundStyle(OneClipSecondary())
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
                if coordinator.problem?.clipboardMayHaveChanged == true {
                    Label("コピーの途中で失敗したため、前にコピーしていた内容が消えている場合があります。", systemImage: "exclamationmark.circle")
                        .font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            .oneClipCard()
            HStack {
                if coordinator.hasRetainedImage {
                    Button("この画像を消す…", role: .destructive) { interface.closeProblem() }.disabled(coordinator.isWorking)
                    Spacer()
                    Button("もう一度コピー", systemImage: "doc.on.doc") { coordinator.retryCopy() }
                        .buttonStyle(OneClipPrimary()).disabled(coordinator.isWorking)
                } else {
                    Button("やめる") { coordinator.cancel() }
                    Spacer()
                    Button("範囲を選び直す") { coordinator.retrySelection() }
                        .buttonStyle(OneClipPrimary()).disabled(coordinator.isWorking)
                }
            }
            .oneClipActions()
        }
        .oneClipWindow().frame(width: 480, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onExitCommand { interface.closeProblem() }
    }
}
