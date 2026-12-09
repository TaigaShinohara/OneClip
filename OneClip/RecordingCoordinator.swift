import Combine
import CoreGraphics
import Foundation

/// 録画の画面側（範囲選択・カウントダウン・録画中の表示）。実画面は NativeCaptureInterface、試験は合成の実装を使う。
@MainActor
protocol RecordingInterface: AnyObject {
    func prepareForRecordingSelection() -> Bool
    func showRecordingSelection(on display: CaptureDisplaySnapshot,
                                selected: @escaping @MainActor (CaptureSelection) -> Void,
                                cancelled: @escaping @MainActor () -> Void)
    func hideRecordingSelection()
    /// 縮小しないと録画できない範囲で、利用者が「縮小して録画」を選んだら true。
    func confirmRecordingDownscale(factor: Double) -> Bool
    func showRecordingHUD(selection: CaptureSelection, state: RecordingHUDState,
                          stop: @escaping @MainActor () -> Void, cancel: @escaping @MainActor () -> Void)
    func updateRecordingHUD(_ state: RecordingHUDState)
    func hideRecordingHUD()
    func showFeedback(_ message: String)
}

/// 録画中の小さな表示の内容。録画には映らない（自アプリのウィンドウは除外する）。
enum RecordingHUDState: Equatable, Sendable {
    case countdown(Int)
    case recording(elapsed: Int, limit: Int)
    case finalizing
}

enum RecordingCoordinatorPhase: String, Equatable, Sendable {
    case idle, selecting, countdown, recording, finalizing
}

/// 範囲を録画（R16）の流れ：範囲選択 → 3秒のカウントダウン → 録画 → 停止して確定。
/// 単発・まとめ撮り・注釈との排他は `externalBlocked` と、録画中に他の入口を止める側（NativeCaptureInterface）で行う。
@MainActor
final class RecordingCoordinator: ObservableObject {
    struct Services {
        var permissionGranted: @MainActor () -> Bool
        var displayAtPointer: @MainActor () throws -> CaptureDisplaySnapshot
        var makeSource: @MainActor (CaptureSelection, RecordingOutputPlan) async throws -> RecordingFrameSource
        var countdownTick: @MainActor () async throws -> Void
        var now: @MainActor () -> Date
    }

    @Published private(set) var phase: RecordingCoordinatorPhase = .idle
    @Published private(set) var elapsedSeconds = 0
    @Published private(set) var statusText = ""
    @Published private(set) var latestRecordingURL: URL?

    /// 他の撮影・確認・更新などで開始できない時に true。
    var externalBlocked: @MainActor () -> Bool = { false }
    /// 録画中かどうかが変わった時（他の入口の再評価に使う）。
    var activityDidChange: @MainActor () -> Void = {}
    /// 録画を保存できた時（編集画面を開く）。
    var onRecorded: @MainActor (URL) -> Void = { _ in }

    let countdownSeconds: Int
    let limits: RecordingLimits
    private let interface: RecordingInterface
    private let services: Services
    private let recorder: ScreenRecorder
    private var operationID: UUID?
    private var countdownTask: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var recordingStarted: Date?

    init(interface: RecordingInterface, services: Services, recorder: ScreenRecorder,
         limits: RecordingLimits = .init(), countdownSeconds: Int = 3) {
        self.interface = interface
        self.services = services
        self.recorder = recorder
        self.limits = limits
        self.countdownSeconds = countdownSeconds
    }

    /// 選択からカウントダウン・録画・確定までの間。この間は他の撮影を始めない。
    var isActive: Bool { phase != .idle }
    var canBegin: Bool { phase == .idle && !externalBlocked() }

    var elapsedText: String {
        Self.clock(elapsedSeconds) + " / " + Self.clock(Int(limits.maximumDuration))
    }

    static func clock(_ seconds: Int) -> String {
        let value = max(0, seconds)
        return String(format: "%d:%02d", value / 60, value % 60)
    }

    func begin() {
        guard canBegin else { return }
        guard services.permissionGranted() else {
            statusText = "録画には画面収録の許可が必要です"
            interface.showFeedback("録画には画面収録の許可が必要です。先に「範囲をコピー」から許可を確認してください")
            return
        }
        guard interface.prepareForRecordingSelection() else {
            interface.showFeedback("表示中の画面や処理を終えてから、もう一度選んでください")
            return
        }
        let display: CaptureDisplaySnapshot
        do { display = try services.displayAtPointer() } catch {
            interface.showFeedback("録画する画面を確認できません。画面の内側で、もう一度選んでください")
            return
        }
        let identifier = UUID()
        operationID = identifier
        setPhase(.selecting)
        statusText = "ドラッグで録画する範囲を選択・Escで取消"
        interface.showRecordingSelection(on: display, selected: { [weak self] selection in
            self?.selected(selection, operationID: identifier)
        }, cancelled: { [weak self] in
            guard self?.operationID == identifier else { return }
            self?.cancel()
        })
    }

    private func selected(_ selection: CaptureSelection, operationID identifier: UUID) {
        guard operationID == identifier, phase == .selecting else { return }
        interface.hideRecordingSelection()
        let plan: RecordingOutputPlan
        do {
            let region = try RegionGeometry.plan(selection: selection, filterScale: selection.display.scale)
            do {
                plan = try RecordingOutputPlan.make(pixelWidth: region.pixelWidth, pixelHeight: region.pixelHeight,
                                                    framesPerSecond: limits.framesPerSecond)
            } catch RecordingPlanError.requiresDownscale(let factor) {
                // 無断で縮小しない。利用者が選んだ場合だけ縮小する（D22）。
                guard interface.confirmRecordingDownscale(factor: factor), operationID == identifier else {
                    finishWithoutRecording("録画を取り消しました")
                    return
                }
                plan = try RecordingOutputPlan.make(pixelWidth: region.pixelWidth, pixelHeight: region.pixelHeight,
                                                    framesPerSecond: limits.framesPerSecond, allowDownscale: true)
            }
        } catch {
            finishWithoutRecording("この範囲は録画できません。もう一度選んでください")
            return
        }
        setPhase(.countdown)
        statusText = "まもなく録画を始めます"
        interface.showRecordingHUD(selection: selection, state: .countdown(countdownSeconds),
                                   stop: { [weak self] in self?.stop() },
                                   cancel: { [weak self] in self?.cancel() })
        countdownTask = Task { [weak self] in
            guard let self else { return }
            var remaining = self.countdownSeconds
            while remaining > 0 {
                do { try await self.services.countdownTick() } catch { return }
                guard self.operationID == identifier, self.phase == .countdown else { return }
                remaining -= 1
                if remaining > 0 { self.interface.updateRecordingHUD(.countdown(remaining)) }
            }
            await self.startRecording(selection: selection, plan: plan, operationID: identifier)
        }
    }

    private func startRecording(selection: CaptureSelection, plan: RecordingOutputPlan,
                                operationID identifier: UUID) async {
        guard operationID == identifier, phase == .countdown else { return }
        do {
            let source = try await services.makeSource(selection, plan)
            guard operationID == identifier, phase == .countdown else { await source.stop(); return }
            try await recorder.start(source: source, plan: plan) { [weak self] result in
                self?.finished(result, operationID: identifier)
            }
        } catch {
            guard operationID == identifier else { return }
            finishWithoutRecording(Self.message(for: (error as? RecordingError) ?? .sourceFailed))
            return
        }
        guard operationID == identifier, phase == .countdown else {
            // 開始の直前に取り消された録画は残さない。
            await recorder.discard()
            return
        }
        recordingStarted = services.now()
        elapsedSeconds = 0
        setPhase(.recording)
        statusText = "録画中"
        interface.updateRecordingHUD(.recording(elapsed: 0, limit: Int(limits.maximumDuration)))
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, self.phase == .recording, let started = self.recordingStarted else { return }
                let elapsed = min(Int(self.limits.maximumDuration),
                                  Int(self.services.now().timeIntervalSince(started)))
                if elapsed != self.elapsedSeconds {
                    self.elapsedSeconds = elapsed
                    self.interface.updateRecordingHUD(.recording(elapsed: elapsed, limit: Int(self.limits.maximumDuration)))
                }
            }
        }
    }

    /// 停止して確定する。選択・カウントダウン中は取り消す。
    func stop() {
        switch phase {
        case .recording:
            ticker?.cancel()
            setPhase(.finalizing)
            statusText = "録画を保存しています…"
            interface.updateRecordingHUD(.finalizing)
            recorder.requestStop(.user)
        case .selecting, .countdown:
            cancel()
        case .idle, .finalizing:
            break
        }
    }

    /// 選択・カウントダウンの取消。録画が始まっていれば、それまでを確定して残す。
    func cancel() {
        switch phase {
        case .selecting, .countdown:
            finishWithoutRecording("録画を取り消しました")
        case .recording:
            stop()
        case .idle, .finalizing:
            break
        }
    }

    /// ロック・スリープ・画面構成の変更など（D06／D22）。録画中ならそれまでを確定して残す。
    func environmentDidChange() {
        switch phase {
        case .selecting, .countdown:
            finishWithoutRecording("利用状態や画面の構成が変わったため、録画を取り消しました")
        case .recording:
            ticker?.cancel()
            setPhase(.finalizing)
            statusText = "録画を保存しています…"
            interface.updateRecordingHUD(.finalizing)
            recorder.environmentDidChange()
        case .idle, .finalizing:
            break
        }
    }

    /// アプリの終了時。録画中は終了前に止めるため、ここでは表示だけを片付ける。
    func prepareToQuit() {
        if phase == .selecting || phase == .countdown { finishWithoutRecording(nil) }
    }

    private func finished(_ result: Result<RecordingResult, RecordingError>, operationID identifier: UUID) {
        guard operationID == identifier else { return }
        ticker?.cancel()
        ticker = nil
        operationID = nil
        recordingStarted = nil
        interface.hideRecordingHUD()
        setPhase(.idle)
        switch result {
        case .success(let output):
            latestRecordingURL = output.url
            let length = Self.clock(Int(output.duration.rounded()))
            let saved = "録画を保存しました（\(length)）"
            statusText = output.reason.notice.map { $0 + saved } ?? saved
            // ロック・スリープ等で止まった場合は、その場で編集画面を出さない。復帰後にメニューから開く（D22）。
            if output.reason == .environmentChanged {
                statusText += "。メニューの「最新の録画を編集…」から編集できます"
                interface.showFeedback(statusText)
            } else {
                interface.showFeedback(statusText)
                onRecorded(output.url)
            }
        case .failure(let error):
            statusText = Self.message(for: error)
            interface.showFeedback(statusText)
        }
    }

    private func finishWithoutRecording(_ message: String?) {
        operationID = nil
        countdownTask?.cancel()
        countdownTask = nil
        ticker?.cancel()
        ticker = nil
        interface.hideRecordingSelection()
        interface.hideRecordingHUD()
        setPhase(.idle)
        if let message {
            statusText = message
            interface.showFeedback(message)
        }
    }

    private func setPhase(_ value: RecordingCoordinatorPhase) {
        guard phase != value else { return }
        let wasActive = isActive
        phase = value
        if wasActive != isActive { activityDidChange() }
    }

    static func message(for error: RecordingError) -> String {
        switch error {
        case .insufficientSpace: return "空き容量が足りないため、録画を始められません（2GB以上が必要です）"
        case .permissionRequired: return "録画には画面収録の許可が必要です"
        case .displayChanged: return "画面の構成が変わったため、録画を始められません。もう一度選んでください"
        case .invalidSelection, .requiresDownscale: return "この範囲は録画できません。もう一度選んでください"
        case .notPermitted: return "録画の保存先に書き込めません"
        case .archiveUnavailable: return "録画を保存できませんでした"
        case .noFrames: return "画面を取得できなかったため、録画を保存していません"
        case .writerFailed: return "録画を書き込めませんでした。保存していません"
        case .busy: return "別の録画を処理しています"
        case .selfApplicationMissing, .shareableContentUnavailable, .sourceFailed:
            return "画面を取得できないため、録画を始められません"
        case .cancelled: return "録画を取り消しました"
        }
    }
}
