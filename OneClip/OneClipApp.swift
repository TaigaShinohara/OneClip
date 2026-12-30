import AppKit
import Carbon
import Combine
import SwiftUI

enum CaptureRetainedImageBudget {
    static func images(_ images: [CGImage]) throws -> Int {
        var seen: Set<ObjectIdentifier> = []
        var total = 0
        for image in images where seen.insert(ObjectIdentifier(image)).inserted {
            let bytes = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
            guard !bytes.overflow else { throw M0ImageError.arithmeticOverflow }
            total = try sum(total, bytes.partialValue)
        }
        return total
    }
    static func sum(_ values: Int...) throws -> Int {
        var total = 0
        for value in values {
            guard value >= 0 else { throw M0ImageError.invalidMetrics }
            let next = total.addingReportingOverflow(value)
            guard !next.overflow else { throw M0ImageError.arithmeticOverflow }
            total = next.partialValue
        }
        return total
    }
}

@main
struct OneClipApp: App {
    @NSApplicationDelegateAdaptor(OneClipAppDelegate.self) private var delegate
    @StateObject private var capture = SingleCaptureCoordinator.shared
    @StateObject private var collection = CollectionCaptureCoordinator.shared
    @StateObject private var keys = ProductHotKeyController.shared
    @StateObject private var result = CaptureResultController.shared
    @StateObject private var annotation = CaptureAnnotationController.shared
    @ObservedObject private var preferences = CapturePreferences.shared
    @StateObject private var updates = AppUpdateController.shared
    @StateObject private var recording = RecordingCoordinator.shared
    @StateObject private var clipEditor = ClipEditorController.shared
    var body: some Scene {
        MenuBarExtra {
            #if DEBUG
            if M2FailureLab.isEnabled || M3FailureLab.isEnabled { Text("安全な試験モード・一般コピーなし") }
            #endif
            let lossNotices = [capture.lossNotice, annotation.lossNotice, result.lossNotice].compactMap { $0 }
            if capture.problem == nil, !result.hasPendingSave, capture.hasStatusNotice, capture.statusText != capture.lossNotice {
                Text(Self.menuSummary(capture.statusText))
            }
            if !lossNotices.isEmpty {
                // 同じ失効で複数の持ち主が破棄しても、それぞれ失ったものを示す。長文はメニュー幅を崩さないよう要約し、詳細で全文を見せる。
                ForEach(lossNotices, id: \.self) { Text(Self.menuSummary($0)) }
                Button("お知らせの詳細を見る…") {
                    Self.showNoticeAlert(title: "お知らせ", detail: lossNotices.joined(separator: "\n\n"))
                }
                Button("このお知らせを閉じる") {
                    capture.acknowledgeLoss(); annotation.acknowledgeLoss(); result.acknowledgeLoss()
                }
            }
            if result.hasPendingSave {
                if result.isSaving {
                    Text("画像を保存しています…")
                } else {
                    Button(result.saveFailureSummary + "　詳細…") {
                        Self.showNoticeAlert(title: result.saveFailureSummary, detail: result.message)
                    }
                    Button("もう一度保存する") { result.retrySave() }
                    Button("未保存の画像を破棄…", role: .destructive) { result.confirmDiscardUnsaved() }
                }
            }
            if result.unsavedCount > (result.hasPendingSave ? 1 : 0), !result.isSaving {
                let backlog = result.unsavedCount - (result.hasPendingSave ? 1 : 0)
                Text("保存できていない画像が\(backlog)枚あります")
                Button("\(backlog)枚をもう一度保存する") { result.retryUnsaved() }
                Button("\(backlog)枚を保存せずに消す…", role: .destructive) { result.confirmDiscardUnsaved(backlog: true) }
            }
            // 撮影・画像・設定の3つに分ける。状況で増える項目は、先頭に理由を添える。
            Section("撮影") {
                Button { OneClipModeActions.single() } label: {
                    Label("範囲をコピー", systemImage: "viewfinder")
                }
                    .disabled(!OneClipModeActions.canStartSingle)
                if capture.phase == .onboarding || capture.phase == .permission {
                    Button(capture.phase == .onboarding ? "撮影の案内を表示…" : "許可画面を表示…") {
                        capture.showPendingPrompt()
                    }
                }
                if capture.isWorking || [.selecting, .onboarding, .permission].contains(capture.phase) {
                    Button(capture.isRetryingCopy ? "再コピーをやめる" : "今の撮影をやめる") {
                        CapturePreferences.shared.pendingPermissionSetup = nil
                        capture.cancel()
                    }
                        .disabled(capture.phase == .writing)
                }
                if capture.problem != nil {
                    Button(capture.hasRetainedImage ? "コピーできていない画像があります。確認する…" : "撮影がうまくいきませんでした。内容を確認する…") {
                        capture.showCurrentProblem()
                    }
                }
                if let notice = collection.invalidationNotice {
                    Text(Self.menuSummary(notice))
                    Button("集めた画像が消えた理由を確認…") { collection.showPanel() }
                } else if collection.phase == .idle || (collection.phase == .ready &&
                            (collection.isCopiedCurrent || !collection.isFull)) {
                    Button { OneClipModeActions.collection() } label: {
                        Label(OneClipModeActions.collectionEntryTitle, systemImage: "square.stack")
                    }
                    .disabled(!OneClipModeActions.canStartCollection)
                }
                if collection.phase == .onboarding || collection.phase == .permission {
                    Button(collection.phase == .onboarding ? "撮影の案内を表示…" : "許可画面を表示…") {
                        NativeCaptureInterface.shared.focusCapturePrompt(owner: .collection)
                    }
                    Button("今の撮影をやめる") {
                        CapturePreferences.shared.pendingPermissionSetup = nil
                        collection.cancelOperation()
                    }
                } else if collection.isActive {
                    Text(Self.menuSummary(collection.contentStatusText))
                    if !collection.statusText.isEmpty && collection.statusText != collection.contentStatusText {
                        Text(Self.menuSummary(collection.statusText))
                    }
                    Button("集めた画像を確認・編集…") { collection.showPanel() }
                    if collection.isCopiedCurrent {
                        if !collection.isFull {
                            Button("コピーした画像にもう1枚足す…") { collection.beginOrAdd() }.disabled(!collection.canAdd)
                        }
                    } else if collection.hasRetainedImages {
                        Button("最初から集め直す…") { OneClipModeActions.newCollection() }
                            .disabled(!collection.canEdit)
                    }
                    Button(collection.needsEndConfirmation ? "集めてコピーを終える…" : "集めてコピーを終える") {
                        collection.showPanel(); CollectionPanelController.shared.requestClose()
                    }.disabled(!collection.canEndSession)
                }
                if collection.externalOperationBlocked(), collection.isActive {
                    Text(Self.menuSummary(collection.blockedOperationMessage ?? "範囲をコピーの途中のため、集めた画像は見るだけです"))
                    Button("範囲をコピーの画像を確認…") { capture.showCurrentProblem() }
                        .disabled(capture.problem == nil)
                }
                if UnreleasedFeatures.isVisible {
                    switch recording.phase {
                    case .idle:
                        Button { OneClipModeActions.recording() } label: {
                            Label("範囲を録画…", systemImage: "record.circle")
                        }
                            .disabled(!recording.canBegin)
                    case .permission:
                        Button("許可画面を表示…") { NativeCaptureInterface.shared.focusPermission(owner: .recording) }
                        Button("録画をやめる") {
                            CapturePreferences.shared.pendingPermissionSetup = nil
                            recording.cancel()
                        }
                    case .selecting, .countdown:
                        Button("録画をやめる") { recording.cancel() }
                    case .recording:
                        Text("録画中 \(recording.elapsedText)")
                        Button("録画を止める") { recording.stop() }
                    case .finalizing:
                        Text("録画を保存しています…")
                    }
                }
            }
            Section("画像") {
                if result.canAddRegionToLatest {
                    Button("最新の画像にもう1か所足す…", systemImage: "plus.square.on.square") { result.addRegionToLatest() }
                }
                if annotation.isOpen && (annotation.image != nil || annotation.isWorking || result.latestURL == nil) {
                    Button("コメント・記号の編集画面を表示…", systemImage: "text.bubble") { annotation.show() }
                } else if result.latestURL != nil {
                    Button("最新の画像にコメント・記号を追加…", systemImage: "text.bubble") { result.annotateLatest() }
                        .disabled(result.isSaving || result.hasPendingSave)
                }
                if result.latestURL != nil {
                    Button("「プレビュー」アプリで編集…", systemImage: "square.and.pencil") { result.editLatest() }
                        .disabled(result.isSaving || result.hasPendingSave || annotation.blocksCapture)
                }
                Button("保存フォルダを開く", systemImage: "folder") { result.openFolder() }
                if UnreleasedFeatures.isVisible {
                    if clipEditor.isOpen {
                        Button("録画の編集画面を表示…") { clipEditor.show() }
                    } else {
                        Button("最新の録画を編集…") {
                            if let url = recording.latestRecordingURL { Task { await clipEditor.open(url: url) } }
                        }
                            .disabled(recording.latestRecordingURL == nil || recording.isActive)
                    }
                    Menu("録画と動画") {
                        Button("最新の録画をFinderで表示") { recording.revealLatest() }
                            .disabled(recording.latestRecordingURL == nil)
                        Button("編集した動画をFinderで表示") {
                            if let url = clipEditor.lastExportURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        }
                            .disabled(clipEditor.lastExportURL == nil)
                        Button("録画の保存フォルダを開く") { recording.openFolder() }
                    }
                    PostLatestImageMenu(destinations: preferences.postDestinations,
                        disabled: result.latestURL == nil || result.isSaving || result.hasPendingSave
                            || annotation.blocksCapture)
                }
            }
            Section("設定") {
                Button { CaptureSettingsController.shared.show() } label: {
                    Label("設定…", systemImage: "slider.horizontal.3")
                }
                    .disabled(capture.isWorking || capture.phase == .selecting || capture.phase == .permission || capture.phase == .onboarding || NativeCaptureInterface.shared.hasDiscardConfirmation || collection.isWorking || collection.phase == .selecting || collection.phase == .onboarding || collection.phase == .permission || NativeCaptureInterface.shared.collectionPresentationBlocksEntry)
                    .keyboardShortcut(",")
                Button("使い方…", systemImage: "questionmark.circle") { OneClipModeActions.usageGuide() }
                    .disabled(NativeCaptureInterface.shared.hasDiscardConfirmation || capture.isWorking || collection.isWorking
                              || capture.phase == .selecting || collection.phase == .selecting)
                #if !APP_STORE
                Button("アップデートを確認…", systemImage: "arrow.triangle.2.circlepath") { updates.checkForUpdates(channel: .stable) }
                    .disabled(!updates.canCheckForUpdates)
                if updates.hasPostponedInstallation {
                    Text(updates.presentationStatus)
                    Button("更新して再起動") { updates.resumeInstallationIfReady() }
                        .disabled(!updates.canResumeInstallation)
                }
                #endif
                Menu("OneClipについて") {
                    Button("バージョン情報") {
                        // メニューバー常駐アプリは前面化しないと情報パネルが裏に開く。
                        NSApp.activate(ignoringOtherApps: true)
                        NSApp.orderFrontStandardAboutPanel(nil)
                    }
                    Link("困ったとき（サポート）…", destination: URL(string: "https://github.com/TaigaShinohara/OneClip/issues")!)
                    Link("プライバシーポリシー…", destination: URL(string: "https://github.com/TaigaShinohara/OneClip/blob/main/PRIVACY.md")!)
                }
            }
            #if DEBUG
            Divider()
            if M7ClipLab.isEnabled {
                Button("M7 安全な編集試験…") { M7ClipLab.shared.show() }
            }
            if M3FailureLab.isEnabled {
                Button("M3 安全な失敗試験…") { M3FailureLab.shared.show() }
                    .disabled(NativeCaptureInterface.shared.collectionConfirmationPending)
            }
            if M2FailureLab.isEnabled {
                Button("M2 安全な失敗試験…") { M2FailureLab.shared.show() }
                    .disabled(capture.phase == .selecting || NativeCaptureInterface.shared.hasDiscardConfirmation)
            }
            Button("M1 練習画面を開く…") { NativeCaptureInterface.shared.showPractice() }
                .disabled(capture.isWorking || capture.phase == .selecting || NativeCaptureInterface.shared.hasDiscardConfirmation || M2FailureLab.isEnabled || M3FailureLab.isEnabled)
            if !M2FailureLab.isEnabled && !M3FailureLab.isEnabled {
                Menu("M3 試用の架空画面") {
                    ForEach(M3PracticeStage.allCases, id: \.self) { stage in
                        Button(stage.menuTitle) { NativeCaptureInterface.shared.showPractice(stage: stage) }
                            .disabled(capture.isWorking || collection.isWorking || capture.phase == .selecting || collection.phase == .selecting || NativeCaptureInterface.shared.captureEntryBlocked)
                    }
                    Divider()
                    Button("設定結果の通知診断…") { CaptureSettingsController.shared.showNotificationDiagnostics() }
                        .disabled(!CaptureSettingsController.shared.canShowNotificationDiagnostics)
                }
            }
            Button("M0 検証パネル…") { M0LabController.shared.show() }
                .disabled(collection.isActive || collection.isWorking || capture.isWorking || capture.phase == .selecting || NativeCaptureInterface.shared.hasDiscardConfirmation || keys.desiredChord != nil || M2FailureLab.isEnabled || M3FailureLab.isEnabled)
            #endif
            Divider()
            Button("OneClipを終了") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        } label: {
            if recording.phase == .recording || recording.phase == .finalizing {
                Label("OneClip・録画中", systemImage: "record.circle.fill")
            } else {
                Label(collection.hasRetainedImages ? "OneClip・\(collection.assets.count)枚" : "OneClip", systemImage: "viewfinder")
            }
        }
        .menuBarExtraStyle(.menu)
        #if DEBUG
        .commands {
            CommandMenu("試験") {
                if !M2FailureLab.isEnabled && !M3FailureLab.isEnabled {
                    ForEach(M3PracticeStage.allCases, id: \.self) { stage in
                        Button(stage.menuTitle) { NativeCaptureInterface.shared.showPractice(stage: stage) }
                            .disabled(capture.isWorking || collection.isWorking || capture.phase == .selecting || collection.phase == .selecting || NativeCaptureInterface.shared.captureEntryBlocked)
                    }
                    Button("設定結果の通知診断…") { CaptureSettingsController.shared.showNotificationDiagnostics() }
                        .disabled(!CaptureSettingsController.shared.canShowNotificationDiagnostics)
                }
                if M3FailureLab.isEnabled {
                    Button("M3 安全な失敗試験を表示") { M3FailureLab.shared.show() }
                        .keyboardShortcut("d", modifiers: [.command, .shift])
                        .disabled(NativeCaptureInterface.shared.collectionConfirmationPending)
                }
                if M2FailureLab.isEnabled {
                    Button("M2 安全な失敗試験を表示") { M2FailureLab.shared.show() }
                        .disabled(NativeCaptureInterface.shared.hasDiscardConfirmation)
                }
            }
        }
        #endif
    }

    /// ネイティブメニューが極端に横長になるのを防ぐため、1文目または指定文字数で簡潔にまとめる。
    private static func menuSummary(_ text: String, maxLength: Int = 34) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstSentence = trimmed.split(separator: "。", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? trimmed
        guard firstSentence.count > maxLength else { return firstSentence }
        return String(firstSentence.prefix(maxLength)) + "…"
    }

    @MainActor
    private static func showNoticeAlert(title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

@MainActor
final class OneClipAppDelegate: NSObject, NSApplicationDelegate {
    private var awaitingQuitDecision = false
    private var stateSubscriptions: Set<AnyCancellable> = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if CommandLine.arguments.contains("--m0-self-test"), !M2FailureLab.isEnabled, !M3FailureLab.isEnabled {
            Task { await M0RuntimeChecks.run() }
            return
        }
        // 安全な編集試験は、保存先の掃除・ショートカット登録・初回案内を行わず、一時フォルダだけを使う。
        if M7RecordLab.isEnabled { Task { await M7RecordLab.shared.run() }; return }
        if M7ClipLab.isEnabled {
            if M7ClipLab.isSelfTest { Task { await M7ClipLab.shared.runSelfTest() } } else { M7ClipLab.shared.show() }
            return
        }
        #endif
        let launchDate = Date()
        Task.detached(priority: .utility) { CaptureArchive().removeStaleStagingFiles(createdBefore: launchDate) }
        Task.detached(priority: .utility) { RecordingArchive().removeStaleWorkingFiles(createdBefore: launchDate) }
        let capture = SingleCaptureCoordinator.shared
        let interface = NativeCaptureInterface.shared
        let collection = CollectionCaptureCoordinator.shared
        CaptureSettingsController.shared.canShowAdditional = {
            !collection.isWorking && ![.selecting, .onboarding, .permission].contains(collection.phase) && !interface.collectionPresentationBlocksEntry
        }
        interface.settingsBlockCapture = {
            if CaptureSettingsController.shared.blocksCapture { return true }
            #if DEBUG
            if M2FailureLab.isEnabled, M2FailureLab.shared.isVisible { return true }
            if M3FailureLab.isEnabled, M3FailureLab.shared.isVisible { return true }
            #endif
            return false
        }
        collection.externalOperationBlocked = {
            capture.isWorking || capture.hasRetainedImage || [.selecting, .onboarding, .permission].contains(capture.phase)
        }
        collection.externalWorkInProgress = {
            capture.isWorking || [.selecting, .onboarding, .permission].contains(capture.phase)
        }
        collection.externalOperationMessage = {
            capture.hasRetainedImage ? "範囲をコピーの画像がまだコピーできていません。メニューから確認して、もう一度コピーするか消してください。"
                : "範囲をコピーの処理が終わるまで、集めてコピーは使えません。少し待ってください。"
        }
        collection.recoverExternalOperation = { capture.showCurrentProblem() }
        capture.prepareExternalCapture = { collection.prepareForSingleCapture() }
        let result = CaptureResultController.shared
        let annotation = CaptureAnnotationController.shared
        capture.externalRetainedBytes = {
            try CaptureRetainedImageBudget.sum(collection.retainedImageBytes, result.retainedImageBytes,
                                                annotation.retainedImageBytes)
        }
        collection.externalRetainedBytes = {
            try CaptureRetainedImageBudget.sum(result.retainedImageBytes, annotation.retainedImageBytes)
        }
        result.externalRetainedBytes = {
            try CaptureRetainedImageBudget.sum(capture.retainedImageBytes, collection.retainedImageBytes,
                                                annotation.retainedImageBytes)
        }
        capture.objectWillChange.sink { [weak collection] _ in
            MainActor.assumeIsolated { collection?.objectWillChange.send() }
        }.store(in: &stateSubscriptions)
        CaptureResultController.shared.objectWillChange.sink { [weak capture, weak collection] _ in
            MainActor.assumeIsolated {
                capture?.objectWillChange.send()
                collection?.objectWillChange.send()
            }
        }.store(in: &stateSubscriptions)
        annotation.canOpen = {
            !RecordingCoordinator.shared.isActive && !capture.isWorking && !capture.hasRetainedImage && !collection.isWorking && collection.canStartSingle
                && !CaptureWorkerSlot.shared.isOccupied
                && ![.selecting, .permission, .onboarding].contains(capture.phase)
                && ![.selecting, .permission, .onboarding].contains(collection.phase)
                && !interface.hasDiscardConfirmation && !interface.collectionConfirmationPending
        }
        annotation.returnToWork = { interface.returnToLatestExternalApplication() }
        result.canStartCollectionFromLatest = { collection.canStartFromSavedImage }
        result.startCollectionFromLatest = { url, scale in
            collection.beginFromSavedImage { limits, extra in
                let asset = try CaptureAnnotationRenderer.load(from: url, limits: limits, retainingExtraBytes: extra)
                return M0ImageAsset(image: asset.image, scale: scale)
            }
        }
        annotation.externalRetainedBytes = {
            try CaptureRetainedImageBudget.sum(capture.retainedImageBytes, collection.retainedImageBytes,
                                                result.retainedImageBytes)
        }
        annotation.objectWillChange.sink { [weak capture, weak collection] _ in
            MainActor.assumeIsolated {
                capture?.objectWillChange.send()
                collection?.objectWillChange.send()
            }
        }.store(in: &stateSubscriptions)
        let updates = AppUpdateController.shared
        interface.updateBlocksCapture = { updates.isInstalling }
        let recording = RecordingCoordinator.shared
        let clipEditor = ClipEditorController.shared
        // 録画の間と、編集した動画の書き出し中は、他の撮影を始めない。
        interface.recordingBlocksCapture = { recording.isActive || clipEditor.isExporting }
        interface.recordingEnvironmentDidChange = { _ in
            recording.environmentDidChange()
            clipEditor.environmentDidChange()
        }
        clipEditor.onReadFailure = { interface.showFeedback($0) }
        recording.onRecorded = { url in Task { await clipEditor.open(url: url) } }
        clipEditor.objectWillChange.sink { [weak recording] _ in
            MainActor.assumeIsolated {
                recording?.objectWillChange.send()
                interface.notifyEntryGateChanged()
            }
        }.store(in: &stateSubscriptions)
        recording.externalBlocked = {
            capture.isWorking || capture.hasRetainedImage
                || [.selecting, .onboarding, .permission].contains(capture.phase)
                || collection.isWorking || ![.idle, .ready].contains(collection.phase)
                || collection.pendingReplacement != nil
                || CaptureWorkerSlot.shared.isOccupied || interface.captureEntryBlocked
                || annotation.blocksCapture || annotation.isWorking || updates.isInstalling
        }
        recording.activityDidChange = {
            interface.notifyEntryGateChanged()
            annotation.objectWillChange.send()
        }
        for publisher in [capture.objectWillChange, collection.objectWillChange, annotation.objectWillChange,
                          updates.objectWillChange] {
            publisher.sink { [weak recording] _ in
                MainActor.assumeIsolated { recording?.objectWillChange.send() }
            }.store(in: &stateSubscriptions)
        }
        updates.installationLockWillChange = { ProductHotKeyController.shared.discardQueuedPresses() }
        updates.activityProvider = {
            var activity = AppUpdateActivity()
            activity.captureWorking = capture.isWorking
            activity.recordingActive = recording.isActive
            activity.videoExporting = clipEditor.isExporting
            activity.videoDirty = clipEditor.isDirty
            activity.captureSelecting = capture.phase == .selecting || collection.phase == .selecting
            activity.capturePermissionOrGuide = [.permission, .onboarding].contains(capture.phase)
                || [.permission, .onboarding].contains(collection.phase)
            activity.retainedSingleImage = capture.hasRetainedImage
            activity.workerOccupied = CaptureWorkerSlot.shared.isOccupied
            activity.resultSaving = CaptureResultController.shared.isSaving
            activity.pendingSave = CaptureResultController.shared.hasAnyUnsaved
            activity.annotationWorking = annotation.isWorking
            activity.annotationDirty = annotation.isDirty || annotation.hasDraftChanges
            activity.collectionWorking = collection.isWorking
            activity.collectionNeedsConfirmation = collection.needsEndConfirmation
            activity.replacementPending = collection.pendingReplacement != nil
            activity.confirmationVisible = interface.hasDiscardConfirmation || interface.collectionConfirmationPending
                || CaptureSettingsController.shared.hasPresentedSheet
            activity.recordingShortcut = ProductHotKeyController.shared.settingsInteractionBlocked
            activity.installing = updates.isInstalling
            return activity
        }
        annotation.interactionBlocked = { updates.isInstalling }
        updates.objectWillChange.sink { [weak capture, weak collection, weak annotation] _ in
            MainActor.assumeIsolated {
                capture?.objectWillChange.send()
                collection?.objectWillChange.send()
                annotation?.objectWillChange.send()
            }
        }.store(in: &stateSubscriptions)
        let keys = ProductHotKeyController.shared
        keys.deliveryAllowed = {
            OneClipModeActions.entry(canStart: OneClipModeActions.canStartSingle) != .ignore
        }
        keys.onPressed = { OneClipModeActions.single() }
        keys.collectionDeliveryAllowed = {
            OneClipModeActions.entry(canStart: OneClipModeActions.canStartCollection) != .ignore
        }
        keys.onCollectionPressed = { OneClipModeActions.collection() }
        keys.recordingDeliveryAllowed = {
            // 録画中の再押下は停止。未出力の編集は理由を示して編集画面を前面へ戻すため届ける。
            let clipEditor = ClipEditorController.shared
            return RecordingCoordinator.shared.isActive || clipEditor.isExporting || clipEditor.isDirty
                || OneClipModeActions.entry(canStart: RecordingCoordinator.shared.canBegin) != .ignore
        }
        keys.onRecordingPressed = { OneClipModeActions.recordingKey() }
        #if DEBUG
        keys.reservedChords = {
            M0LabController.shared.hotKey.isRegistered
                ? [HotKeyChord(keyCode: 25, modifiers: UInt32(controlKey | optionKey | cmdKey))] : []
        }
        if M2FailureLab.isEnabled { M2FailureLab.shared.show(); return }
        if M3FailureLab.isEnabled { M3FailureLab.shared.show(); return }
        #endif
        keys.start()
        if !interface.resumePermissionSetupIfNeeded() { interface.showWelcomeIfNeeded() }
        #if DEBUG && ONECLIP_M3_SETTINGS_TRIAL
        // Explicit, separately identified Debug artifact; keep the normal settings path.
        CaptureSettingsController.shared.show()
        #endif
    }

    func applicationProtectedDataWillBecomeUnavailable(_ notification: Notification) {
        NativeCaptureInterface.shared.protectedDataWillBecomeUnavailable()
        #if DEBUG
        M0LabController.shared.invalidate(hide: true)
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let updates = AppUpdateController.shared
        guard updates.prepareForApplicationTermination() else { return .terminateCancel }
        let reply = terminationReply(sender)
        if reply == .terminateCancel { updates.applicationTerminationCancelled() }
        return reply
    }

    private func terminationReply(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !awaitingQuitDecision else { return .terminateLater }
        let annotation = CaptureAnnotationController.shared
        let recording = RecordingCoordinator.shared
        guard recording.phase != .recording, recording.phase != .finalizing else {
            return refuseQuit("録画中です", detail: "録画を停止して保存が終わってから、もう一度終了してください。")
        }
        recording.prepareToQuit()
        let clipEditor = ClipEditorController.shared
        guard !clipEditor.isExporting else {
            return refuseQuit("動画を書き出しています", detail: "書き出しが終わるか取り消してから、もう一度終了してください。")
        }
        guard clipEditor.confirmDiscard() else { return .terminateCancel }
        // Never refuse to quit (or to log out) without saying why.
        guard !annotation.isWorking else {
            return refuseQuit("画像を処理しています", detail: "処理が終わってから、もう一度終了してください。")
        }
        guard CaptureResultController.shared.prepareToQuit() else { return .terminateCancel }
        let interface = NativeCaptureInterface.shared
        guard !interface.collectionConfirmationPending, !interface.hasDiscardConfirmation else {
            return refuseQuit("確認が残っています", detail: "表示中の確認に回答してから、もう一度終了してください。")
        }
        let capture = SingleCaptureCoordinator.shared
        let collection = CollectionCaptureCoordinator.shared
        guard capture.phase != .writing, collection.phase != .writing else {
            return refuseQuit("画像をコピーしています", detail: "処理が終わってから、もう一度終了してください。")
        }
        capture.prepareToQuit(); collection.prepareToQuit()
        // The annotation question comes last and the editor closes only once the quit is certain.
        guard capture.hasRetainedImage || collection.needsEndConfirmation else {
            guard annotation.confirmDiscard() else { return .terminateCancel }
            annotation.invalidate()
            return .terminateNow
        }
        awaitingQuitDecision = true
        interface.confirmEndAll(singleImage: capture.hasRetainedImage, collectionCount: collection.assets.count,
                                hasCandidate: collection.pendingReplacement != nil) { [weak self] confirmed in
            let quit = confirmed && annotation.confirmDiscard()
            if quit { annotation.invalidate(); capture.stop(); collection.stop() }
            Task { @MainActor [weak self] in
                self?.awaitingQuitDecision = false
                if !quit { AppUpdateController.shared.applicationTerminationCancelled() }
                sender.reply(toApplicationShouldTerminate: quit)
            }
        }
        return .terminateLater
    }

    private func refuseQuit(_ title: String, detail: String) -> NSApplication.TerminateReply {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "戻る")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        return .terminateCancel
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !AppUpdateController.shared.isInstalling else { return true }
        let capture = SingleCaptureCoordinator.shared
        let collection = CollectionCaptureCoordinator.shared
        let interface = NativeCaptureInterface.shared
        if interface.hasDiscardConfirmation || interface.collectionConfirmationPending { return true }
        if capture.problem != nil { capture.showCurrentProblem() }
        else if RecordingCoordinator.shared.phase == .permission { interface.focusPermission(owner: .recording) }
        else if capture.phase == .onboarding || capture.phase == .permission { capture.showPendingPrompt() }
        else if collection.phase == .onboarding || collection.phase == .permission {
            interface.focusCapturePrompt(owner: .collection)
        }
        else if collection.isActive || collection.invalidationNotice != nil { collection.showPanel() }
        else if !capture.isWorking && !collection.isWorking && capture.phase != .selecting { OneClipModeActions.usageGuide() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        CaptureAnnotationController.shared.invalidate()
        CaptureResultController.shared.environmentDidChange()
        ProductHotKeyController.shared.stop()
        CaptureSettingsController.shared.hide()
        SingleCaptureCoordinator.shared.stop()
        CollectionCaptureCoordinator.shared.stop()
        NativeCaptureInterface.shared.stopEnvironmentMonitoring()
        #if DEBUG
        if M2FailureLab.isEnabled || M3FailureLab.isEnabled { M2FailureLab.shared.stop() }
        if M3FailureLab.isEnabled { M3FailureLab.shared.stop() }
        M0LabController.shared.stop()
        #endif
    }
}

@MainActor
enum OneClipModeActions {
    static var canStartSingle: Bool {
        let single = SingleCaptureCoordinator.shared
        return single.canBegin && !single.hasRetainedImage && CollectionCaptureCoordinator.shared.canStartSingle
            && !NativeCaptureInterface.shared.captureEntryBlocked
    }
    static var canStartCollection: Bool {
        let single = SingleCaptureCoordinator.shared
        let collection = CollectionCaptureCoordinator.shared
        return !single.isWorking && !single.hasRetainedImage
            && ![.selecting, .onboarding, .permission].contains(single.phase)
            && !NativeCaptureInterface.shared.captureEntryBlocked && !collection.isWorking
            && [.idle, .ready].contains(collection.phase) && collection.pendingReplacement == nil
    }
    static var collectionEntryTitle: String {
        let collection = CollectionCaptureCoordinator.shared
        if collection.isCopiedCurrent { return "新しく集めてコピー…" }
        return collection.hasRetainedImages ? "集めた画像に追加…" : "集めてコピー…"
    }
    /// 開始できない撮影操作を無言で捨てず、止めている画面へ案内する。
    enum Entry: Equatable { case start, showEditor, showPrompt, ignore }
    static func entry(canStart: Bool, editing: Bool, promptPending: Bool, interactionBlocked: Bool) -> Entry {
        if canStart { return .start }
        if interactionBlocked { return .ignore }
        if editing { return .showEditor }
        return promptPending ? .showPrompt : .ignore
    }
    static func entry(canStart: Bool) -> Entry {
        let single = SingleCaptureCoordinator.shared.phase
        let collection = CollectionCaptureCoordinator.shared.phase
        return entry(canStart: canStart, editing: CaptureAnnotationController.shared.blocksCapture,
                     promptPending: [.onboarding, .permission].contains(single)
                        || [.onboarding, .permission].contains(collection),
                     interactionBlocked: AppUpdateController.shared.isInstalling
                        || NativeCaptureInterface.shared.hasDiscardConfirmation
                        || NativeCaptureInterface.shared.collectionConfirmationPending)
    }
    private static func explain(_ entry: Entry, editorMessage: String) {
        switch entry {
        case .showEditor: NativeCaptureInterface.shared.explainAnnotationBlock(editorMessage)
        case .showPrompt:
            if [.onboarding, .permission].contains(CollectionCaptureCoordinator.shared.phase) {
                NativeCaptureInterface.shared.focusCapturePrompt(owner: .collection)
            } else {
                SingleCaptureCoordinator.shared.showPendingPrompt()
            }
        case .start, .ignore: break
        }
    }
    private static let editingCaptureMessage = "コメント・記号の編集中は撮影できません。編集画面を閉じてください"
    /// 録画の間は他の撮影を始めず、理由を示す。
    private static func explainRecording() -> Bool {
        let recording = RecordingCoordinator.shared
        guard recording.isActive else { return false }
        if recording.phase == .permission {
            NativeCaptureInterface.shared.showFeedback("録画の許可画面を閉じてから撮影してください")
            NativeCaptureInterface.shared.focusPermission(owner: .recording)
            return true
        }
        NativeCaptureInterface.shared.showFeedback(recording.phase == .recording
            ? "録画中は撮影できません。メニューか録画中の表示から停止してください"
            : "録画の準備・保存中は撮影できません")
        return true
    }
    /// 録画キー：録画していなければ開始、選択・カウントダウン・録画中なら停止（選択・カウントダウンは取消）。
    /// 許可画面の表示中は取り消さず、許可画面を前面に戻す（単発の許可画面と同じ）。
    static func recordingKey() {
        let recording = RecordingCoordinator.shared
        if recording.phase == .permission { NativeCaptureInterface.shared.focusPermission(owner: .recording) }
        else if recording.isActive { recording.stop() } else { self.recording() }
    }
    static func recording() {
        let recording = RecordingCoordinator.shared
        guard !recording.isActive else { return }
        let clipEditor = ClipEditorController.shared
        if clipEditor.isExporting || clipEditor.isDirty {
            // 書き出していない編集を、次の録画の編集画面で置き換えない。
            NativeCaptureInterface.shared.showFeedback(clipEditor.isExporting
                ? "動画の書き出し中は録画できません"
                : "書き出していない編集があります。保存するか編集画面を閉じてから録画してください")
            clipEditor.show()
            return
        }
        let route = entry(canStart: recording.canBegin)
        guard route == .start else {
            if route == .ignore {
                NativeCaptureInterface.shared.showFeedback(NativeCaptureInterface.shared.captureBlockedExplanation)
            } else {
                explain(route, editorMessage: "コメント・記号の編集中は録画できません。編集画面を閉じてください")
            }
            return
        }
        #if DEBUG
        if M2FailureLab.isEnabled || M3FailureLab.isEnabled { return }
        #endif
        recording.begin()
    }
    static func single() {
        if explainRecording() { return }
        let route = entry(canStart: canStartSingle)
        guard route == .start else { explain(route, editorMessage: editingCaptureMessage); return }
        SingleCaptureCoordinator.shared.begin()
    }
    static func usageGuide() {
        let route = entry(canStart: false)
        guard route == .ignore else {
            explain(route, editorMessage: "コメント・記号の編集中は使い方を開けません。編集画面を閉じてください")
            return
        }
        NativeCaptureInterface.shared.showUsageGuide()
    }
    static func collection() {
        if explainRecording() { return }
        let route = entry(canStart: canStartCollection)
        guard route == .start else { explain(route, editorMessage: editingCaptureMessage); return }
        #if DEBUG
        if M2FailureLab.isEnabled { return }
        #endif
        CollectionCaptureCoordinator.shared.beginFromShortcut()
    }
    static func newCollection() {
        let collection = CollectionCaptureCoordinator.shared
        guard collection.canEdit else { return }
        if collection.needsEndConfirmation {
            collection.showPanel(); CollectionPanelController.shared.requestNewSession()
        } else { collection.beginNewSession() }
    }
}
