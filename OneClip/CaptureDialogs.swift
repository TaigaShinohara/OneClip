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
            showFeedback("コピーできませんでした。OneClipのメニューから確認できます")
            return
        }
        if problemWindow == nil {
            problemWindow = makeWindow(title: "OneClip — コピーの確認", size: NSSize(width: 470, height: 400))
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
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 12) {
            OneClipBadge(systemName: "info", tone: .neutral, size: 30)
            Text(message).font(.body.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(minHeight: 58).frame(width: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.45 : 0.08))
        }
    }
}

struct CaptureDiscardConfirmationView: View {
    let kept: () -> Void
    let discarded: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            OneClipHeading(title: "未コピーの画像を破棄しますか？", systemName: "trash", tone: .warning)
            Text("破棄すると、この画像は再コピーできません。")
                .font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("画像を残す", action: kept).keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                Spacer()
                Button("破棄する", action: discarded)
            }
            .buttonBorderShape(.capsule).controlSize(.large)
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
        VStack(alignment: .leading, spacing: 20) {
            OneClipHeading(title: "保持している画像と素材を破棄して終了しますか？",
                           systemName: "exclamationmark", tone: .warning)
            VStack(alignment: .leading, spacing: 8) {
                if singleImage { Text("範囲をコピー：未コピーの画像 1枚") }
                if collectionCount > 0 { Text("集めてコピー：収集中の素材 \(collectionCount)枚") }
                if hasCandidate { Text("取り直し：確認中の候補 1枚") }
                Text("終了後はこれらの画像を復元できません。クリップボードは変更しません。")
                    .foregroundStyle(.secondary)
            }
            .font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("戻る", action: kept).keyboardShortcut(.cancelAction)
                Spacer()
                Button("すべて破棄して終了", role: .destructive, action: discarded)
            }
            .buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large)
        }
        .oneClipWindow().frame(width: 440, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct CaptureProblemView: View {
    @ObservedObject var coordinator: SingleCaptureCoordinator
    let interface: NativeCaptureInterface
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            OneClipHeading(title: coordinator.problem?.title ?? "処理を完了できませんでした",
                           systemName: "exclamationmark", tone: .warning)
            VStack(alignment: .leading, spacing: 14) {
                Text(coordinator.problem?.message ?? "")
                    .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                if coordinator.hasRetainedImage {
                    Label("取得した画像をメモリに保持しています。「再コピー」は同じ画像を使い、撮り直しません。", systemImage: "photo")
                        .font(.callout).foregroundStyle(.secondary)
                        .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
                if coordinator.problem?.clipboardMayHaveChanged == true {
                    Label("書込み準備後に失敗したため、以前のクリップボード内容は残っていない場合があります。", systemImage: "exclamationmark.circle")
                        .font(.callout).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            .oneClipCard()
            HStack {
                if coordinator.hasRetainedImage {
                    Button("再コピー") { coordinator.retryCopy() }
                        .buttonStyle(.borderedProminent).disabled(coordinator.isWorking)
                    Spacer()
                    Button("破棄…") { interface.closeProblem() }.disabled(coordinator.isWorking)
                } else {
                    Button("もう一度選択") { coordinator.retrySelection() }
                        .buttonStyle(.borderedProminent).disabled(coordinator.isWorking)
                    Spacer()
                    Button("閉じる") { coordinator.cancel() }
                }
            }
            .buttonBorderShape(.capsule).controlSize(.large)
        }
        .oneClipWindow().frame(width: 480, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
            .onExitCommand { interface.closeProblem() }
    }
}
