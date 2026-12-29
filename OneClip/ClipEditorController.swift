import AppKit
import AVFoundation
import Combine
import Foundation

/// 録画後の編集画面（R17）。区間とUndo/Redoはメモリ上だけに持ち、閉じたら残さない（D23）。
/// 元の録画は変更せず、「保存してコピー」で別のMP4を保存してそのファイルURLをクリップボードへ渡す。
@MainActor
final class ClipEditorController: NSObject, ObservableObject, NSWindowDelegate {
    struct Services {
        var archive: RecordingArchive
        var minimumFreeBytes: Int64
        /// ファイルURLをクリップボードへ渡す。動画のデータそのものは載せない。
        var copyFile: @MainActor (URL) -> Bool
        /// 未出力の変更を破棄してよければ true（既定は編集に戻る）。
        var confirmDiscard: @MainActor () -> Bool
        var showsWindow: Bool
    }

    /// 時間軸の縮小画像の予算。枚数と一枚の最大の大きさを固定し、録画の長さで増やさない（T17）。
    nonisolated static let thumbnailCount = 12
    nonisolated static let thumbnailMaxSize = CGSize(width: 160, height: 90)
    nonisolated static let frameStep = 1.0 / 30.0

    @Published private(set) var sourceURL: URL?
    @Published private(set) var timeline: ClipTimeline?
    @Published private(set) var selectedIndex: Int?
    /// 再生位置（元の録画の時刻）。
    @Published private(set) var playhead: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isLoading = false
    @Published private(set) var isExporting = false
    @Published private(set) var statusText = ""
    @Published private(set) var thumbnails: [CGImage] = []
    /// 最後に「保存してコピー」で保存した動画。閉じても、次の書き出しまで覚えておく（メニューから表示できる）。
    @Published private(set) var lastExportURL: URL?
    /// 保存できたがコピーに失敗した。保存済みの動画でコピーだけをやり直せる（3.6）。
    @Published private(set) var copyFailed = false
    @Published private(set) var history = ClipEditHistory()

    let player = AVPlayer()
    private let services: Services
    private var savedSegments: [ClipSegment]?
    private var keyframes: [Double] = []
    private var operationID = UUID()
    private var itemRevision = 0
    private var exportJob: ClipExportJob?
    private var exportID: UUID?
    private var timeObserver: Any?
    private var keyMonitor: Any?
    private var window: NSWindow?

    init(services: Services) {
        self.services = services
        super.init()
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
                                                      queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.playerDidAdvance(time) }
        }
    }

    var onReadFailure: (@MainActor (String) -> Void)?

    var isOpen: Bool { sourceURL != nil }
    var canEdit: Bool { isOpen && !isLoading && !isExporting && timeline != nil }
    /// 書き出していない変更がある。最初は元の録画のままなので変更なし。
    var isDirty: Bool {
        guard let timeline else { return false }
        return timeline.segments != (savedSegments ?? [ClipSegment(start: 0, end: timeline.sourceDuration)])
    }
    var canSplit: Bool {
        guard canEdit, let timeline, let index = timeline.segmentIndex(containing: playhead) else { return false }
        let segment = timeline.segments[index]
        return playhead - segment.start >= ClipTimeline.minimumSegment - 1e-9
            && segment.end - playhead >= ClipTimeline.minimumSegment - 1e-9
    }
    var canDelete: Bool { canEdit && selectedIndex != nil && (timeline?.segments.count ?? 0) > 1 }

    // MARK: 開く・閉じる

    /// 録画を開く。開いている編集に未出力の変更があれば確認し、書き出し中は開かない。
    @discardableResult
    func open(url: URL) async -> Bool {
        if isOpen {
            guard requestClose() else { show(); return false }
        }
        let identifier = UUID()
        operationID = identifier
        sourceURL = url
        isLoading = true
        statusText = "録画を読み込んでいます…"
        showWindow()
        let asset = AVURLAsset(url: url)
        do {
            let duration = try await asset.load(.duration).seconds
            guard operationID == identifier else { return false }
            guard duration.isFinite, duration >= ClipTimeline.minimumSegment else { throw ClipExportError.unreadable }
            let frames = try await ClipExporter.keyframeTimes(asset: asset)
            guard operationID == identifier else { return false }
            keyframes = frames
            timeline = ClipTimeline(sourceDuration: duration)
            selectedIndex = 0
            playhead = 0
            isLoading = false
            statusText = "Spaceで再生・停止、Sで分割、Deleteで区間を削除"
            await rebuildPlayerItem()
            Task { await self.loadThumbnails(url: url, duration: duration, operationID: identifier) }
            return true
        } catch {
            guard operationID == identifier else { return false }
            close()
            statusText = ClipExportError.unreadable.message
            onReadFailure?(statusText)
            return false
        }
    }

    func show() {
        guard isOpen else { return }
        showWindow()
    }

    /// 閉じてよいかを確かめてから閉じる。書き出し中は閉じない。
    @discardableResult
    func requestClose() -> Bool {
        guard confirmDiscard() else { return false }
        close()
        return true
    }

    /// 閉じずに同意だけを得る（終了の途中で取り消された場合に編集を残すため）。
    func confirmDiscard() -> Bool {
        guard !isExporting else {
            statusText = "書き出しが終わるまで閉じられません。取り消す場合は「取消」を押してください"
            return false
        }
        guard isDirty else { return true }
        return services.confirmDiscard()
    }

    func close() {
        operationID = UUID()
        exportJob?.cancel()
        exportJob = nil
        exportID = nil
        isExporting = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        itemRevision &+= 1
        sourceURL = nil
        timeline = nil
        selectedIndex = nil
        playhead = 0
        isPlaying = false
        isLoading = false
        thumbnails = []
        keyframes = []
        savedSegments = nil
        copyFailed = false
        draftOrigin = nil
        history.reset()
        removeKeyMonitor()
        window?.orderOut(nil)
        window?.contentView = nil
    }

    /// ロック・スリープなど。書き出しを取り消し、再生を止める。編集の区間は残す。
    func environmentDidChange() {
        guard isOpen else { return }
        if isExporting { cancelExport() }
        pause()
    }

    // MARK: 再生

    func togglePlay() {
        guard canEdit, let timeline else { return }
        if isPlaying { pause(); return }
        if timeline.outputTime(forSource: playhead) >= timeline.outputDuration - Self.frameStep / 2 {
            seek(to: timeline.start)
        }
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    /// 元の時刻へ移動する。削除した部分なら次の区間の始めへ寄せる。
    func seek(to time: Double) {
        guard let timeline else { return }
        let value = timeline.nearestKept(min(max(0, time), timeline.sourceDuration))
        playhead = value
        selectedIndex = timeline.segmentIndex(containing: value) ?? selectedIndex
        let output = ClipExporter.cmTime(timeline.outputTime(forSource: value))
        player.seek(to: output, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// 書き出す動画の上で前後へ動かす（削除した部分は飛ばす）。
    func step(by seconds: Double) {
        guard let timeline, canEdit else { return }
        pause()
        let output = min(max(0, timeline.outputTime(forSource: playhead) + seconds), timeline.outputDuration)
        seek(to: timeline.sourceTime(forOutput: output))
    }

    func select(segmentAt index: Int) {
        guard let timeline, timeline.segments.indices.contains(index) else { return }
        selectedIndex = index
        if timeline.segmentIndex(containing: playhead) != index { seek(to: timeline.segments[index].start) }
    }

    private func playerDidAdvance(_ time: CMTime) {
        guard let timeline, isPlaying else { return }
        let source = timeline.sourceTime(forOutput: time.seconds)
        playhead = source
        selectedIndex = timeline.segmentIndex(containing: source) ?? selectedIndex
        if player.rate == 0 { isPlaying = false }
    }

    // MARK: 編集

    func splitAtPlayhead() {
        apply { timeline in
            guard let index = timeline.split(at: playhead) else { return nil }
            return index
        }
    }

    func deleteSelected() {
        guard let index = selectedIndex else { return }
        apply { timeline in
            guard timeline.delete(segmentAt: index) else { return nil }
            return min(index, timeline.segments.count - 1)
        }
        if let timeline, let selectedIndex { seek(to: timeline.segments[selectedIndex].start) }
    }

    func setStartAtPlayhead() { setStart(playhead) }
    func setEndAtPlayhead() { setEnd(playhead) }

    func setStart(_ time: Double) {
        apply { timeline in timeline.setStart(time) ? 0 : nil }
        if let timeline, playhead < timeline.start { seek(to: timeline.start) }
    }

    func setEnd(_ time: Double) {
        apply { timeline in timeline.setEnd(time) ? timeline.segments.count - 1 : nil }
        if let timeline, playhead > timeline.end { seek(to: timeline.end) }
    }

    // つまみのドラッグ。動かしている間は履歴に積まず、離した時に一つの操作として記録する。
    private var draftOrigin: [ClipSegment]?

    func setStartDraft(_ time: Double) { draft { $0.setStart(time) } }
    func setEndDraft(_ time: Double) { draft { $0.setEnd(time) } }

    private func draft(_ change: (inout ClipTimeline) -> Bool) {
        guard canEdit, var next = timeline else { return }
        if draftOrigin == nil { draftOrigin = next.segments; pause() }
        guard change(&next) else { return }
        timeline = next
        updateEditStatus()
        playhead = min(max(playhead, next.start), next.end)
    }

    func commitDraft() {
        guard let origin = draftOrigin else { return }
        draftOrigin = nil
        guard let timeline, timeline.segments != origin else { return }
        history.record(origin)
        selectedIndex = timeline.segmentIndex(containing: playhead) ?? 0
        Task { await rebuildPlayerItem() }
    }

    func undo() {
        guard canEdit, let timeline, let previous = history.undo(current: timeline.segments) else { return }
        replace(segments: previous)
    }

    func redo() {
        guard canEdit, let timeline, let next = history.redo(current: timeline.segments) else { return }
        replace(segments: next)
    }

    /// 区間を変える操作。変化がなければ履歴に積まない。戻り値は選択する区間の番号。
    private func apply(_ change: (inout ClipTimeline) -> Int?) {
        guard canEdit, var next = timeline else { return }
        let previous = next.segments
        guard let selection = change(&next), next.segments != previous else { return }
        pause()
        history.record(previous)
        timeline = next
        updateEditStatus()
        selectedIndex = selection
        Task { await rebuildPlayerItem() }
    }

    private func replace(segments: [ClipSegment]) {
        guard let current = timeline,
              let next = ClipTimeline(sourceDuration: current.sourceDuration, segments: segments) else { return }
        pause()
        timeline = next
        updateEditStatus()
        let value = next.nearestKept(playhead)
        playhead = min(max(value, next.start), next.end)
        selectedIndex = next.segmentIndex(containing: playhead) ?? 0
        Task { await rebuildPlayerItem() }
    }

    private func updateEditStatus() {
        if isDirty {
            statusText = "まだ保存していない変更があります"
        } else if savedSegments != nil {
            statusText = copyFailed ? "保存済みです。コピーは再試行できます" : "保存した内容と同じです"
        } else {
            statusText = "元の録画と同じです"
        }
    }

    /// 再生用の合成を作り直す。古い作り直しの結果は使わない。
    private func rebuildPlayerItem() async {
        guard let url = sourceURL, let timeline else { return }
        itemRevision &+= 1
        let revision = itemRevision
        guard let composition = try? await ClipExporter.composition(asset: AVURLAsset(url: url),
                                                                     segments: timeline.segments),
              revision == itemRevision, self.timeline == timeline else { return }
        player.replaceCurrentItem(with: AVPlayerItem(asset: composition))
        seek(to: playhead)
    }

    private func loadThumbnails(url: URL, duration: Double, operationID identifier: UUID) async {
        let images = await Self.makeThumbnails(url: url, duration: duration)
        guard operationID == identifier else { return }
        thumbnails = images
    }

    /// 予算の枚数・大きさで縮小画像を作る。画面の内容はメモリ上だけに持ち、保存しない。
    nonisolated static func makeThumbnails(url: URL, duration: Double) async -> [CGImage] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.maximumSize = thumbnailMaxSize
        generator.appliesPreferredTrackTransform = true
        let tolerance = CMTime(seconds: duration / Double(thumbnailCount), preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var images: [CGImage] = []
        for index in 0..<thumbnailCount {
            if Task.isCancelled { break }
            let time = duration * (Double(index) + 0.5) / Double(thumbnailCount)
            if let image = try? await generator.image(at: ClipExporter.cmTime(time)).image { images.append(image) }
        }
        return images
    }

    // MARK: 保存してコピー

    /// 別のMP4として保存し、そのファイルURLをクリップボードへ渡す。保存とコピーの成否は分けて伝える。
    func saveAndCopy() {
        guard canEdit, let url = sourceURL, let timeline else { return }
        pause()
        let job = ClipExportJob()
        let identifier = UUID()
        exportJob = job
        exportID = identifier
        isExporting = true
        copyFailed = false
        statusText = "書き出しています…"
        let segments = timeline.segments
        let frames = keyframes
        let archive = services.archive
        let minimum = services.minimumFreeBytes
        Task {
            let result: Result<(url: URL, mode: ClipExportMode), ClipExportError>
            do {
                result = .success(try await job.run(source: url, segments: segments, keyframes: frames,
                                                    archive: archive, minimumFreeBytes: minimum))
            } catch {
                result = .failure((error as? ClipExportError) ?? .failed)
            }
            self.exportFinished(result, exportID: identifier, segments: segments)
        }
    }

    /// 貼り付け先と、ファイルを動かした場合の案内（4.2・5.3）。
    static let pasteNotice = "ファイルを貼り付けられるアプリへ貼り付けてください。保存した動画を移動・削除すると貼り付けられません"

    // Finderは前の録画の出力も表示できる。再コピーはこの文書の現在の編集に限る。
    private var currentExportURL: URL? {
        guard canEdit, let savedSegments, timeline?.segments == savedSegments else { return nil }
        return lastExportURL
    }

    var canCopyAgain: Bool {
        guard let url = currentExportURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func copyAgain() {
        guard let url = currentExportURL else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            statusText = "保存した動画が見つかりません。もう一度「保存してコピー」してください"
            return
        }
        copyFailed = !services.copyFile(url)
        statusText = copyFailed ? "コピーできませんでした。少し待ってから再試行してください"
            : "コピーしました。" + Self.pasteNotice
    }

    func cancelExport() {
        guard isExporting else { return }
        exportJob?.cancel()
        exportJob = nil
        exportID = nil
        isExporting = false
        statusText = ClipExportError.cancelled.message
    }

    private func exportFinished(_ result: Result<(url: URL, mode: ClipExportMode), ClipExportError>,
                                exportID identifier: UUID, segments: [ClipSegment]) {
        // 取り消した書き出しや、閉じた後に届いた結果は採用しない。書き出したファイルは保存フォルダに残る。
        guard exportID == identifier, isOpen else { return }
        exportJob = nil
        exportID = nil
        isExporting = false
        switch result {
        case .success(let output):
            lastExportURL = output.url
            savedSegments = segments
            let length = RecordingCoordinator.clock(Int(ClipTimeline(sourceDuration: timeline?.sourceDuration ?? 0,
                                                                     segments: segments)?.outputDuration.rounded() ?? 0))
            copyFailed = !services.copyFile(output.url)
            statusText = copyFailed
                ? "保存しましたが、コピーできませんでした（\(length)）。「もう一度コピー」で再試行できます"
                : "保存してコピーしました（\(length)）。" + Self.pasteNotice
        case .failure(let error):
            statusText = error.message
        }
    }

    // MARK: キー操作

    /// 1キー操作（Space・←→・⇧←→・S・I・O・Delete）と⌘Z・⇧⌘Z。ボタンのショートカットは
    /// 実際のキーの修飾フラグ（矢印の function／numericPad）や Delete の文字（U+007F）と一致しないことがあるため、
    /// 編集画面のウィンドウで物理キーの番号から直接扱う。⌘の操作はボタンのショートカットのまま。
    @discardableResult
    func handleKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard isOpen else { return false }
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        let shift = flags.contains(.shift)
        // ⌘Z・⇧⌘Z も、Shift で変わる文字（z／Z）に左右されないよう物理キーで扱う。
        if keyCode == 6, flags.subtracting(.shift) == .command {
            if shift { redo() } else { undo() }
            return true
        }
        guard flags.isDisjoint(with: [.command, .control, .option]) else { return false }
        switch keyCode {
        case 49 where !shift: togglePlay()
        case 123: step(by: shift ? -1 : -Self.frameStep)
        case 124: step(by: shift ? 1 : Self.frameStep)
        case 1 where !shift: splitAtPlayhead()
        case 34 where !shift: setStartAtPlayhead()
        case 31 where !shift: setEndAtPlayhead()
        case 51 where !shift, 117 where !shift: deleteSelected()
        default: return false
        }
        return true
    }

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags
            let windowNumber = event.windowNumber
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, let window = self.window, windowNumber == window.windowNumber,
                      window.attachedSheet == nil, !(window.firstResponder is NSText) else { return false }
                return self.handleKey(keyCode: keyCode, modifiers: modifiers)
            }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: ウィンドウ

    private func showWindow() {
        guard services.showsWindow else { return }
        if window == nil {
            let value = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                 backing: .buffered, defer: false)
            value.title = "OneClip — 録画を編集"
            value.minSize = NSSize(width: 640, height: 460)
            value.isReleasedWhenClosed = false
            value.isRestorable = false
            value.delegate = self
            value.center()
            window = value
        }
        if !(window?.contentView is NSHostingViewMarker) {
            window?.contentView = ClipEditorHostingView(controller: self)
        }
        installKeyMonitor()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { _ = requestClose(); return false }

    #if DEBUG
    /// 安全な編集試験（M7ClipLab）だけが使う。
    var debugWindow: NSWindow? { window }
    #endif
}

/// 編集画面のホストを見分けるための目印。
@MainActor protocol NSHostingViewMarker: AnyObject {}

extension ClipEditorController {
    static let shared = ClipEditorController(services: Services(
        archive: RecordingArchive(),
        minimumFreeBytes: RecordingLimits().minimumFreeBytesWhileRecording,
        copyFile: { url in
            let board = NSPasteboard.general
            board.clearContents()
            return board.writeObjects([url as NSURL])
        },
        confirmDiscard: ClipEditorController.confirmDiscardAlert,
        showsWindow: true))
}

extension ClipEditorController {
    /// 未出力の変更を破棄するかの確認。既定は「編集に戻る」。
    static func confirmDiscardAlert() -> Bool {
        let alert = NSAlert()
        alert.messageText = "書き出していない編集を破棄して閉じますか？"
        alert.informativeText = "元の録画と、既に保存した動画は残ります。"
        alert.addButton(withTitle: "編集に戻る")
        alert.addButton(withTitle: "破棄して閉じる")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }
}
