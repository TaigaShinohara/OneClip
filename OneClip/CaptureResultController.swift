import AppKit
import Combine
import ImageIO
import SwiftUI

enum CaptureResultMode: Hashable { case single, collection, annotation }

/// A detached worker publishes only an independent, immutable bitmap, never an ImageIO source.
private struct ResultThumbnailBitmap: @unchecked Sendable {
    let image: CGImage
    let bytes: Int
}

@MainActor
private final class ResultThumbnail {
    let image: NSImage
    let bytes: Int
    init(_ bitmap: ResultThumbnailBitmap) {
        image = NSImage(cgImage: bitmap.image, size: NSSize(width: bitmap.image.width, height: bitmap.image.height))
        bytes = bitmap.bytes
    }
}

@MainActor
private final class ResultThumbnailBorrow {
    weak var thumbnail: ResultThumbnail?
    init(_ thumbnail: ResultThumbnail) { self.thumbnail = thumbnail }
}

private struct ResultSaveOutput: Sendable {
    let url: URL?
    let thumbnail: ResultThumbnailBitmap?
    let reused: Bool
    var failure: SaveFailureReason = .other
}

/// 保存失敗の利用者向け分類。パス・OSのエラー文字列・画像内容は持たず、固定の案内だけを返す。
enum SaveFailureReason: Sendable, Equatable {
    case noSpace, notPermitted, unsafeFolder, other

    init(_ error: Error) {
        switch error as? CaptureArchive.ArchiveError {
        case .noSpace: self = .noSpace
        case .notPermitted: self = .notPermitted
        case .invalidSource: self = .unsafeFolder
        default: self = .other
        }
    }

    /// 先頭に句点付きで連結できる補足文。分類できない場合は空。
    var guidance: String {
        switch self {
        case .noSpace: "Macの空き容量を増やしてから、もう一度保存してください"
        case .notPermitted: "保存先のフォルダへの書き込みを許可して、もう一度保存してください"
        case .unsafeFolder: "安全のため保存しませんでした。保存先が別のフォルダやファイルに置き換わっていないか確認してください"
        case .other: ""
        }
    }
}

/// A single pending PNG is owned until its worker finishes or a failed save is resolved.
/// The thumbnail owns only a downsampled image; saved images are represented by URLs.
@MainActor
final class CaptureResultController: ObservableObject {
    /// Internal test dependencies only. Normal initialization always uses the fixed trusted
    /// Preview resolver and Launch Services; no preference or launch argument selects a backend.
    struct PreviewServices: Sendable {
        typealias Completion = @MainActor @Sendable (Bool) -> Void
        let resolveApplication: @Sendable () -> URL?
        let launch: @MainActor @Sendable (URL, URL, @escaping Completion) -> Void
        let errorPresenter: (@MainActor @Sendable () -> Void)?

        static var live: PreviewServices {
            PreviewServices(resolveApplication: { TrustedPreviewApplication.verifiedURL() },
                launch: { target, application, completion in
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = true
                    NSWorkspace.shared.open([target], withApplicationAt: application, configuration: configuration) { _, error in
                        let failed = error != nil
                        // Only a fixed success/failure crosses back from the OS callback.
                        Task { @MainActor in completion(failed) }
                    }
                }, errorPresenter: nil)
        }
    }

    /// SNS投稿の外部作用。テストだけが差し替える。アプリは投稿先へ何も送信せず、
    /// クリップボードへの再コピーと、固定URLをブラウザで開く操作だけを行う。
    struct SocialPostServices: Sendable {
        let copy: @MainActor @Sendable (Data) -> Bool
        let open: @MainActor @Sendable (URL) -> Bool
        let isBlocked: @MainActor @Sendable () -> Bool
        let announce: @MainActor @Sendable (String) -> Void
        let presentError: (@MainActor @Sendable (String, String) -> Void)?

        /// `guide` は投稿画面を開いた後の案内。画面表示と読み上げの両方を担う。
        static func live(guide: @escaping @MainActor @Sendable (String) -> Void = {
            // ブラウザが前面になるまでの時間を含めて読めるように、通常より長く残す。
            NativeCaptureInterface.shared.showFeedback($0, duration: .seconds(6))
        }) -> SocialPostServices {
            SocialPostServices(copy: { png in
                    let clipboard = GeneralCaptureClipboard()
                    return clipboard.writePNG(png, expectedChangeCount: clipboard.changeCount).writeAccepted
                }, open: { NSWorkspace.shared.open($0) },
                isBlocked: {
                    AppUpdateController.shared.isInstalling || CaptureAnnotationController.shared.blocksCapture
                }, announce: guide, presentError: nil)
        }
    }

    static let shared = CaptureResultController()

    @Published private(set) var latestURL: URL?
    @Published private(set) var hasPendingSave = false
    @Published private(set) var isSaving = false
    @Published private(set) var message = ""
    /// 失効で未保存画像を破棄した案内。次の結果を受け取るか、利用者が閉じるまで残す。
    @Published private(set) var lossNotice: String?
    /// 失効した時点で書込み中だった結果。書込み結果の記録と案内だけに使う。
    private var interruptedSave: (id: UUID, reason: String)?
    var isPreviewVisible: Bool { panel?.isVisible == true }
    private let archive: CaptureArchive
    private let previewsEnabled: Bool
    private let limits: M0ImageLimits
    private let save: @Sendable (Data) throws -> URL
    private let opener: (@MainActor (URL) -> Void)?
    private let previewServices: PreviewServices
    private let postServices: SocialPostServices
    private let preferences: CapturePreferences
    private(set) var postWorkerReserveBytes = 0
    let securityTrace: CaptureSecurityTrace
    var externalRetainedBytes: @MainActor () throws -> Int = { 0 }
    nonisolated static let maximumThumbnailDimension = 480
    nonisolated static let maximumThumbnailBitmapBytes = 480 * 480 * 4
    // Decoder bitmap, drawing context and makeImage output may all own distinct stores.
    nonisolated static let thumbnailWorkspaceReserveBytes = 3 * 480 * 480 * 4
    nonisolated static let editWorkspaceReserveBytes = 65_536
    private(set) var saveWorkerPNGBytes = 0
    private(set) var workerThumbnailReserveBytes = 0
    private(set) var editWorkerReserveBytes = 0
    private var pendingPNG: Data?
    /// 保存に失敗したまま次の撮影へ進んだ画像（D19）。消すか保存できるまでメモリに残し、画像の予算へ含める。
    private struct UnsavedImage { let id: UUID; let mode: CaptureResultMode; let png: Data }
    @Published private var unsavedImages: [UnsavedImage] = []
    private var unsavedBytes: Int { unsavedImages.reduce(0) { Self.saturatingSum($0, $1.png.count) } }
    var unsavedCount: Int { unsavedImages.count + (hasPendingSave && !isSaving ? 1 : 0) }
    /// 保存中・保存失敗・後回しにした未保存の画像のどれかが残っている。
    var hasAnyUnsaved: Bool { hasPendingSave || !unsavedImages.isEmpty }
    private var captureScale = 1.0
    /// この完成画像の保存が終わったら、続けて注釈の編集画面を開く。
    private var annotateAfterSaving: UUID?
    /// 「もう1か所足す」の接続先。製品の起動時だけ接続する。
    var canStartCollectionFromLatest: @MainActor () -> Bool = { false }
    var startCollectionFromLatest: @MainActor (URL, Double) -> Void = { _, _ in }
    var openAnnotation: (@MainActor () -> Void)?
    // 最初の句点で省略すると、保存失敗でも「コピーしました」だけが残ってしまう。
    var saveFailureSummary: String {
        copied ? "コピー済み・保存できませんでした" : "コピー・保存できませんでした"
    }
    private var copied = false
    private var thumbnail: ResultThumbnail?
    private var retiredThumbnails: [ResultThumbnailBorrow] = []
    var thumbnailHeldBytes: Int { thumbnail?.bytes ?? 0 }
    var retiredThumbnailBytes: Int {
        retiredThumbnails.reduce(0) { Self.saturatingSum($0, $1.thumbnail?.bytes ?? 0) }
    }
    /// Conservative owner estimate, including PNG aliases and UI borrows until actual release.
    /// Two worker PNG stores cover the immutable input and an ImageIO/CFData bridge reserve.
    var retainedImageBytes: Int {
        [pendingPNG?.count ?? 0, unsavedBytes, saveWorkerPNGBytes, workerThumbnailReserveBytes, editWorkerReserveBytes, postWorkerReserveBytes,
         thumbnailHeldBytes, retiredThumbnailBytes].reduce(0, Self.saturatingSum)
    }
    private var editingURL: URL?
    private var panel: NSPanel?
    private var dismissal: Task<Void, Never>?
    private var revision = UUID()
    private var recordID = UUID()
    private var captureID = UUID()
    private var mode = CaptureResultMode.single
    private var previewDismissed = false
    /// ポインタが小窓に乗っている間は、自動で閉じない。
    private var previewHovering = false
    private struct SavedResult: Sendable {
        let id: UUID
        let url: URL
        var editingURL: URL?
    }
    // At most one URL record per capture mode, never an image history.
    private var savedResults: [CaptureResultMode: SavedResult] = [:]
    private var pendingExistingResult: SavedResult?
    private var traceMode: CaptureSecurityTrace.Mode {
        switch mode { case .single: return .single; case .collection: return .collection; case .annotation: return .annotation }
    }

    init(archive: CaptureArchive = CaptureArchive(), previewsEnabled: Bool = true,
         securityTrace: CaptureSecurityTrace = .disabled, limits: M0ImageLimits = .init(),
         saver: (@Sendable (Data) throws -> URL)? = nil,
         opener: (@MainActor (URL) -> Void)? = nil,
         previewServices: PreviewServices = .live,
         postServices: SocialPostServices = .live(),
         preferences: CapturePreferences = .shared) {
        self.archive = archive
        self.previewsEnabled = previewsEnabled
        self.securityTrace = securityTrace
        self.limits = limits
        self.opener = opener
        self.previewServices = previewServices
        self.postServices = postServices
        self.preferences = preferences
        save = saver ?? { try archive.save($0) }
    }

    private static func saturatingSum(_ left: Int, _ right: Int) -> Int {
        guard left >= 0, right >= 0 else { return Int.max }
        let result = left.addingReportingOverflow(right)
        return result.overflow ? Int.max : result.partialValue
    }

    private func retireThumbnail() {
        retiredThumbnails.removeAll { $0.thumbnail == nil }
        if let thumbnail, !retiredThumbnails.contains(where: { $0.thumbnail === thumbnail }) {
            retiredThumbnails.append(ResultThumbnailBorrow(thumbnail))
        }
        thumbnail = nil
    }

    func receive(_ png: Data, copied: Bool, id: UUID = UUID(), mode: CaptureResultMode = .single, scale: Double = 1) {
        let incomingMode: CaptureSecurityTrace.Mode
        switch mode { case .single: incomingMode = .single; case .collection: incomingMode = .collection; case .annotation: incomingMode = .annotation }
        guard !isSaving else {
            securityTrace.record(.resultReceived, mode: incomingMode, outcome: .rejected)
            return
        }
        securityTrace.record(.resultReceived, mode: incomingMode, outcome: .accepted)
        lossNotice = nil
        interruptedSave = nil
        // 保存できなかった画像は消さずに後回しにする。同じ内容のコピーし直しなら、新しい方だけを保存する。
        if let png = pendingPNG, hasPendingSave, captureID != id || self.mode != mode {
            unsavedImages.append(UnsavedImage(id: captureID, mode: self.mode, png: png))
        }
        if annotateAfterSaving != id { annotateAfterSaving = nil }
        recordID = UUID()
        captureID = id
        captureScale = scale
        self.mode = mode
        dismissPreview()
        previewDismissed = false
        self.copied = copied
        pendingExistingResult = savedResults[mode].flatMap { $0.id == id ? $0 : nil }
        // A previously saved path is only a candidate until the worker verifies its current
        // owned regular file and exact PNG bytes. Never claim success from fileExists alone.
        latestURL = nil
        editingURL = nil
        // Data is an immutable alias of the already produced PNG; this handoff does not copy it.
        pendingPNG = png
        hasPendingSave = true
        savePendingImage(afterCapture: true)
    }

    /// 後回しにした画像を古い順に保存する。最新の画像や小窓は変えない。
    func retryUnsaved() {
        guard !isSaving, !unsavedImages.isEmpty else { return }
        let images = unsavedImages
        let largest = images.map(\.png.count).max() ?? 0
        let reserve = largest.multipliedReportingOverflow(by: 2)
        guard !reserve.overflow, let external = try? externalRetainedBytes(),
              let total = try? CaptureRetainedImageBudget.sum(retainedImageBytes, reserve.partialValue, external),
              total <= limits.maximumImageBytes else {
            message = "メモリが足りず保存できませんでした。ほかの処理が終わってから、もう一度保存してください"
            return
        }
        let identifier = recordID
        let workerSave = save
        saveWorkerPNGBytes = reserve.partialValue
        isSaving = true
        Task { @MainActor [weak self] in
            let pngs = images.map { ($0.id, $0.png) }
            let saved = await Task.detached(priority: .userInitiated) {
                pngs.compactMap { id, png in (autoreleasepool { try? workerSave(png) }) == nil ? nil : id }
            }.value
            guard let self else { return }
            self.saveWorkerPNGBytes = 0
            self.isSaving = false
            guard self.recordID == identifier else { return }
            self.unsavedImages.removeAll { saved.contains($0.id) }
            self.message = self.unsavedImages.isEmpty ? "保存できていなかった画像を保存しました"
                : "まだ保存できない画像が\(self.unsavedImages.count)枚あります。Macの空き容量を確認してください"
        }
    }

    func discardUnsavedBacklog() {
        guard !isSaving else { return }
        unsavedImages.removeAll()
    }

    /// 次に受け取る完成画像の保存が終わったら、注釈の編集画面を開く。
    func annotate(afterSaving id: UUID) { annotateAfterSaving = id }

    /// 最新が「範囲をコピー」の画像で、集めた画像の途中でもない時だけ、続きを足せる。
    var canAddRegionToLatest: Bool {
        mode == .single && latestURL != nil && !isSaving && !hasPendingSave && canStartCollectionFromLatest()
    }
    func addRegionToLatest() {
        guard canAddRegionToLatest, let url = latestSourceURL else { return }
        startCollectionFromLatest(url, captureScale)
    }

    func retrySave() { savePendingImage(afterCapture: false) }

    private func savePendingImage(afterCapture: Bool) {
        guard let png = pendingPNG, !isSaving else { return }
        let workerBytes = png.count.multipliedReportingOverflow(by: 2)
        let total: Int
        do {
            let external = try externalRetainedBytes()
            guard external >= 0, !workerBytes.overflow else { throw M0ImageError.memoryLimit }
            total = try CaptureRetainedImageBudget.sum(retainedImageBytes, workerBytes.partialValue,
                     Self.thumbnailWorkspaceReserveBytes, external)
            guard limits.maximumImageBytes > 0, total <= limits.maximumImageBytes else { throw M0ImageError.memoryLimit }
        } catch {
            let result = copied ? (afterCapture ? "コピーしました。" : "") : "コピーできませんでした。"
            message = result + "メモリが足りず保存できませんでした。ほかの処理が終わってから、もう一度保存してください"
            securityTrace.record(.archiveOutcome, mode: traceMode, phase: .writing, outcome: .rejected)
            annotateAfterSaving = nil
            showPreview(afterCapture: afterCapture)
            return
        }
        let identifier = recordID
        let existing = pendingExistingResult
        let workerSave = save
        let workerArchive = archive
        let trace = securityTrace
        let workerMode = traceMode
        previewDismissed = false
        saveWorkerPNGBytes = workerBytes.partialValue
        workerThumbnailReserveBytes = Self.thumbnailWorkspaceReserveBytes
        isSaving = true
        message = afterCapture
            ? (copied ? "コピーしました。保存しています…" : "コピーできませんでした。保存しています…")
            : "保存を再試行しています…"
        trace.record(.archiveQueued, mode: workerMode, phase: .writing)
        // 続けて編集画面を開く時は、小窓を一瞬だけ出さない。
        if annotateAfterSaving == nil { showPreview() }
        Task { @MainActor [weak self] in
            let output = await Task.detached(priority: .userInitiated) {
                trace.record(.archiveStarted, mode: workerMode, phase: .writing)
                let output = autoreleasepool {
                    let url: URL?
                    let reused: Bool
                    var failure = SaveFailureReason.other
                    if let existing, (try? workerArchive.matchesSavedCapture(existing.url, png: png)) == true {
                        url = existing.url
                        reused = true
                    } else {
                        do { url = try workerSave(png) } catch { url = nil; failure = SaveFailureReason(error) }
                        reused = false
                    }
                    return ResultSaveOutput(url: url, thumbnail: Self.makeThumbnailBitmap(png), reused: reused, failure: failure)
                }
                // The input and ImageIO temporaries are no longer used after this actual worker return.
                trace.record(.archiveReturned, mode: workerMode, phase: .writing,
                             outcome: output.url == nil ? .failure : (output.reused ? .unchanged : .success))
                return output
            }.value
            guard let self else { return }
            var reservationsHeld = true
            defer {
                // Invalidation may have dropped pendingPNG much earlier; keep these reservations
                // until the real detached worker has returned and its output has been handled.
                if reservationsHeld {
                    self.saveWorkerPNGBytes = 0
                    self.workerThumbnailReserveBytes = 0
                    self.isSaving = false
                }
            }
            guard self.recordID == identifier else {
                trace.record(.archiveOutcome, mode: workerMode, phase: .writing, outcome: .stale)
                self.finishInterruptedSave(identifier, output: output, existing: existing)
                return
            }
            if !self.previewDismissed, let bitmap = output.thumbnail {
                self.retireThumbnail()
                self.thumbnail = ResultThumbnail(bitmap)
            }
            if let url = output.url {
                self.latestURL = url
                if output.reused {
                    self.editingURL = existing?.editingURL
                } else {
                    self.editingURL = nil
                    self.savedResults[self.mode] = SavedResult(id: self.captureID, url: url)
                }
                self.pendingExistingResult = nil
                self.pendingPNG = nil
                self.hasPendingSave = false
                let success = afterCapture ? "コピー・保存しました" : "保存しました。再コピーはしていません"
                self.message = (self.copied ? success : "保存しました。コピーはできませんでした")
                    + (self.unsavedImages.isEmpty ? "" : "。前の画像\(self.unsavedImages.count)枚はまだ保存できていません")
                trace.record(.archiveOutcome, mode: workerMode, phase: .writing, outcome: .accepted)
            } else {
                let base = self.copied
                    ? (afterCapture ? "コピーしました。保存できませんでした" : "保存できませんでした。再コピーはしていません")
                    : "コピー・保存ができませんでした"
                let hint = output.failure.guidance
                self.message = hint.isEmpty ? base : base + "。" + hint
                trace.record(.archiveOutcome, mode: workerMode, phase: .writing, outcome: .rejected)
            }
            reservationsHeld = false
            self.saveWorkerPNGBytes = 0
            self.workerThumbnailReserveBytes = 0
            self.isSaving = false
            // Root view values are immutable snapshots; rebuild only after the saving gate is
            // released so a failed save exposes enabled explicit retry/discard controls.
            let opensEditor = self.annotateAfterSaving == self.captureID && self.latestURL != nil
            self.annotateAfterSaving = nil
            // 編集画面を開けた場合は小窓を閉じた扱いになり、下の表示は行われない。
            if opensEditor { if let open = self.openAnnotation { open() } else { self.annotateLatest() } }
            self.showPreview(afterCapture: afterCapture)
        }
    }

    func prepareToQuit() -> Bool {
        guard hasAnyUnsaved || isSaving else { return true }
        let alert = NSAlert()
        alert.messageText = isSaving ? "画像を保存しています" : "まだ保存できていない画像があります"
        alert.informativeText = isSaving ? "保存が終わってから、もう一度終了してください。" : "もう一度保存するか、保存せずに終了できます。保存せずに終了すると、この画像はなくなります。"
        alert.addButton(withTitle: isSaving ? "戻る" : "もう一度保存")
        if !isSaving {
            alert.addButton(withTitle: "終了をやめる")
            alert.addButton(withTitle: "保存せずに終了")
        }
        NSApp.activate(ignoringOtherApps: true)
        let choice = alert.runModal()
        if !isSaving, choice == .alertThirdButtonReturn { discardUnsaved(); discardUnsavedBacklog(); return true }
        if !isSaving, choice == .alertFirstButtonReturn {
            if hasPendingSave { retrySave() } else { retryUnsaved() }
        }
        return false
    }

    /// モーダル表示中に撮影や失効があっても、別の画像を破棄しない。
    func confirmDiscardUnsaved(backlog: Bool = false, confirm: ((Int) -> Bool)? = nil) {
        let pending = recordID
        let previous = unsavedImages.map(\.id)
        let count = backlog ? previous.count : (hasPendingSave ? 1 : 0)
        guard count > 0, !isSaving else { return }
        let accepted: Bool
        if let confirm {
            accepted = confirm(count)
        } else {
            let alert = NSAlert()
            alert.messageText = backlog ? "前の未保存画像\(count)枚を破棄しますか？" : "この画像の保存をやめますか？"
            alert.informativeText = "破棄すると保存を再試行できません。クリップボードの内容は変わりません。"
            let keep = alert.addButton(withTitle: "残す")
            alert.addButton(withTitle: "破棄").hasDestructiveAction = true
            alert.window.defaultButtonCell = keep.cell as? NSButtonCell
            keep.keyEquivalent = "\u{1B}"
            NSApp.activate(ignoringOtherApps: true)
            accepted = alert.runModal() == .alertSecondButtonReturn
        }
        guard accepted, !isSaving, pending == recordID else { return }
        if backlog {
            if previous == unsavedImages.map(\.id) { discardUnsavedBacklog() }
        } else if hasPendingSave {
            discardUnsaved()
        }
    }

    func discardUnsaved() {
        securityTrace.record(.resultInvalidated, mode: traceMode, outcome: .cancelled)
        recordID = UUID()
        // An invalidated disk worker still owns its PNG until actual completion.
        pendingPNG = nil
        pendingExistingResult = nil
        hasPendingSave = false
        dismissPreview()
    }

    func dismissPreview() {
        previewDismissed = true
        previewHovering = false
        revision = UUID()
        dismissal?.cancel()
        dismissal = nil
        let wasVisible = panel?.isVisible == true
        panel?.orderOut(nil)
        panel?.contentView = nil
        if wasVisible { securityTrace.record(.resultPreviewHidden, mode: traceMode) }
        retireThumbnail()
    }

    func environmentDidChange(_ event: CaptureEnvironmentEvent? = nil) {
        let reason = event?.lossReason ?? CaptureEnvironmentEvent.unspecifiedLossReason
        if !unsavedImages.isEmpty || (pendingPNG != nil && !isSaving) {
            lossNotice = reason + "、保存できていなかった画像が消えました。この画像はもう保存できないので、必要なら撮り直してください"
        }
        unsavedImages.removeAll()
        annotateAfterSaving = nil
        if pendingPNG != nil {
            if isSaving {
                interruptedSave = (recordID, reason)
                lossNotice = reason + "、保存中の画像をメモリから消しました。保存できたかどうかを確認しています"
            }
        }
        // Saved files intentionally persist; in-memory screen content does not.
        discardUnsaved()
    }

    func acknowledgeLoss() { lossNotice = nil }

    /// 失効後に戻った書込み。画像や小画像は採用せず、保存できたファイルの場所だけを記録する。
    private func finishInterruptedSave(_ identifier: UUID, output: ResultSaveOutput, existing: SavedResult?) {
        guard let interrupted = interruptedSave, interrupted.id == identifier else { return }
        interruptedSave = nil
        if let url = output.url {
            latestURL = url
            editingURL = output.reused ? existing?.editingURL : nil
            if !output.reused { savedResults[mode] = SavedResult(id: captureID, url: url) }
            // 利用者が案内を閉じた後に、同じ案内を出し直さない。
            if lossNotice != nil { lossNotice = interrupted.reason + "、画面の表示は閉じました。画像の保存は終わっています" }
        } else {
            lossNotice = interrupted.reason + "、保存できていなかった画像が消えました。この画像はもう保存できないので、必要なら撮り直してください"
        }
    }

    func openFolder() {
        do {
            try archive.createDirectory()
            NSWorkspace.shared.open(archive.directory)
        } catch {
            showError("保存フォルダを開けませんでした", detail: "Macの空き容量が足りているか確認してから、もう一度お試しください。")
        }
    }

    func savedURL(for id: UUID, mode: CaptureResultMode) -> URL? {
        guard let record = savedResults[mode], record.id == id,
              FileManager.default.fileExists(atPath: record.url.path) else { return nil }
        return record.url
    }

    /// 注釈と投稿の元画像。標準「プレビュー」用の編集コピーがあれば、塗りつぶし等が
    /// 抜け落ちないようそれを使う。読めない場合も原本へは戻さず、呼び出し側が失敗にする。
    private var latestSourceURL: URL? { latestURL == nil ? nil : (editingURL ?? latestURL) }

    func annotateLatest() {
        guard !AppUpdateController.shared.isInstalling else { return }
        guard let url = latestSourceURL else { return }
        let editor = CaptureAnnotationController.shared
        if editor.open(url) { dismissPreview() }
        // The current document stayed open (kept by choice, or still working): just return to it.
        else if editor.isOpen { editor.show() }
        else { showError("コメントの編集画面を開けませんでした", detail: editor.statusText) }
    }

    func editLatest() {
        guard !AppUpdateController.shared.isInstalling else { return }
        guard let original = latestURL, !isSaving, !hasPendingSave else { return }
        // This method is a fresh explicit edit action, including the menu after auto-hide.
        // Stale view callbacks are separately fenced by their captured revision token.
        previewDismissed = false
        do {
            let total = try CaptureRetainedImageBudget.sum(retainedImageBytes,
                Self.editWorkspaceReserveBytes, externalRetainedBytes())
            guard limits.maximumImageBytes > 0, total <= limits.maximumImageBytes else { throw M0ImageError.memoryLimit }
        } catch {
            message = "メモリが足りず、編集用の画像を用意できませんでした。ほかの処理が終わってから、もう一度お試しください"
            showPreview()
            return
        }
        let identifier = recordID
        let existingEditingURL = editingURL
        let workerArchive = archive
        let trace = securityTrace
        let workerMode = traceMode
        editWorkerReserveBytes = Self.editWorkspaceReserveBytes
        isSaving = true // The same admission and quit fence covers this real disk worker.
        message = "編集用の画像を用意しています…元の画像は保存されています"
        showPreview()
        Task { @MainActor [weak self] in
            let target = await Task.detached(priority: .userInitiated) { () -> URL? in
                trace.record(.editCopyStarted, mode: workerMode, phase: .writing)
                let result: URL? = autoreleasepool {
                    do {
                        try workerArchive.validateSavedFile(original)
                        if let existingEditingURL {
                            // A broken or replaced copy must not block editing for good: make a new one.
                            do {
                                try workerArchive.validateSavedFile(existingEditingURL)
                                return existingEditingURL
                            } catch {}
                        }
                        return try workerArchive.makeEditingCopy(of: original)
                    } catch { return nil }
                }
                trace.record(.editCopyReturned, mode: workerMode, phase: .writing,
                             outcome: result == nil ? .failure : .success)
                return result
            }.value
            guard let self else { return }
            var reservationHeld = true
            defer {
                if reservationHeld { self.editWorkerReserveBytes = 0; self.isSaving = false }
            }
            // An invalidation or a close never permits a late Preview launch or error dialog.
            // Track a published copy even if the preview was dismissed meanwhile, so it is reused
            // instead of piling up. Only a late Preview launch or error dialog is suppressed.
            guard self.recordID == identifier else { return }
            if let target {
                self.editingURL = target
                self.savedResults[self.mode]?.editingURL = target
            }
            reservationHeld = false
            self.editWorkerReserveBytes = 0
            self.isSaving = false
            guard !self.previewDismissed else { return }
            guard self.recordID == identifier, !self.previewDismissed else { return }
            guard let target else {
                self.message = "編集用の画像を用意できませんでした。元の画像は保存されています。Macの空き容量を確認して、もう一度お試しください"
                self.showPreview()
                return
            }
            if let opener = self.opener {
                self.dismissPreview()
                guard self.recordID == identifier else { return }
                opener(target)
            } else {
                self.openInPreview(target, identifier: identifier)
            }
        }
    }

    /// 最新の保存画像を再コピーし、成功した場合だけ投稿画面を開く。貼り付けと投稿は利用者が行う。
    func postLatest(to destination: SocialPostDestination) {
        guard !postServices.isBlocked(), !isSaving, !hasPendingSave, let source = latestSourceURL else { return }
        let maximumBytes: Int
        do {
            let used = try CaptureRetainedImageBudget.sum(retainedImageBytes, externalRetainedBytes())
            // The snapshot and the pasteboard item can each hold one copy of the PNG.
            maximumBytes = (limits.maximumImageBytes - used) / 2
            guard used >= 0, maximumBytes > 0 else { throw M0ImageError.memoryLimit }
        } catch {
            presentPostError("画像をコピーできませんでした",
                              detail: "メモリが足りませんでした。ほかの処理が終わってから、もう一度お試しください。")
            return
        }
        let identifier = recordID
        let workerArchive = archive
        let usesEditingCopy = source != latestURL
        postWorkerReserveBytes = maximumBytes * 2
        isSaving = true // Same admission and quit fence as the other disk workers.
        Task { @MainActor [weak self] in
            let png = await Task.detached(priority: .userInitiated) {
                try? workerArchive.readSavedPNG(source, maximumBytes: maximumBytes)
            }.value
            guard let self else { return }
            defer { self.postWorkerReserveBytes = 0 }
            self.isSaving = false
            // An invalidation or a newer capture never permits a late copy, browser or dialog.
            guard self.recordID == identifier, !self.postServices.isBlocked() else { return }
            guard let png, self.postServices.copy(png) else {
                self.presentPostError("画像をコピーできませんでした",
                    detail: "\(destination.title)の投稿画面は開いていません。" + (usesEditingCopy
                        ? "「プレビュー」アプリで編集した画像を読み込めませんでした（編集前の画像は代わりにコピーしません）。保存フォルダを開いて確認してください。"
                        : "保存した画像は残っています。もう一度お試しください。"))
                return
            }
            guard self.postServices.open(destination.composeURL) else {
                self.presentPostError("\(destination.title)の投稿画面を開けませんでした",
                    detail: "画像はコピーできています。ブラウザで\(destination.title)の投稿画面を開き、⌘と Vを同時に押して貼り付けてください。")
                return
            }
            self.message = "⌘Vで画像を貼り付けて投稿"
            self.postServices.announce(self.message)
        }
    }

    /// 小画像からの投稿。行き先が複数なら選択メニューを出し、選ばれた場合だけ小画像を閉じる。
    private func postFromPreview(_ destinations: [SocialPostDestination], token: UUID) {
        guard revision == token else { return }
        var chosen = destinations.count == 1 ? destinations.first : nil
        if destinations.count > 1 {
            // The menu tracks synchronously; the auto-hide must not remove its panel meanwhile.
            dismissal?.cancel()
            // NSMenuItem.target is weak, so keep the receiver alive while the menu tracks.
            let menu = PostDestinationMenu()
            chosen = withExtendedLifetime(menu) { menu.choose(destinations) }
            guard revision == token else { return }
        }
        guard let chosen else { showPreview(); return }
        dismissPreview()
        postLatest(to: chosen)
    }

    private func presentPostError(_ title: String, detail: String) {
        if let present = postServices.presentError { present(title, detail) }
        else { showError(title, detail: detail) }
    }

    private func openInPreview(_ target: URL, identifier: UUID) {
        guard recordID == identifier, !previewDismissed else { return }
        let presentation = revision
        // Verification owns only the fixed application URL and policy. Keep disk/code-signature
        // work off MainActor; a close, another capture or a newer action cancels this open intent.
        let services = previewServices
        Task { @MainActor [weak self] in
            let application = await Task.detached(priority: .userInitiated) {
                services.resolveApplication()
            }.value
            guard let self, self.recordID == identifier, !self.previewDismissed,
                  self.revision == presentation else { return }
            guard let application else {
                self.presentPreviewOpenError()
                return
            }
            guard self.recordID == identifier, !self.previewDismissed, self.revision == presentation else { return }
            // Hiding for this open belongs to the same intent. Capture its resulting generation
            // before launch so every subsequent close, edit, receipt or invalidation fences the
            // delayed completion too, even when the saved capture's record ID is unchanged.
            self.dismissPreview()
            let completionPresentation = self.revision
            services.launch(target, application) { [weak self] failed in
                guard failed, let self, self.recordID == identifier,
                      self.revision == completionPresentation else { return }
                self.presentPreviewOpenError(editing: true)
            }
        }
    }

    private func presentPreviewOpenError(editing: Bool = false) {
        if let present = previewServices.errorPresenter { present() }
        else {
            showError("「プレビュー」アプリを開けませんでした", detail: editing
                ? "保存フォルダを開いて、編集用の画像を自分で開いてください。元の画像は保存されています。"
                : "保存フォルダを開いて、画像を自分で開いてください。元の画像は保存されています。")
        }
    }

    private func showPreview(afterCapture: Bool = false) {
        dismissal?.cancel()
        revision = UUID()
        let token = revision
        guard previewsEnabled, !previewDismissed else { return }
        if panel == nil {
            let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 296, height: 248),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = true
            window.isRestorable = false
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel = window
        }
        let hint = afterCapture && copied && !preferences.hasSeenPasteHint ? "⌘V で貼り付け" : nil
        let previewMessage = hint.map { message + "　" + $0 } ?? message
        let hosting = NSHostingView(rootView: CaptureResultView(
            image: thumbnail, securityTrace: securityTrace, mode: traceMode,
            isCurrent: { [weak self] in self?.revision == token && self?.previewDismissed == false },
            message: previewMessage, failed: hasPendingSave, saving: isSaving,
            edit: { [weak self] in guard self?.revision == token else { return }; self?.annotateLatest() },
            addRegion: canAddRegionToLatest ? { [weak self] in
                guard self?.revision == token else { return }; self?.addRegionToLatest()
            } : nil,
            openFolder: { [weak self] in guard self?.revision == token else { return }; self?.openFolder() },
            postTitle: preferences.postDestinations.count == 1
                ? "\(preferences.postDestinations[0].title)に投稿" : "投稿…",
            post: !UnreleasedFeatures.isVisible || preferences.postDestinations.isEmpty || hasPendingSave ? nil
                : { [weak self, destinations = preferences.postDestinations] in
                    self?.postFromPreview(destinations, token: token)
                },
            hoverChanged: { [weak self] hovering in self?.previewHoverChanged(hovering, token: token) },
            close: { [weak self] in guard self?.revision == token else { return }; self?.dismissPreview() },
            retry: { [weak self] in guard self?.revision == token else { return }; self?.retrySave() },
            discard: { [weak self] in guard self?.revision == token else { return }; self?.confirmDiscardUnsaved() }))
        panel?.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let fittingHeight = max(248, min(ceil(hosting.fittingSize.height), 440))
        panel?.setContentSize(NSSize(width: 296, height: fittingHeight))
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main,
           let panel {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width - 20, y: frame.minY + 20))
        }
        panel?.orderFrontRegardless()
        if panel?.isVisible == true {
            if hint != nil { preferences.hasSeenPasteHint = true }
            securityTrace.record(.resultPreviewShown, mode: traceMode)
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: previewMessage, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        previewHovering = false
        scheduleDismissal(token: token)
    }

    /// 設定した時間が過ぎたら小窓を閉じる。保存の途中・失敗の確認中・ポインタが乗っている間・
    /// VoiceOverの使用中、または「自分で閉じるまで」の設定では閉じない。
    private func scheduleDismissal(token: UUID) {
        dismissal?.cancel()
        dismissal = nil
        guard !hasPendingSave, !isSaving, !previewHovering, !previewDismissed,
              !NSWorkspace.shared.isVoiceOverEnabled,
              let seconds = preferences.resultPopupDuration.seconds else { return }
        dismissal = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard self?.revision == token else { return }
            self?.dismissPreview()
        }
    }

    private func previewHoverChanged(_ hovering: Bool, token: UUID) {
        guard revision == token, !previewDismissed else { return }
        previewHovering = hovering
        if hovering { dismissal?.cancel(); dismissal = nil }
        else { scheduleDismissal(token: token) }
    }

    private func showError(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    nonisolated private static func makeThumbnailBitmap(_ png: Data) -> ResultThumbnailBitmap? {
        guard let source = CGImageSourceCreateWithData(png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let decoded = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumThumbnailDimension,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary), decoded.width > 0, decoded.height > 0,
              decoded.width <= maximumThumbnailDimension, decoded.height <= maximumThumbnailDimension,
              decoded.bitsPerComponent == 8, decoded.bitsPerPixel == 32,
              !decoded.bitmapInfo.contains(.floatComponents),
              decoded.bytesPerRow >= decoded.width * 4,
              decoded.bytesPerRow <= maximumThumbnailDimension * 4,
              decoded.bytesPerRow * decoded.height <= maximumThumbnailBitmapBytes,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: decoded.width, height: decoded.height,
                bitsPerComponent: 8, bytesPerRow: decoded.width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        guard context.bitsPerComponent == 8, context.bitsPerPixel == 32,
              context.bytesPerRow >= decoded.width * 4,
              context.bytesPerRow <= maximumThumbnailDimension * 4,
              context.bytesPerRow * context.height <= maximumThumbnailBitmapBytes else { return nil }
        context.draw(decoded, in: CGRect(x: 0, y: 0, width: decoded.width, height: decoded.height))
        guard let independent = context.makeImage(), independent.width == decoded.width,
              independent.height == decoded.height, independent.bitsPerComponent == 8, independent.bitsPerPixel == 32,
              !independent.bitmapInfo.contains(.floatComponents), independent.bytesPerRow >= independent.width * 4,
              independent.bytesPerRow <= maximumThumbnailDimension * 4,
              independent.bytesPerRow * independent.height <= maximumThumbnailBitmapBytes else { return nil }
        // This bitmap's owned storage is independent of the PNG, ImageIO source and decoder.
        return ResultThumbnailBitmap(image: independent, bytes: independent.bytesPerRow * independent.height)
    }

}

private struct CaptureResultView: View {
    let image: ResultThumbnail?
    let securityTrace: CaptureSecurityTrace
    let mode: CaptureSecurityTrace.Mode
    let isCurrent: @MainActor () -> Bool
    let message: String
    let failed: Bool
    let saving: Bool
    let edit: () -> Void
    let addRegion: (() -> Void)?
    let openFolder: () -> Void
    let postTitle: String
    let post: (() -> Void)?
    let hoverChanged: (Bool) -> Void
    let close: () -> Void
    let retry: () -> Void
    let discard: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top) {
                if saving {
                    ProgressView().controlSize(.small)
                } else if failed {
                    Image(systemName: "exclamationmark.triangle")
                        .accessibilityHidden(true)
                }
                Text(message).font(.callout.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .help(failed || saving ? "小窓を閉じます。保存状況はメニューで確認できます" : "小窓を閉じます。保存した画像は残ります。あとからメニューでも使えます")
                    .accessibilityLabel("小窓を閉じる")
            }
            Button(action: edit) {
                Group {
                    if let image { ResultThumbnailView(thumbnail: image, trace: securityTrace, mode: mode, isCurrent: isCurrent) }
                    else { Image(systemName: "photo").font(.largeTitle) }
                }
                .frame(maxWidth: .infinity).frame(height: 144)
                .background(.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .buttonStyle(.plain).disabled(failed || saving)
            .accessibilityLabel("撮った画像にコメント・記号を追加")
            if failed {
                if !saving {
                    HStack {
                        Button("もう一度保存", systemImage: "arrow.clockwise", action: retry)
                        Button("破棄…", role: .destructive, action: discard)
                            .accessibilityLabel("この未保存画像の破棄を確認")
                    }
                    .font(.callout)
                }
            } else {
                HStack(spacing: 8) {
                    Button("コメント・記号を追加", systemImage: "text.bubble", action: edit)
                    Button(action: openFolder) { Image(systemName: "folder") }
                        .help("保存フォルダを開く")
                        .accessibilityLabel("保存フォルダを開く")
                }
                .font(.callout).disabled(saving)
                if let addRegion {
                    Button("もう1か所足す", systemImage: "plus", action: addRegion)
                        .font(.callout)
                        .help("この画像を1枚目にして、続きの範囲を選びます。4か所まで1枚にまとめられます")
                }
                if let post {
                    Button(postTitle, action: post)
                        .controlSize(.small).disabled(saving)
                        .help("画像をコピーして投稿画面を開きます。⌘Vで貼り付けて投稿してください")
                }
                Text("閉じた後もメニューから編集できます")
                    .font(.caption).foregroundStyle(OneClipSecondary())
            }
        }
        .onHover(perform: hoverChanged)
        .padding(16).frame(width: 296)
        .fixedSize(horizontal: false, vertical: true)
        .tint(scheme.yohaku.accent)
        .background(scheme.yohaku.surface, in: RoundedRectangle(cornerRadius: YohakuDimens.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: YohakuDimens.cardRadius, style: .continuous).strokeBorder(contrast == .increased ? scheme.yohaku.controlBorder : scheme.yohaku.hairline))
    }
}


/// メニューバーと「保存とデータの扱い」で共用する投稿の入口。投稿先が未選択なら何も表示しない。
struct PostLatestImageMenu: View {
    let destinations: [SocialPostDestination]
    let disabled: Bool

    var body: some View {
        if !UnreleasedFeatures.isVisible {
            EmptyView()
        } else if destinations.count == 1, let only = destinations.first {
            Button("最新画像を\(only.title)に投稿") { CaptureResultController.shared.postLatest(to: only) }
                .disabled(disabled)
        } else if !destinations.isEmpty {
            Menu("最新画像を投稿") {
                ForEach(destinations) { destination in
                    Button(destination.title) { CaptureResultController.shared.postLatest(to: destination) }
                }
            }
            .disabled(disabled)
        }
    }
}

@MainActor
private final class PostDestinationMenu: NSObject {
    private var chosen: SocialPostDestination?

    func choose(_ destinations: [SocialPostDestination]) -> SocialPostDestination? {
        let menu = NSMenu()
        for destination in destinations {
            let item = NSMenuItem(title: "\(destination.title)に投稿", action: #selector(select(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = destination.rawValue
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        return chosen
    }

    @objc private func select(_ item: NSMenuItem) {
        chosen = (item.representedObject as? String).flatMap(SocialPostDestination.init(rawValue:))
    }
}

/// The actual AppKit paint boundary; onAppear is not evidence that an image was drawn.
private struct ResultThumbnailView: NSViewRepresentable {
    let thumbnail: ResultThumbnail
    let trace: CaptureSecurityTrace
    let mode: CaptureSecurityTrace.Mode
    let isCurrent: @MainActor () -> Bool
    func makeNSView(context: Context) -> ResultThumbnailDrawView { ResultThumbnailDrawView() }
    func updateNSView(_ view: ResultThumbnailDrawView, context: Context) {
        view.thumbnail = thumbnail; view.trace = trace; view.mode = mode; view.isCurrent = isCurrent
        view.needsDisplay = true
    }
}

@MainActor
private final class ResultThumbnailDrawView: NSView {
    var thumbnail: ResultThumbnail?
    var trace = CaptureSecurityTrace.disabled
    var mode = CaptureSecurityTrace.Mode.none
    var isCurrent: @MainActor () -> Bool = { false }
    override func draw(_ dirtyRect: NSRect) {
        guard isCurrent(), let thumbnail, NSGraphicsContext.current != nil,
              bounds.width > 0, bounds.height > 0,
              thumbnail.image.size.width > 0, thumbnail.image.size.height > 0 else { return }
        let factor = min(bounds.width / thumbnail.image.size.width, bounds.height / thumbnail.image.size.height)
        let size = NSSize(width: thumbnail.image.size.width * factor, height: thumbnail.image.size.height * factor)
        let rect = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                          width: size.width, height: size.height)
        thumbnail.image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        trace.record(.resultPreviewDraw, mode: mode)
    }
}
