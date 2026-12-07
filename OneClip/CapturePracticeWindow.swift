import AppKit
import SwiftUI

#if DEBUG
@MainActor
extension NativeCaptureInterface {
    func practiceDidChange() {
        practiceGeneration &+= 1
        if let phase = collectionCoordinator?.phase, [.selecting, .capturing, .encoding].contains(phase) {
            collectionCoordinator?.invalidate(message: "練習画面が変わったため中止しました。もう一度選んでください。")
        }
        if let phase = coordinator?.phase, [.selecting, .capturing, .encoding].contains(phase) {
            coordinator?.invalidate(message: "練習画面が変わったため中止しました。もう一度選んでください。")
        }
    }

    func practiceScope(for display: CaptureDisplaySnapshot) throws -> PracticeCaptureScope? {
        guard let window = practiceWindow, window.isVisible else { return nil }
        guard let screen = window.screen else { throw ScreenshotError.practiceUnavailable }
        let ownDisplay = try ScreenshotService.snapshot(for: screen)
        guard ownDisplay.id == display.id else { return nil }
        let generation = practiceGeneration
        return try PracticeCaptureScope(window: window, display: ownDisplay) { [weak self, weak window] in
            guard let self, let window else { return false }
            return self.practiceWindow === window && self.practiceGeneration == generation
        }
    }

    func showPractice(stage: M3PracticeStage? = nil) {
        guard coordinator?.isWorking == false, coordinator?.phase != .selecting,
              collectionCoordinator?.isWorking != true, collectionCoordinator?.phase != .selecting,
              !captureEntryBlocked else { return }
        do {
            if practiceWindow == nil {
                let window = makeWindow(title: "OneClip — 架空の練習画面", size: NSSize(width: 640, height: 360))
                window.styleMask.remove(.resizable)
                practiceWindow = window
            }
            let asset = try stage.map { try M3PracticeFixture.make($0) }
                ?? M0ImageFixture.make(index: 1, width: 1280, height: 720, scale: 2)
            let imageView = NSImageView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
            imageView.imageScaling = .scaleAxesIndependently
            imageView.image = NSImage(cgImage: asset.image, size: NSSize(width: 640, height: 360))
            imageView.setAccessibilityLabel(stage?.menuTitle ?? "架空の練習画面")
            practiceWindow?.title = "OneClip — " + (stage?.menuTitle ?? "架空の練習画面")
            practiceWindow?.contentView = imageView
            practiceGeneration &+= 1
            welcomeWindow?.orderOut(nil)
            show(practiceWindow)
        } catch { showFeedback("練習画面を作成できませんでした") }
    }

    func showDebugWelcome() {
        guard welcomeWindow == nil else { show(welcomeWindow); return }
        let window = makeWindow(title: "OneClip — M1の確認", size: NSSize(width: 460, height: 250))
        window.contentView = NSHostingView(rootView:
            VStack(alignment: .leading, spacing: 18) {
                Text("M1 範囲コピーの確認").font(.title2.bold())
                Text("画面上端のOneClipメニューに「範囲をコピー」を追加しました。まず、内容を確かめられる架空の練習画面を開けます。")
                Button("練習画面を開く") { [weak self] in self?.showPractice() }
                Text("画面を開くだけでは、撮影・コピー・許可要求を行いません。まとめ撮りとキー設定はまだ使えません。")
                    .font(.callout).foregroundStyle(.secondary)
            }.padding(24))
        welcomeWindow = window
        show(window)
    }
}
#endif
