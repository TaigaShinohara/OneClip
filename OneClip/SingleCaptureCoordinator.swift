import AppKit
import Combine
import Foundation

enum SingleCapturePhase: String {
    case idle, onboarding, permission, selecting, capturing, encoding, writing, failure, cancelling
}

/// Availability signals, not a claim that every macOS lock path is observable.
enum CaptureEnvironmentEvent: String, CaseIterable {
    case systemSleep = "システムスリープ"
    case displaySleep = "ディスプレイスリープ"
    case sessionResigned = "セッション離脱"
    case displayChanged = "画面構成変更"
    case protectedDataUnavailable = "保護データ利用不可"
    case consoleSessionChanged = "コンソールセッション変更"
    case consoleSessionUnavailable = "コンソールセッション利用不可"
    case consoleUserChanged = "コンソールユーザー変更"
    case consoleUserUnavailable = "コンソールユーザー利用不可"

    /// 消えた理由の案内に使う、日常の言葉の理由。画面の内容は含めない。
    var lossReason: String {
        switch self {
        case .systemSleep: "Macがスリープしたため"
        case .displaySleep: "ディスプレイがスリープしたため"
        case .displayChanged: "ディスプレイの接続や設定が変わったため"
        case .protectedDataUnavailable: "画面がロックされたため"
        case .sessionResigned, .consoleSessionChanged, .consoleSessionUnavailable,
             .consoleUserChanged, .consoleUserUnavailable: "ロックやユーザーの切り替えがあったため"
        }
    }

    /// 理由を特定できない時の言い方。
    static let unspecifiedLossReason = "スリープやロックなどで画面の状態が変わったため"
}

enum CapturePermissionStatus: String {
    case notChecked, notConfirmed, requestUnconfirmed, granted, noLongerAvailable
}

enum SingleCaptureFailureStage: String {
    case selection, capture, encoding, clipboard
}

struct SingleCaptureProblem: Equatable {
    let stage: SingleCaptureFailureStage
    let message: String
    let clipboardMayHaveChanged: Bool

    var title: String {
        switch stage {
        case .selection: return "撮影を始められませんでした"
        case .capture: return "画面を撮影できませんでした"
        case .encoding: return "画像を仕上げられませんでした"
        case .clipboard: return "画像をコピーできませんでした"
        }
    }

    init(stage: SingleCaptureFailureStage = .capture, message: String, clipboardMayHaveChanged: Bool) {
        self.stage = stage
        self.message = message
        self.clipboardMayHaveChanged = clipboardMayHaveChanged
    }
}

@MainActor
protocol SingleCaptureInterface: AnyObject {
    var isOneClipActive: Bool { get }
    var captureEntryBlocked: Bool { get }
    var captureEnvironmentStatus: String { get }
    var captureBlockedExplanation: String { get }
    func prepareCaptureEnvironment() -> Bool
    func validateCaptureEnvironment() -> Bool
    func showCaptureGuide(started: @escaping @MainActor () -> Void,
                          cancelled: @escaping @MainActor () -> Void)
    func hideCaptureGuide()
    /// 表示中の単発の案内・許可ウインドウを前面へ戻す。内容と状態は変えない。
    func focusCapturePrompt()
    func prepareForSelection() -> Bool
    func showSelection(on display: CaptureDisplaySnapshot,
                       selected: @escaping @MainActor (CaptureSelection) -> Void,
                       cancelled: @escaping @MainActor () -> Void)
    var selectionWindow: SelectionWindow? { get }
    func hideSelection() -> Bool
    func settingsCaptureScope(for selection: CaptureSelection) throws -> SettingsCaptureScope?
    func showPermission()
    func hidePermission()
    func showProblem(activate: Bool)
    func hideProblem()
    func showFeedback(_ message: String)
    func dismissAll()
    func rememberExternalApplication()
    func returnToExternalApplication()
}

extension SingleCaptureInterface {
    var selectionWindow: SelectionWindow? { nil }
    func settingsCaptureScope(for selection: CaptureSelection) throws -> SettingsCaptureScope? { nil }
    var captureEntryBlocked: Bool { false }
    var captureEnvironmentStatus: String { "今は画面の状態を確認できません。画面が使える状態に戻ってから、もう一度お試しください" }
    func validateCaptureEnvironment() -> Bool { true }
    func prepareCaptureEnvironment() -> Bool { validateCaptureEnvironment() }
    func showCaptureGuide(started: @escaping @MainActor () -> Void,
                          cancelled: @escaping @MainActor () -> Void) { started() }
    func hideCaptureGuide() {}
    func focusCapturePrompt() {}
    var captureBlockedExplanation: String {
        "今開いている画面や処理が終わってから、もう一度お試しください"
    }
}

@MainActor
protocol CaptureClipboardWriting {
    var changeCount: Int { get }
    func writePNG(_ data: Data, expectedChangeCount: Int) -> M0ClipboardProbe.Outcome
    func writePNG(_ data: Data, expectedChangeCount: Int, securityTrace: CaptureSecurityTrace,
                  mode: CaptureSecurityTrace.Mode) -> M0ClipboardProbe.Outcome
}

extension CaptureClipboardWriting {
    func writePNG(_ data: Data, expectedChangeCount: Int, securityTrace: CaptureSecurityTrace,
                  mode: CaptureSecurityTrace.Mode) -> M0ClipboardProbe.Outcome {
        writePNG(data, expectedChangeCount: expectedChangeCount)
    }
}

@MainActor
struct GeneralCaptureClipboard: CaptureClipboardWriting {
    var changeCount: Int { NSPasteboard.general.changeCount }
    func writePNG(_ data: Data, expectedChangeCount: Int) -> M0ClipboardProbe.Outcome {
        M0ClipboardProbe.writePNG(data, to: .general, expectedChangeCount: expectedChangeCount)
    }
    func writePNG(_ data: Data, expectedChangeCount: Int, securityTrace: CaptureSecurityTrace,
                  mode: CaptureSecurityTrace.Mode) -> M0ClipboardProbe.Outcome {
        M0ClipboardProbe.writePNG(data, to: .general, expectedChangeCount: expectedChangeCount,
                                 securityTrace: securityTrace, traceMode: mode)
    }
}

/// Both capture modes hold this permit until their actual worker returns.
@MainActor
final class CaptureWorkerSlot {
    static let shared = CaptureWorkerSlot()
    private var owner: UUID?
    var isOccupied: Bool { owner != nil }
    func acquire(_ identifier: UUID, securityTrace: CaptureSecurityTrace = .disabled,
                 mode: CaptureSecurityTrace.Mode = .none) -> Bool {
        guard owner == nil else { return false }
        owner = identifier
        securityTrace.record(.slotAcquired, mode: mode)
        return true
    }
    func release(_ identifier: UUID, securityTrace: CaptureSecurityTrace = .disabled,
                 mode: CaptureSecurityTrace.Mode = .none) {
        if owner == identifier {
            owner = nil
            securityTrace.record(.slotReleased, mode: mode)
        }
    }
}

/// One operation owns the worker slot until capture/encoding really finishes, even after invalidation.
@MainActor
final class SingleCaptureCoordinator: ObservableObject {
    static let shared: SingleCaptureCoordinator = {
        let interface = NativeCaptureInterface.shared
        #if DEBUG
        if M2FailureLab.isEnabled || M3FailureLab.isEnabled {
            let value = M2FailureLab.shared.makeCoordinator(interface: interface)
            interface.coordinator = value
            return value
        }
        #endif
        let value = SingleCaptureCoordinator(capturer: ScreenshotService(), interface: interface)
        value.onCaptureResult = { [weak value] in
            CaptureResultController.shared.receive($0, copied: $1, id: $2, mode: .single, scale: value?.capturedScale ?? 1)
        }
        interface.coordinator = value
        #if DEBUG
        value.practiceScopeProvider = { [weak interface] display in try interface?.practiceScope(for: display) }
        #endif
        return value
    }()

    /// Installed only in the production coordinator; tests and failure labs stay isolated.
    var onCaptureResult: (@MainActor (Data, Bool, UUID) -> Void)?
    /// 最後に確定した範囲のディスプレイ倍率。PNGには残らないため、結果と一緒に渡す。
    private(set) var capturedScale = 1.0

    static let initialStatusText = "範囲を選んでコピーできます"
    @Published private(set) var phase = SingleCapturePhase.idle
    @Published private(set) var statusText = SingleCaptureCoordinator.initialStatusText
    // Results and invalidation notices can remain relevant after returning to idle.
    var hasStatusNotice: Bool { statusText != Self.initialStatusText }
    @Published private(set) var permissionMessage = "選んだ範囲を画像にするために、macOSの画面収録の許可が必要です。"
    @Published private(set) var permissionStatus = CapturePermissionStatus.notChecked
    @Published private(set) var problem: SingleCaptureProblem?
    /// 失効で未コピー画像を破棄した案内。次の撮影か、利用者が閉じるまで残す。
    @Published private(set) var lossNotice: String?
    @Published private(set) var isWorking = false
    /// 再コピー中だけ保持する直前の失敗内容。取消で画像を保持したまま戻すために使う。
    @Published private var retryingProblem: SingleCaptureProblem?
    var isRetryingCopy: Bool { retryingProblem != nil }
    static let stalledCancellationText = "画面の撮影が止まっています。しばらく待っても変わらない時は、OneClipを終了してからもう一度開いてください"

    #if DEBUG
    // Fixed, in-memory test facts only. No screen contents, ranges or event history.
    @Published private(set) var environmentInvalidationCount = 0
    @Published private(set) var lastEnvironmentEvent = "未受信"
    @Published private(set) var invalidatedWhileWorking = false
    @Published private(set) var invalidatedWithImage = false
    var hasRetainedPNG: Bool { retainedPNG != nil }
    #endif

    var hasRetainedImage: Bool { retainedAsset != nil }
    /// The collection keeps its sources while a single capture uses the shared worker.
    /// Its owner releases regenerable output before entry and supplies only image buffers
    /// outside this coordinator. Failures never discard either mode's source images.
    var prepareExternalCapture: @MainActor () -> Bool = { true }
    var externalRetainedBytes: @MainActor () throws -> Int = { 0 }

    /// Conservative ownership estimate for other image consumers. Immutable aliases may be
    /// counted twice; overflow is unavailable capacity, never a zero-byte estimate.
    var retainedImageBytes: Int {
        var total = retainedPNG?.count ?? 0
        if let asset = retainedAsset {
            let pixels = asset.image.bytesPerRow.multipliedReportingOverflow(by: asset.image.height)
            guard !pixels.overflow else { return Int.max }
            let preview = min(asset.image.width, 1_024) * min(asset.image.height, 1_024) * 4
            for amount in [pixels.partialValue, preview] {
                let next = total.addingReportingOverflow(amount)
                guard amount >= 0, !next.overflow else { return Int.max }
                total = next.partialValue
            }
        }
        return max(total, workerImageBytes)
    }
    var canBegin: Bool {
        !isWorking && !workSlot.isOccupied && phase != .selecting && phase != .permission && phase != .onboarding
            && !isStopping && !interface.captureEntryBlocked
    }

    private let workSlot: CaptureWorkerSlot
    private let capturer: any ScreenshotCapturing
    private let interface: any SingleCaptureInterface
    private let clipboard: any CaptureClipboardWriting
    private let permissionCheck: @MainActor () -> Bool
    private let permissionRequest: @MainActor () -> Bool
    private let protectedDataCheck: @MainActor () -> Bool
    private let displayAtPointer: @MainActor () throws -> CaptureDisplaySnapshot
    private let encode: @Sendable (M0ImageAsset, Int) async throws -> M0CompositionResult
    private let limits: M0ImageLimits
    private let preferences: CapturePreferences
    let securityTrace: CaptureSecurityTrace
    private var operationID: UUID?
    private var worker: Task<Void, Never>?
    private let stallDelay: @Sendable () async throws -> Void
    private var stallWatch: Task<Void, Never>?
    private var workerImageBytes = 0
    private var selectionDisplay: CaptureDisplaySnapshot?
    private var captureResultID = UUID()
    private var retainedAsset: M0ImageAsset?
    private var retainedPNG: Data?
    private var isStopping = false
    private var hasRequestedPermission = false
    private var hasObservedPermission = false
    #if DEBUG
    var practiceScopeProvider: (@MainActor (CaptureDisplaySnapshot) throws -> PracticeCaptureScope?)?
    private var selectedPractice: PracticeCaptureScope?
    #endif

    init(capturer: any ScreenshotCapturing, interface: any SingleCaptureInterface,
         clipboard: any CaptureClipboardWriting = GeneralCaptureClipboard(),
         workSlot: CaptureWorkerSlot = .shared,
         permissionCheck: @escaping @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() },
         permissionRequest: @escaping @MainActor () -> Bool = { CGRequestScreenCaptureAccess() },
         protectedDataCheck: @escaping @MainActor () -> Bool = { NSApp.isProtectedDataAvailable },
         displayAtPointer: @escaping @MainActor () throws -> CaptureDisplaySnapshot = {
             try ScreenshotService.snapshotAtPointer()
         },
         preferences: CapturePreferences = .shared,
         limits: M0ImageLimits = .init(),
         securityTrace: CaptureSecurityTrace = .disabled,
         stallDelay: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(10)) },
         encode: (@Sendable (M0ImageAsset) async throws -> M0CompositionResult)? = nil) {
        self.workSlot = workSlot
        self.capturer = capturer
        self.interface = interface
        self.clipboard = clipboard
        self.permissionCheck = permissionCheck
        self.permissionRequest = permissionRequest
        self.protectedDataCheck = protectedDataCheck
        self.displayAtPointer = displayAtPointer
        self.preferences = preferences
        self.limits = limits
        self.securityTrace = securityTrace
        self.stallDelay = stallDelay
        if let encode {
            self.encode = { asset, _ in try await encode(asset) }
        } else {
            self.encode = { asset, extraBytes in
                try await M0ImageComposer.composeCancellable(assets: [asset], limits: limits,
                                                              retainingExtraBytes: extraBytes,
                                                              securityTrace: securityTrace, mode: .single)
            }
        }
    }

    func begin() {
        begin(rememberOrigin: true)
    }

    private func begin(rememberOrigin: Bool) {
        guard canBegin else { return }
        lossNotice = nil
        securityTrace.record(.operationStarted, mode: .single, phase: .selecting)
        guard validateEnvironment(startIfNeeded: true) else { return }
        guard !hasRetainedImage else { interface.showProblem(activate: true); return }
        guard prepareExternalCapture() else {
            statusText = "集めてコピーの確認中のため、範囲をコピーを始められません。先に集めてコピーの操作を終えてください"
            interface.showFeedback("先に集めてコピーの確認を終えてください")
            return
        }
        if rememberOrigin { interface.rememberExternalApplication() }
        // 初回の案内（または「あとで」）を済ませていれば、撮影前に案内を挟まず許可・範囲選択へ進む。
        guard preferences.hasSeenCaptureGuide || preferences.hasSeenWelcome else {
            let identifier = UUID()
            operationID = identifier
            phase = .onboarding
            statusText = "はじめての案内を確認してください"
            interface.showCaptureGuide(started: { [weak self] in
                guard let self, self.phase == .onboarding, self.operationID == identifier,
                      !self.isStopping else { return }
                self.interface.hideCaptureGuide()
                self.phase = .idle
                self.operationID = nil
                guard !self.interface.captureEntryBlocked else { return }
                self.preferences.hasSeenCaptureGuide = true
                self.begin(rememberOrigin: false)
            }, cancelled: { [weak self] in
                guard self?.phase == .onboarding, self?.operationID == identifier else { return }
                self?.cancel()
            })
            return
        }
        problem = nil
        interface.hideProblem()
        guard protectedDataCheck() else { invalidate(message: "画面がロックされているため、撮影できません。ロックを解除してから、もう一度お試しください。"); return }
        guard observePermission() else {
            permissionMessage = permissionStatus == .noLongerAvailable
                ? "画面収録の許可が、前回から変わったようです。システム設定の「画面収録」でOneClipをオンにしてください。"
                : "選んだ範囲を画像にするために、macOSの画面収録の許可が必要です。"
            phase = .permission
            statusText = "画面収録の許可が必要です"
            interface.showPermission()
            return
        }
        guard interface.prepareForSelection() else {
            fail("ほかの処理が終わってから、もう一度お試しください。", stage: .selection)
            return
        }
        do {
            let display = try displayAtPointer()
            #if DEBUG
            selectedPractice = try practiceScopeProvider?(display)
            #endif
            selectionDisplay = display
            let identifier = UUID()
            operationID = identifier
            problem = nil
            phase = .selecting
            statusText = "ドラッグで範囲を囲みます。Escで取り消せます"
            interface.showSelection(on: display, selected: { [weak self] selection in
                self?.confirm(selection, operationID: identifier)
            }, cancelled: { [weak self] in
                guard self?.operationID == identifier else { return }
                self?.cancel()
            })
        } catch {
            fail("撮影する画面を特定できませんでした。画面の内側で、もう一度範囲を選んでください。", stage: .selection)
        }
    }

    func requestPermission() {
        guard phase == .permission, !isStopping, !interface.captureEntryBlocked else { return }
        guard validateEnvironment() else { return }
        hasRequestedPermission = true
        _ = permissionRequest() // Only this explicit button can request OS permission.
        permissionMessage = observePermission()
            ? "許可を確認できました。範囲を選べます。"
            : "まだ許可が確認できません。システム設定の「画面収録」でOneClipをオンにしてください。"
    }

    /// 設定の途中でアプリが開き直された時に、同じ案内の続きを出す。許可済みでも撮影は始めず、
    /// 「範囲を選ぶ」を待つ。OSへの許可要求もしない。
    func resumePermissionSetup() {
        guard canBegin, !hasRetainedImage, validateEnvironment(startIfNeeded: true) else { return }
        hasRequestedPermission = true
        _ = observePermission()
        phase = .permission
        statusText = "画面収録の許可が必要です"
        interface.showPermission()
    }

    /// App activation refreshes the status only; capture and the OS request remain explicit actions.
    func refreshPermissionStatus() {
        guard phase == .permission, !isStopping, validateEnvironment() else { return }
        permissionMessage = observePermission()
            ? "許可を確認できました。「範囲を選ぶ」を押してください。"
            : "まだ許可が確認できません。設定を変えたあと、もう一度「許可を確認」を押してください。"
    }

    func retryPermission() {
        guard phase == .permission, !isStopping, !interface.captureEntryBlocked else { return }
        guard validateEnvironment() else { return }
        guard observePermission() else {
            permissionMessage = "まだ許可が確認できません。設定を変えたあと、もう一度「許可を確認」を押してください。"
            return
        }
        interface.hidePermission()
        phase = .idle
        begin(rememberOrigin: false) // Explicit retry; preserve the task's return target across hiding the guide.
    }

    func showPendingPrompt() {
        guard phase == .onboarding || phase == .permission, !isStopping, validateEnvironment() else { return }
        interface.focusCapturePrompt()
    }

    func cancel() {
        guard phase != .writing else { return }
        // 再コピーの取消は処理だけを止める。保持中の画像の破棄は確認付きの「破棄…」だけが行う。
        if let previous = retryingProblem, worker != nil, hasRetainedImage {
            guard validateEnvironment() else { return }
            operationID = nil
            retryingProblem = nil
            worker?.cancel()
            problem = SingleCaptureProblem(stage: previous.stage,
                                           message: "再コピーをやめました。撮った画像はまだ残っています。もう一度コピーするか、画像を消すか選んでください。",
                                           clipboardMayHaveChanged: previous.clipboardMayHaveChanged)
            phase = .failure
            statusText = "コピーできていない画像があります"
            interface.showFeedback("再コピーをやめました。画像はまだ残っています")
            return
        }
        invalidate(message: worker == nil ? "やめました。コピーはしていません" : "やめています…")
        if interface.isOneClipActive { interface.returnToExternalApplication() }
    }

    func invalidate(message: String) {
        operationID = nil
        securityTrace.record(.operationInvalidated, mode: .single,
                             phase: CaptureSecurityTrace.Phase(rawValue: phase.rawValue) ?? .none)
        selectionDisplay = nil
        #if DEBUG
        selectedPractice = nil
        #endif
        if worker != nil { securityTrace.record(.cancellationRequested, mode: .single) }
        worker?.cancel()
        retainedAsset = nil
        retainedPNG = nil
        retryingProblem = nil
        problem = nil
        phase = worker == nil ? .idle : .cancelling
        statusText = message
        interface.dismissAll()
        watchStalledCancellation()
    }

    /// 取得処理が戻らない間も枠は解放しない。理由と抜け出し方だけを一度案内する。
    private func watchStalledCancellation() {
        guard phase == .cancelling, worker != nil, !isStopping, stallWatch == nil else { return }
        let delay = stallDelay
        stallWatch = Task { [weak self] in
            do { try await delay() } catch { return }
            guard !Task.isCancelled, let self, self.phase == .cancelling, !self.isStopping else { return }
            self.statusText = Self.stalledCancellationText
            self.interface.showFeedback(Self.stalledCancellationText)
        }
    }

    func environmentDidChange(_ event: CaptureEnvironmentEvent) {
        #if DEBUG
        environmentInvalidationCount += 1
        lastEnvironmentEvent = event.rawValue
        invalidatedWhileWorking = isWorking
        invalidatedWithImage = hasRetainedImage
        #endif
        // 保持物も進行中の操作もなければ、以前の表示を残して中止を案内しない。
        let message: String
        if let notice = recordLoss(reason: event.lossReason) {
            message = notice
        } else {
            switch phase {
            case .idle, .cancelling: message = statusText
            case .failure: message = Self.initialStatusText
            default: message = event.lossReason + "、撮影をやめました。もう一度範囲を選んでください"
            }
        }
        invalidate(message: message)
    }

    func acknowledgeLoss() { lossNotice = nil }

    @discardableResult private func recordLoss(reason: String) -> String? {
        guard hasRetainedImage else { return nil }
        let notice = reason + "、コピーできていなかった画像が消えました。もう一度、範囲を選んでください"
        lossNotice = notice
        return notice
    }

    func showCurrentProblem() {
        guard validateEnvironment() else { return }
        guard problem != nil else { return }
        interface.showProblem(activate: true)
    }

    func retrySelection() {
        guard !isWorking, !hasRetainedImage, !isStopping else { return }
        guard !interface.captureEntryBlocked else { interface.showFeedback(interface.captureBlockedExplanation); return }
        interface.hideProblem()
        problem = nil
        phase = .idle
        begin(rememberOrigin: false)
    }

    func retryCopy() {
        guard !isWorking, !isStopping else { return }
        guard !interface.captureEntryBlocked else { interface.showFeedback(interface.captureBlockedExplanation); return }
        guard validateEnvironment(), let asset = retainedAsset else { return }
        interface.rememberExternalApplication()
        interface.hideProblem()
        let identifier = UUID()
        operationID = identifier
        let expectedCount = clipboard.changeCount
        let previous = problem
        startWorker(identifier: identifier, expectedCount: expectedCount, existing: asset, request: nil)
        if worker != nil { retryingProblem = previous }
    }

    func discard() {
        guard !isWorking else { return }
        invalidate(message: "画像を消しました。コピーはしていません")
        if interface.isOneClipActive { interface.returnToExternalApplication() }
    }

    func stop() {
        isStopping = true
        invalidate(message: "終了しました")
    }

    /// Freeze adoption before showing a quit confirmation, retaining only an already acquired image.
    func prepareToQuit() {
        guard validateEnvironment() else { return }
        operationID = nil
        selectionDisplay = nil
        #if DEBUG
        selectedPractice = nil
        #endif
        worker?.cancel()
        _ = interface.hideSelection()
        interface.hideCaptureGuide()
        interface.hidePermission()
        if hasRetainedImage {
            phase = .failure
            statusText = "コピーできていない画像があります"
            if problem == nil {
                problem = SingleCaptureProblem(stage: .encoding, message: "処理をやめました。撮った画像はまだ残っています。もう一度コピーするか、画像を消すか選んでください。", clipboardMayHaveChanged: false)
            }
        } else {
            phase = worker == nil ? .idle : .cancelling
            // A cancelled quit must not leave a stale "capturing/selecting" notice behind.
            statusText = worker == nil ? Self.initialStatusText : "やめています…"
        }
        retryingProblem = nil
        watchStalledCancellation()
    }

    func waitForWorker() async { await worker?.value }

    private func confirm(_ selection: CaptureSelection, operationID identifier: UUID) {
        guard phase == .selecting, self.operationID == identifier else { return }
        // 選択画面は確定後の入力を受け付けないため、ここから先は必ず閉じて結果を示す。
        guard worker == nil, !interface.captureEntryBlocked, selection.display == selectionDisplay else {
            fail("ほかの操作と重なったため、撮影をやめました。もう一度範囲を選んでください。", stage: .selection)
            return
        }
        guard validateEnvironment(), self.operationID == identifier else { return }
        let geometry: RegionCapturePlan
        do { geometry = try RegionGeometry.plan(selection: selection, filterScale: selection.display.scale) }
        catch { fail("選んだ範囲を確認できませんでした。もう一度範囲を選んでください。", stage: .selection); return }
        capturedScale = Double(selection.display.scale)
        let budget: CaptureImageBudgetContext
        let ownedReservation: Int
        do {
            budget = CaptureImageBudgetContext(retainingExtraBytes: try externalRetainedBytes())
            let stride = geometry.pixelWidth.multipliedReportingOverflow(by: 4)
            guard !stride.overflow else { throw M0ImageError.arithmeticOverflow }
            let admitted = try budget.validateCandidate(M0ImageMetrics(width: geometry.pixelWidth, height: geometry.pixelHeight,
                                                            bytesPerRow: stride.partialValue,
                                                            scale: Double(selection.display.scale)), limits: limits)
            ownedReservation = admitted.estimatedPeakBytes - budget.retainingExtraBytes
        } catch {
            fail(budgetFailureMessage(retainingImage: false), stage: .capture)
            return
        }
        let settings: SettingsCaptureScope?
        do { settings = try interface.settingsCaptureScope(for: selection) }
        catch {
            fail("設定の画面が動いたため、撮影をやめました。もう一度範囲を選んでください。", stage: .selection)
            return
        }
        let selectionWindow = interface.selectionWindow
        guard interface.hideSelection() else {
            fail("範囲を選ぶ画面を閉じられなかったため、撮影をやめました。もう一度お試しください。", stage: .selection)
            return
        }
        #if DEBUG
        let request = SingleCaptureRequest(selection: selection, operationID: identifier, budget: budget,
                                           selectionWindow: selectionWindow, settings: settings, practice: selectedPractice,
                                           securityTrace: securityTrace, traceMode: .single)
        #else
        let request = SingleCaptureRequest(selection: selection, operationID: identifier, budget: budget,
                                           selectionWindow: selectionWindow, settings: settings,
                                           securityTrace: securityTrace, traceMode: .single)
        #endif
        let expectedCount = clipboard.changeCount
        startWorker(identifier: identifier, expectedCount: expectedCount, existing: nil, request: request,
                    ownedReservation: ownedReservation)
    }

    private func startWorker(identifier: UUID, expectedCount: Int, existing: M0ImageAsset?, request: SingleCaptureRequest?,
                             ownedReservation: Int = 0) {
        guard worker == nil else { return }
        guard workSlot.acquire(identifier, securityTrace: securityTrace, mode: .single) else {
            // Never leave the selection or retry in a silent dead end.
            if existing == nil {
                fail("ほかの処理がまだ終わっていないため、撮影を始められませんでした。少し待ってから、もう一度お試しください。", stage: .selection)
            } else {
                statusText = "ほかの処理が終わるまで、再コピーを待っています"
                interface.showProblem(activate: true)
            }
            return
        }
        workerImageBytes = max(retainedImageBytes, ownedReservation)
        isWorking = true
        problem = nil
        phase = existing == nil ? .capturing : .encoding
        statusText = existing == nil ? "画面を撮影しています…" : "画像を仕上げています…"
        worker = Task { [weak self, workSlot, securityTrace] in
            securityTrace.record(.workerStarted, mode: .single)
            defer {
                securityTrace.record(.workerReturned, mode: .single)
                workSlot.release(identifier, securityTrace: securityTrace, mode: .single)
            }
            guard let self else { return }
            defer {
                self.workerImageBytes = 0
                self.worker = nil
                self.isWorking = false
                self.retryingProblem = nil
                self.stallWatch?.cancel()
                self.stallWatch = nil
                if self.phase == .cancelling {
                    self.phase = .idle
                    if self.statusText == "やめています…" || self.statusText == Self.stalledCancellationText {
                        self.statusText = "やめました。コピーはしていません"
                    }
                }
            }
            do {
                try self.checkCurrent(identifier)
                let asset: M0ImageAsset
                if let existing { asset = existing }
                else if let request {
                    asset = try await self.capturer.capture(request, isCurrent: { [weak self] in
                        guard let self, self.operationID == identifier, !self.isStopping else { return false }
                        return self.validateEnvironment() && self.operationID == identifier
                    })
                    if let settings = request.settings, !settings.validate() { throw ScreenshotError.settingsUnavailable }
                } else { throw ScreenshotError.invalidSelection }
                try self.checkCurrent(identifier)
                // An injected service cannot bypass actual-stride adoption validation. Re-read
                // collection/UI retention after the await rather than trusting the request snapshot.
                _ = try CaptureImageBudgetContext(retainingExtraBytes: self.externalRetainedBytes())
                    .validateCandidate(asset.metrics, limits: self.limits)
                self.retainedAsset = asset
                self.workerImageBytes = self.retainedImageBytes
                securityTrace.record(.resultAdopted, mode: .single, phase: .capturing)
                if existing == nil { self.captureResultID = UUID() }
                self.phase = .encoding
                self.statusText = "画像を仕上げています…"
                let data: Data
                let encodingPlan = try self.singleImagePlan(for: asset)
                self.workerImageBytes = encodingPlan.estimatedPeakBytes - encodingPlan.retainingExtraBytes
                if let cached = self.retainedPNG, existing != nil { data = cached }
                else {
                    let result = try await self.encode(asset, encodingPlan.retainingExtraBytes)
                    try self.checkCurrent(identifier)
                    _ = try self.validatePNG(result.pngData, for: asset)
                    self.retainedPNG = result.pngData
                    securityTrace.record(.resultAdopted, mode: .single, phase: .encoding)
                    data = result.pngData
                }
                try self.checkCurrent(identifier)
                _ = try self.validatePNG(data, for: asset)
                self.workerImageBytes = try CaptureRetainedImageBudget.sum(
                    CaptureRetainedImageBudget.images([asset.image]), data.count,
                    encodingPlan.previewReserveBytes)
                self.phase = .writing
                // No await between the final operation check and the synchronous pasteboard write.
                let result = self.clipboard.writePNG(data, expectedChangeCount: expectedCount,
                                                    securityTrace: securityTrace, mode: .single)
                securityTrace.record(.clipboardOutcome, mode: .single, phase: .writing,
                                     outcome: result.writeAccepted ? .accepted : .rejected)
                if result.writeAccepted {
                    self.retainedAsset = nil
                    self.retainedPNG = nil
                    // Release the worker's byte reservation before the saver measures the shared
                    // budget; otherwise a large, already-copied capture could block its own save.
                    self.workerImageBytes = 0
                    self.operationID = nil
                    self.selectionDisplay = nil
                    #if DEBUG
                    self.selectedPractice = nil
                    #endif
                    self.phase = .idle
                    self.statusText = "コピーしました"
                    self.interface.hideProblem()
                    // The production result window acknowledges the hint only when it actually appears.
                    if self.onCaptureResult == nil {
                        self.interface.showFeedback(self.preferences.hasSeenPasteHint
                            ? "コピーしました" : "コピーしました。貼りたい所で、⌘と Vを同時に押してください")
                        self.preferences.hasSeenPasteHint = true
                    }
                    if self.interface.isOneClipActive { self.interface.returnToExternalApplication() }
                } else {
                    let conflict = result.code == .conflictBeforePrepare || result.code == .conflictAfterPrepare
                    self.fail(conflict ? "ほかのコピーと重なりました。少し待ってから再試行してください。"
                                       : "少し待ってから、もう一度お試しください。",
                              clipboardMayHaveChanged: result.prepared, stage: .clipboard)
                }
                self.onCaptureResult?(data, result.writeAccepted, self.captureResultID)
            } catch {
                guard self.operationID == identifier, !self.isStopping else { return }
                guard self.validateEnvironment(), self.operationID == identifier else { return }
                if !self.protectedDataCheck() {
                    self.recordLoss(reason: CaptureEnvironmentEvent.unspecifiedLossReason)
                    self.invalidate(message: CaptureEnvironmentEvent.unspecifiedLossReason + "、撮影をやめました。もう一度範囲を選んでください。")
                    return
                }
                if !self.observePermission() {
                    self.recordLoss(reason: "画面収録の許可が確認できなくなったため")
                    self.invalidate(message: "画面収録の許可が確認できなくなったため、撮影をやめました。もう一度範囲を選び、許可を確認してください。")
                    return
                }
                let message: String
                if self.isImageBudgetFailure(error) {
                    message = self.budgetFailureMessage(retainingImage: self.hasRetainedImage)
                } else if self.hasRetainedImage {
                    message = "画像を仕上げられませんでした。撮った画像は残っているので、もう一度コピーするか、画像を消してやり直してください。"
                } else if let failure = error as? ScreenshotError {
                    switch failure {
                    case .practiceUnavailable: message = "練習画面の内側で範囲を選んでください。画面を動かした時は、選び直してください。"
                    case .settingsUnavailable: message = "設定の画面が動いたため、撮影をやめました。もう一度範囲を選んでください。"
                    case .displayChanged: message = "ディスプレイの接続や設定が変わったため、撮影をやめました。もう一度範囲を選んでください。"
                    case .imageLimitExceeded: message = "範囲が大きすぎて扱えません。もう少し小さい範囲を選んでください。"
                    default: message = "画面を撮影できませんでした。もう一度範囲を選んでください。"
                    }
                } else { message = "画面を撮影できませんでした。もう一度範囲を選んでください。" }
                self.fail(message, stage: self.hasRetainedImage ? .encoding : .capture)
            }
        }
    }

    private func checkCurrent(_ identifier: UUID) throws {
        guard operationID == identifier, !isStopping, !Task.isCancelled else { throw ScreenshotError.invalidated }
        guard validateEnvironment(), operationID == identifier else { throw ScreenshotError.invalidated }
        guard protectedDataCheck() else { throw ScreenshotError.protectedDataUnavailable }
        guard observePermission() else { throw ScreenshotError.permissionRequired }
    }

    private func singleImagePlan(for asset: M0ImageAsset) throws -> M0CompositionPlan {
        try M0ImageComposer.makePlan(assets: [asset], limits: limits,
                                     retainingExtraBytes: externalRetainedBytes())
    }

    private func validatePNG(_ data: Data, for asset: M0ImageAsset) throws -> Int {
        let plan = try singleImagePlan(for: asset)
        return try M0ImageComposer.validateEncodedBytes(plan: plan, pngByteCount: data.count,
                                                       isSingleImage: true, limits: limits)
    }

    private func budgetFailureMessage(retainingImage: Bool) -> String {
        retainingImage
            ? "画像が大きすぎて、集めている画像と合わせると扱えません。集めた画像と今の画像はそのまま残っています。もう一度コピーするか、この画像を消して小さい範囲を選んでください。"
            : "画像が大きすぎて、集めている画像と合わせると扱えません。集めた画像はそのまま残っています。もう少し小さい範囲を選んでください。"
    }

    private func isImageBudgetFailure(_ error: any Error) -> Bool {
        if (error as? ScreenshotError) == .imageLimitExceeded { return true }
        guard let imageError = error as? M0ImageError else { return false }
        switch imageError {
        case .invalidMetrics, .countLimit, .dimensionLimit, .sourcePixelLimit,
             .outputPixelLimit, .memoryLimit, .arithmeticOverflow: return true
        default: return false
        }
    }

    private func validateEnvironment(startIfNeeded: Bool = false) -> Bool {
        let available = startIfNeeded ? interface.prepareCaptureEnvironment() : interface.validateCaptureEnvironment()
        guard available else {
            // Never turn a session-fence failure into an image-retaining retry problem.
            recordLoss(reason: CaptureEnvironmentEvent.unspecifiedLossReason)
            invalidate(message: interface.captureEnvironmentStatus)
            return false
        }
        return true
    }

    private func observePermission() -> Bool {
        let allowed = permissionCheck()
        if allowed {
            hasObservedPermission = true
            permissionStatus = .granted
        } else if hasObservedPermission {
            permissionStatus = .noLongerAvailable
        } else {
            permissionStatus = hasRequestedPermission ? .requestUnconfirmed : .notConfirmed
        }
        return allowed
    }

    private func fail(_ message: String, clipboardMayHaveChanged: Bool = false,
                      stage: SingleCaptureFailureStage = .capture) {
        _ = interface.hideSelection()
        problem = SingleCaptureProblem(stage: stage, message: message, clipboardMayHaveChanged: clipboardMayHaveChanged)
        phase = .failure
        statusText = hasRetainedImage ? "コピーできていない画像があります" : stage == .selection ? "撮影を始められませんでした" : "撮影できませんでした"
        interface.showProblem(activate: false)
    }
}
