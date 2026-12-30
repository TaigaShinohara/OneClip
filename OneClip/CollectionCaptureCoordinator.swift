import AppKit
import Combine
import Foundation

enum CollectionCapturePhase: String {
    case idle, onboarding, permission, ready, selecting, capturing, reviewingReplacement, encoding, writing, cancelling
}

struct CollectionItemMetadata: Identifiable {
    let id: UUID
    let index: Int
    let image: CGImage
    let width: Int
    let height: Int
    let scale: Double
}

/// A confirmation identifies one revision without retaining any image or completed output.
struct CollectionDeletionTarget: Equatable, Sendable {
    let sessionID: UUID
    let revision: UUID
    let index: Int
    let assetID: UUID
}

private final class CollectionImageBorrow {
    weak var image: CGImage?
    init(_ image: CGImage) { self.image = image }
}

struct CollectionReplacement: Identifiable {
    let id = UUID()
    let sessionID: UUID
    let contentRevision: UUID
    let assetID: UUID
    let index: Int
    let original: M0ImageAsset
    let candidate: M0ImageAsset
}

@MainActor
protocol CollectionCaptureInterface: SingleCaptureInterface {
    func showCollection(activate: Bool)
    /// True while the user has not moved on to another app since starting this capture.
    var isStillAtCollectionOrigin: Bool { get }
    func hideCollection()
    func showCollectionGuide(started: @escaping @MainActor () -> Void,
                             cancelled: @escaping @MainActor () -> Void)
    func showCollectionPermission()
    var collectionCopyBlocked: Bool { get }
    func hideCollectionGuide()
    func hideCollectionPermission()
    func dismissCollectionUI()
    func rememberCollectionOrigin()
    func returnToCollectionOrigin()
    func hideCollectionSelection() -> Bool
    func prepareForCollectionSelection() -> Bool
    /// 保存とコピーが済んで隠れている注釈の画像を手放し、次の処理へメモリを空ける。
    func releaseFinishedAnnotation()
}

extension CollectionCaptureInterface {
    var collectionCopyBlocked: Bool { captureEntryBlocked }
    func releaseFinishedAnnotation() {}
    func hideCollectionGuide() { hideCaptureGuide() }
    func hideCollectionPermission() { hidePermission() }
    func dismissCollectionUI() { dismissAll() }
    func rememberCollectionOrigin() { rememberExternalApplication() }
    var isStillAtCollectionOrigin: Bool { isOneClipActive }
    func returnToCollectionOrigin() { returnToExternalApplication() }
    func hideCollectionSelection() -> Bool { hideSelection() }
    func prepareForCollectionSelection() -> Bool { prepareForSelection() }
}

/// A collection owns its sources; workers borrow immutable references until actual completion.
@MainActor
final class CollectionCaptureCoordinator: ObservableObject {
    static let shared: CollectionCaptureCoordinator = {
        let interface = NativeCaptureInterface.shared
        #if DEBUG
        if M3FailureLab.isEnabled {
            let value = M3FailureLab.shared.makeCoordinator(interface: interface)
            interface.collectionCoordinator = value
            return value
        }
        #endif
        let value = CollectionCaptureCoordinator(capturer: ScreenshotService(), interface: interface)
        value.onCaptureResult = { CaptureResultController.shared.receive($0, copied: $1, id: $2, mode: .collection) }
        value.onAnnotateRequest = { CaptureResultController.shared.annotate(afterSaving: $0) }
        interface.collectionCoordinator = value
        #if DEBUG
        value.practiceScopeProvider = { [weak interface] display in try interface?.practiceScope(for: display) }
        #endif
        return value
    }()

    var onCaptureResult: (@MainActor (Data, Bool, UUID) -> Void)?
    /// コピーした完成画像の保存が終わったら、続けて注釈の編集画面を開く。
    var onAnnotateRequest: (@MainActor (UUID) -> Void)?
    var externalRetainedBytes: @MainActor () throws -> Int = { 0 }

    @Published private(set) var phase = CollectionCapturePhase.idle
    @Published private(set) var assets: [M0ImageAsset] = []
    @Published private(set) var completed: M0CompositionResult?
    @Published private(set) var statusText = "必要なところを集めて、一枚にコピーできます"
    @Published private(set) var isWorking = false
    @Published private(set) var replacementIndex: Int?
    @Published private(set) var pendingReplacement: CollectionReplacement?
    @Published private(set) var permissionMessage = "画面収録の許可を確認してください。完成画像はこのMacに保存します。外部送信は行いません。"
    @Published private(set) var permissionStatus = CapturePermissionStatus.notChecked
    @Published private(set) var contentRevision = UUID()
    @Published private(set) var copiedContentRevision: UUID?
    @Published private(set) var invalidationNotice: String?
    @Published var previewExpanded = false
    /// nilは全体表示。数値は画像1px＝画面1pxを100%とした表示倍率。
    @Published var previewZoomPercent: Int?
    var previewActualPixels: Bool {
        get { previewZoomPercent != nil }
        set { previewZoomPercent = newValue ? (previewZoomPercent ?? 100) : nil }
    }
    @Published var replacementShowsCandidate = true
    @Published var replacementZoomPercent: Int?
    var replacementActualPixels: Bool {
        get { replacementZoomPercent != nil }
        set { replacementZoomPercent = newValue ? (replacementZoomPercent ?? 100) : nil }
    }
    var externalOperationBlocked: @MainActor () -> Bool = { false }
    var externalOperationMessage: @MainActor () -> String? = { nil }
    var externalWorkInProgress: @MainActor () -> Bool = { false }
    var canEndSession: Bool { phase != .writing && phase != .cancelling && !externalWorkInProgress() }
    var recoverExternalOperation: @MainActor () -> Void = {}
    var blockedOperationMessage: String? { externalOperationBlocked() ? externalOperationMessage() : nil }
    private var assetIDs: [UUID] = []
    // A disappearing SwiftUI view may briefly borrow the former image. No history is owned here.
    private var retiredImageBorrows: [CollectionImageBorrow] = []
    private var retiredImageBytes: Int {
        var total = 0
        for borrow in retiredImageBorrows {
            guard let image = borrow.image else { continue }
            let bytes = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
            let sum = total.addingReportingOverflow(bytes.partialValue)
            guard !bytes.overflow, !sum.overflow else { return Int.max }
            total = sum.partialValue
        }
        return total
    }
    private func additionalRetainedImageBytes() throws -> Int {
        let external = try externalRetainedBytes()
        guard external >= 0 else { throw M0ImageError.invalidMetrics }
        let total = retiredImageBytes.addingReportingOverflow(external)
        guard !total.overflow else { throw M0ImageError.arithmeticOverflow }
        return total.partialValue
    }
    private func trackRetiringImage(_ image: CGImage) {
        retiredImageBorrows.removeAll { $0.image == nil }
        if !retiredImageBorrows.contains(where: { $0.image === image }) {
            retiredImageBorrows.append(CollectionImageBorrow(image))
        }
    }
    private var permissionWasGranted = false
    private var hasRequestedPermission = false
    private(set) var sessionID: UUID?
    private(set) var revision = UUID()
    var items: [CollectionItemMetadata] {
        assets.indices.map { index in
            CollectionItemMetadata(id: assetIDs[index], index: index, image: assets[index].image,
                width: assets[index].image.width, height: assets[index].image.height, scale: assets[index].scale)
        }
    }
    var isActive: Bool { sessionID != nil }
    var hasRetainedImages: Bool { !assets.isEmpty }
    var isFull: Bool { assets.count >= limits.maximumCount }
    var isCopiedCurrent: Bool { copiedContentRevision == contentRevision && copiedContentRevision != nil }
    var needsEndConfirmation: Bool { pendingReplacement != nil || (hasRetainedImages && !isCopiedCurrent) }
    var contentStatusText: String {
        guard !assets.isEmpty else { return "まだ画像がありません。範囲を選んで追加できます" }
        let state = copiedContentRevision == nil ? "未コピー"
            : (isCopiedCurrent ? "コピー後の変更なし" : "コピー後に変更あり")
        return "集めた画像：\(assets.count)/4枚・\(state)"
    }
    var latestResultText: String { statusText }
    var canEdit: Bool { isActive && phase == .ready && !isWorking && !interface.captureEntryBlocked
        && !externalOperationBlocked() && !isStopping && pendingReplacement == nil }
    var canAdd: Bool { canEdit && assets.count < limits.maximumCount && !workSlot.isOccupied }
    var canCopy: Bool { isActive && phase == .ready && !isWorking && !interface.collectionCopyBlocked
        && !externalOperationBlocked() && !isStopping && pendingReplacement == nil
        && !assets.isEmpty && !workSlot.isOccupied }
    var canStartSingle: Bool { !isStopping && !isWorking && pendingReplacement == nil
        && (phase == .idle || phase == .ready) && !workSlot.isOccupied }
    var plan: M0CompositionPlan? { try? M0ImageComposer.makePlan(assets: assets, limits: limits) }
    /// Checked aggregate source/UI estimate. This is not a process RSS promise.
    var retainedImageBytes: Int {
        do {
            let owned = try Self.ownerBytes(sources: assets, candidate: pendingReplacement?.candidate,
                                            completed: completed, previewBytes: plan?.previewReserveBytes ?? 0)
            return try CaptureRetainedImageBudget.sum(retiredImageBytes, max(owned, workerImageBytes))
        } catch { return Int.max }
    }
    private static func ownerBytes(sources: [M0ImageAsset], candidate: M0ImageAsset? = nil,
                                   completed: M0CompositionResult? = nil, previewBytes: Int) throws -> Int {
        var images = sources.map(\.image)
        if let candidate { images.append(candidate.image) }
        if let completed { images.append(completed.image) }
        return try CaptureRetainedImageBudget.sum(CaptureRetainedImageBudget.images(images),
                                                  completed?.pngData.count ?? 0, previewBytes)
    }
    /// All consumers now use the same complete owner snapshot.
    var annotationRetainedImageBytes: Int { retainedImageBytes }

    func prepareForSingleCapture() -> Bool {
        guard canStartSingle else { return false }
        if hasRetainedImages {
            guard environmentAvailable() else { return false }
            if !permissionCheck() || !protectedDataCheck() {
                // Entry into the other mode must also fence this mode's retained images.
                invalidate(message: "画面収録の許可かMacの状態が変わりました。")
            }
        }
        completed = nil
        return true
    }
    func acknowledgeInvalidation() { invalidationNotice = nil }

    private let capturer: any ScreenshotCapturing
    private let interface: any CollectionCaptureInterface
    private let clipboard: any CaptureClipboardWriting
    private let workSlot: CaptureWorkerSlot
    private let preferences: CapturePreferences
    let securityTrace: CaptureSecurityTrace
    private let limits: M0ImageLimits
    private let permissionCheck: @MainActor () -> Bool
    private let permissionRequest: @MainActor () -> Bool
    private let protectedDataCheck: @MainActor () -> Bool
    private let displayAtPointer: @MainActor () throws -> CaptureDisplaySnapshot
    private let compose: @Sendable ([M0ImageAsset], M0ImageLimits) async throws -> M0CompositionResult
    private var worker: Task<Void, Never>?
    private var workerImageBytes = 0
    private var selectionDisplay: CaptureDisplaySnapshot?
    private var isStopping = false
    private var hasAdoptedSource = false
    #if DEBUG
    var practiceScopeProvider: (@MainActor (CaptureDisplaySnapshot) throws -> PracticeCaptureScope?)?
    private var selectedPractice: PracticeCaptureScope?
    #endif

    init(capturer: any ScreenshotCapturing, interface: any CollectionCaptureInterface,
         clipboard: any CaptureClipboardWriting = GeneralCaptureClipboard(),
         workSlot: CaptureWorkerSlot = .shared, preferences: CapturePreferences = .shared,
         limits: M0ImageLimits = .init(),
         securityTrace: CaptureSecurityTrace = .disabled,
         permissionCheck: @escaping @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() },
         permissionRequest: @escaping @MainActor () -> Bool = { CGRequestScreenCaptureAccess() },
         protectedDataCheck: @escaping @MainActor () -> Bool = { NSApp.isProtectedDataAvailable },
         displayAtPointer: @escaping @MainActor () throws -> CaptureDisplaySnapshot = {
             try ScreenshotService.snapshotAtPointer()
         },
         compose: (@Sendable ([M0ImageAsset], M0ImageLimits) async throws -> M0CompositionResult)? = nil) {
        self.capturer = capturer; self.interface = interface; self.clipboard = clipboard
        self.workSlot = workSlot; self.preferences = preferences; self.limits = limits
        self.permissionCheck = permissionCheck; self.permissionRequest = permissionRequest
        self.protectedDataCheck = protectedDataCheck; self.displayAtPointer = displayAtPointer
        self.securityTrace = securityTrace
        self.compose = compose ?? { assets, limits in
            try await M0ImageComposer.composeCancellable(assets: assets, limits: limits,
                                                       securityTrace: securityTrace, mode: .collection)
        }
    }

    /// Explicit addition differs from the next independent collection after a successful copy.
    func beginFromShortcut() {
        if invalidationNotice != nil || pendingReplacement != nil || (isFull && !isCopiedCurrent) {
            showPanel()
            return
        }
        if isCopiedCurrent { beginNewSession() } else { beginOrAdd() }
    }

    func beginNewSession(discardConfirmed: Bool = false) {
        guard !isStopping, !interface.captureEntryBlocked, !isWorking, !workSlot.isOccupied,
              !externalOperationBlocked(), pendingReplacement == nil || discardConfirmed else { return }
        guard environmentAvailable(start: true) else { return }
        if needsEndConfirmation && !discardConfirmed {
            statusText = "コピーしていない画像があります。先に今の集めてコピーを終えてから、新しく始めてください"
            showPanel(); return
        }
        // Admission precedes ending a copied draft; an ordinary gate rejection preserves it.
        guard interface.prepareForCollectionSelection() else { return }
        if isActive { releaseSession() }
        acknowledgeInvalidation()
        beginOrAdd()
    }

    /// 範囲をコピーで保存した画像を1枚目にして、続きの範囲を選び始められる状態。
    /// コピーしていない集めた画像がある間は、混ぜたり消したりしない。
    var canStartFromSavedImage: Bool {
        !isStopping && !interface.captureEntryBlocked && !isWorking && !workSlot.isOccupied
            && !externalOperationBlocked() && !needsEndConfirmation && invalidationNotice == nil
            && [.idle, .ready].contains(phase)
    }

    /// `load` は利用できる画像バッファの追加分（bytes）を受け取り、保存済みPNGを別スレッドで読む。
    func beginFromSavedImage(load: @escaping @Sendable (M0ImageLimits, Int) throws -> M0ImageAsset) {
        guard canStartFromSavedImage, environmentAvailable(start: true) else { return }
        guard permissionCheck(), protectedDataCheck() else {
            interface.showFeedback("画面収録の許可かMacの状態を確認できません。メニューから、もう一度撮影してください"); return
        }
        guard interface.prepareForCollectionSelection() else { return }
        let extra: Int
        if isActive { releaseSession() }
        do {
            extra = try additionalRetainedImageBytes()
            guard limits.maximumImageBytes > 0, extra < limits.maximumImageBytes else { throw M0ImageError.memoryLimit }
        } catch {
            interface.showFeedback("メモリが足りず、画像を足せません。少し待ってから、もう一度お試しください"); return
        }
        let identifier = UUID()
        guard workSlot.acquire(identifier, securityTrace: securityTrace, mode: .collection) else { return }
        interface.rememberCollectionOrigin()
        let session = UUID()
        sessionID = session; revision = UUID(); contentRevision = UUID()
        let token = revision
        workerImageBytes = limits.maximumImageBytes - extra
        phase = .capturing; isWorking = true
        statusText = "撮った画像を読み込んでいます…"
        let limits = self.limits
        worker = Task { [weak self, workSlot, securityTrace] in
            securityTrace.record(.workerStarted, mode: .collection, phase: .capturing)
            var adopted = false
            do {
                let asset = try await Task.detached(priority: .userInitiated) { try load(limits, extra) }.value
                if let self, self.isCurrent(session: session, token: token), !Task.isCancelled {
                    _ = try M0ImageComposer.validateChange(existing: [], candidate: asset, limits: limits,
                                                                    retainingExtraBytes: self.additionalRetainedImageBytes())
                    self.assets = [asset]; self.assetIDs = [UUID()]
                    self.contentRevision = UUID(); self.revision = UUID()
                    self.hasAdoptedSource = true; self.phase = .ready
                    self.statusText = "撮った画像を1枚目にしました"
                    adopted = true
                }
            } catch {
                if let self, self.isCurrent(session: session, token: token), !Task.isCancelled {
                    self.releaseSession()
                    self.interface.showFeedback("撮った画像を読み込めませんでした。画像は保存フォルダに残っています")
                }
            }
            securityTrace.record(.workerReturned, mode: .collection, phase: .capturing)
            workSlot.release(identifier, securityTrace: securityTrace, mode: .collection)
            guard let self else { return }
            self.finishWorker(identifier)
            // 読込みの直後に続きの範囲を選ぶ。Escでやめれば、1枚目が入ったパネルへ戻る。
            if adopted, self.sessionID == session { self.beginOrAdd(rememberOrigin: false) }
        }
    }

    func canMove(assetID: UUID, by offset: Int) -> Bool {
        guard canEdit, !workSlot.isOccupied, abs(offset) == 1,
              let index = assetIDs.firstIndex(of: assetID) else { return false }
        return assets.indices.contains(index + offset)
    }

    /// 隣り合う画像の順序だけを入れ替える（D18）。画像そのものと識別子は変えない。
    @discardableResult
    func move(assetID: UUID, by offset: Int) -> Bool {
        guard canMove(assetID: assetID, by: offset), let index = assetIDs.firstIndex(of: assetID),
              environmentAvailable() else { return false }
        guard permissionCheck(), protectedDataCheck() else {
            invalidate(message: CaptureEnvironmentEvent.unspecifiedLossReason + "です。"); return false
        }
        completed = nil
        assets.swapAt(index, index + offset); assetIDs.swapAt(index, index + offset)
        revision = UUID(); contentRevision = UUID()
        statusText = "\(index + 1)枚目を\(index + offset + 1)枚目へ移しました"
        return true
    }

    func beginOrAdd() {
        beginOrAdd(rememberOrigin: true)
    }

    private func beginOrAdd(rememberOrigin: Bool) {
        #if DEBUG
        if M2FailureLab.isEnabled { return }
        #endif
        guard !isStopping, !interface.captureEntryBlocked, !isWorking, !workSlot.isOccupied,
              !externalOperationBlocked(), pendingReplacement == nil else { return }
        guard environmentAvailable(start: true) else { return }
        if invalidationNotice != nil { interface.showCollection(activate: true); return }
        if !isActive { sessionID = UUID(); revision = UUID(); contentRevision = UUID(); phase = .ready }
        if rememberOrigin { interface.rememberCollectionOrigin() }
        if !(preferences.hasSeenCollectionGuide || preferences.hasSeenWelcome) {
            let token = revision
            phase = .onboarding
            interface.showCollectionGuide(started: { [weak self] in
                guard let self, self.revision == token, self.phase == .onboarding else { return }
                self.interface.hideCollectionGuide()
                self.preferences.hasSeenCollectionGuide = true
                self.phase = .ready
                self.beginOrAdd(rememberOrigin: false)
            }, cancelled: { [weak self] in
                guard self?.revision == token else { return }
                self?.discard()
            })
            return
        }
        guard phase == .ready else { return }
        guard assets.count < limits.maximumCount else {
            statusText = "追加するには、先に1枚削除してください。"
            interface.showCollection(activate: true)
            return
        }
        select(replacing: nil)
    }

    func showPanel() {
        if !isActive, invalidationNotice != nil { interface.showCollection(activate: true); return }
        guard isActive, environmentAvailable() else { return }
        guard permissionCheck(), protectedDataCheck() else { invalidate(message: CaptureEnvironmentEvent.unspecifiedLossReason + "です。"); return }
        interface.showCollection(activate: true)
    }

    func replace(at index: Int) {
        guard canEdit, assets.indices.contains(index), !workSlot.isOccupied else { return }
        interface.rememberCollectionOrigin()
        select(replacing: index)
    }

    func replace(assetID: UUID) {
        guard let index = assetIDs.firstIndex(of: assetID) else { return }
        replace(at: index)
    }

    private func select(replacing index: Int?) {
        guard environmentAvailable() else { return }
        guard observePermission() else {
            // Never retain existing sources after a permission loss.
            if !assets.isEmpty { invalidate(message: "画面収録の許可を確認できなくなりました。"); return }
            phase = .permission
            interface.showCollectionPermission()
            return
        }
        guard protectedDataCheck() else { invalidate(message: "画面がロックされているなどで撮影できません。解除してから、もう一度範囲を選んでください"); return }
        completed = nil // Release old output/PNG before acquiring a candidate.
        guard interface.prepareForCollectionSelection() else { fail("別の操作が終わってから追加してください"); return }
        do {
            let display = try displayAtPointer()
            #if DEBUG
            selectedPractice = try practiceScopeProvider?(display)
            #endif
            selectionDisplay = display
            replacementIndex = index
            revision = UUID()
            let token = revision
            phase = .selecting
            securityTrace.record(.operationStarted, mode: .collection, phase: .selecting)
            statusText = index.map { "\($0 + 1)枚目を撮り直す範囲を選んでください（Escで今の画像を残します）" } ?? "追加する範囲を選んでください（Escでやめます）"
            interface.hideCollection()
            interface.showSelection(on: display, selected: { [weak self] selection in
                self?.confirm(selection, token: token)
            }, cancelled: { [weak self] in
                guard self?.revision == token else { return }
                self?.cancelOperation()
            })
        } catch ScreenshotError.displayChanged {
            environmentDidChange(.displayChanged)
        } catch { fail("選択する画面を確認できません。画面の内側で選び直してください") }
    }

    func requestPermission() {
        guard phase == .permission, !isStopping, !interface.captureEntryBlocked, environmentAvailable() else { return }
        hasRequestedPermission = true
        _ = permissionRequest()
        if !observePermission() { permissionStatus = permissionWasGranted ? .noLongerAvailable : .requestUnconfirmed }
        permissionMessage = permissionStatus == .granted ? "許可を確認できました。範囲を選べます。"
            : "許可を確認できません。システム設定でOneClipを確認してください。"
    }

    /// 設定の途中でアプリが開き直された時に、同じ案内の続きを出す。撮影も許可要求も始めない。
    func resumePermissionSetup() {
        guard !isStopping, !isActive, phase == .idle, !isWorking, !workSlot.isOccupied,
              !interface.captureEntryBlocked, !externalOperationBlocked(), environmentAvailable(start: true) else { return }
        sessionID = UUID(); revision = UUID(); contentRevision = UUID()
        hasRequestedPermission = true
        _ = observePermission()
        phase = .permission
        interface.showCollectionPermission()
    }

    func refreshPermissionStatus() {
        guard phase == .permission, !isStopping else { return }
        _ = observePermission()
        permissionMessage = permissionStatus == .granted ? "許可を確認できました。範囲を選べます。"
            : "画面収録の許可を確認してください。"
    }

    private func observePermission() -> Bool {
        if permissionCheck() { permissionWasGranted = true; permissionStatus = .granted; return true }
        permissionStatus = permissionWasGranted ? .noLongerAvailable : (hasRequestedPermission ? .requestUnconfirmed : .notConfirmed)
        return false
    }

    func retryPermission() {
        guard phase == .permission, !interface.captureEntryBlocked, environmentAvailable() else { return }
        guard observePermission() else { permissionMessage = "許可を確認してから範囲を選んでください"; return }
        interface.hideCollectionPermission(); phase = .ready; beginOrAdd(rememberOrigin: false)
    }

    private func confirm(_ selection: CaptureSelection, token: UUID) {
        guard phase == .selecting, revision == token else { return }
        // 選択画面は確定後の入力を受け付けないため、ここから先は必ず閉じて結果を示す。
        guard selection.display == selectionDisplay, worker == nil, !interface.captureEntryBlocked else {
            fail("ほかの操作と重なったため、撮影をやめました。集めた画像は残っています。もう一度範囲を選んでください")
            return
        }
        guard environmentAvailable() else { return }
        do {
            let geometry = try RegionGeometry.plan(selection: selection, filterScale: selection.display.scale)
            let (stride, overflow) = geometry.pixelWidth.multipliedReportingOverflow(by: 4)
            guard !overflow else { throw M0ImageError.arithmeticOverflow }
            let budget = CaptureImageBudgetContext(existing: assets.map(\.metrics), replacementIndex: replacementIndex,
                                                   retainingExtraBytes: try additionalRetainedImageBytes())
            let admitted = try budget.validateCandidate(M0ImageMetrics(width: geometry.pixelWidth, height: geometry.pixelHeight,
                                                            bytesPerRow: stride, scale: Double(selection.display.scale)), limits: limits)
            let settings = try interface.settingsCaptureScope(for: selection)
            let selectionWindow = interface.selectionWindow
            guard interface.hideCollectionSelection() else { fail("選択画面を閉じられず、取得を中止しました"); return }
            let identifier = UUID()
            guard workSlot.acquire(identifier, securityTrace: securityTrace, mode: .collection) else { fail("前の処理が終わるまで待ってください"); return }
            #if DEBUG
            let request = SingleCaptureRequest(selection: selection, operationID: identifier, budget: budget,
                                               selectionWindow: selectionWindow, settings: settings, practice: selectedPractice,
                                               securityTrace: securityTrace, traceMode: .collection)
            #else
            let request = SingleCaptureRequest(selection: selection, operationID: identifier, budget: budget,
                                               selectionWindow: selectionWindow, settings: settings,
                                               securityTrace: securityTrace, traceMode: .collection)
            #endif
            let session = sessionID
            let target = replacementIndex
            workerImageBytes = admitted.estimatedPeakBytes - budget.retainingExtraBytes
            phase = .capturing; isWorking = true
            statusText = "画像を取得しています…"
            worker = Task { [weak self, workSlot, securityTrace] in
                securityTrace.record(.workerStarted, mode: .collection, phase: .capturing)
                defer {
                    securityTrace.record(.workerReturned, mode: .collection, phase: .capturing)
                    workSlot.release(identifier, securityTrace: securityTrace, mode: .collection)
                }
                guard let self else { return }
                defer { self.finishWorker(identifier) }
                do {
                    guard self.isCurrent(session: session, token: token), !Task.isCancelled else { return }
                    let candidate = try await self.capturer.capture(request, isCurrent: { [weak self] in
                        self?.isCurrent(session: session, token: token) == true
                    })
                    guard self.isCurrent(session: session, token: token), !Task.isCancelled else { return }
                    if let settings = request.settings, !settings.validate() { throw ScreenshotError.settingsUnavailable }
                    // A retake whose target vanished must fail, never silently become an extra source.
                    if let target, session == nil || !self.assets.indices.contains(target) { throw ScreenshotError.invalidSelection }
                    let freshBudget = CaptureImageBudgetContext(existing: self.assets.map(\.metrics),
                        replacementIndex: target, retainingExtraBytes: try self.additionalRetainedImageBytes())
                    let adopted = try freshBudget.validateCandidate(candidate.metrics, limits: self.limits)
                    self.workerImageBytes = adopted.estimatedPeakBytes - freshBudget.retainingExtraBytes
                    if let target, let session, self.assets.indices.contains(target) {
                        self.pendingReplacement = CollectionReplacement(sessionID: session,
                            contentRevision: self.contentRevision, assetID: self.assetIDs[target], index: target,
                            original: self.assets[target], candidate: candidate)
                        self.replacementShowsCandidate = true; self.replacementActualPixels = false
                        self.phase = .reviewingReplacement
                        self.statusText = ""
                    } else {
                        self.assets.append(candidate); self.assetIDs.append(UUID())
                        self.contentRevision = UUID(); self.phase = .ready
                        let warning = self.firstLossWarningSuffix()
                        self.statusText = self.assets.count == 1
                            ? "別のアプリに移ってからでも追加できます" + warning
                            : warning.isEmpty ? "" : "画像を追加しました" + warning
                    }
                    self.hasAdoptedSource = true
                    securityTrace.record(.resultAdopted, mode: .collection, phase: .capturing)
                    self.revision = UUID(); self.replacementIndex = nil; self.selectionDisplay = nil
                    self.interface.showCollection(activate: self.interface.isStillAtCollectionOrigin)
                } catch {
                    guard self.isCurrent(session: session, token: token), !Task.isCancelled else { return }
                    if error as? ScreenshotError == .displayChanged {
                        self.environmentDidChange(.displayChanged)
                        return
                    }
                    self.fail(self.errorMessage(error, fallback: "撮影できませんでした。元の画像は残っています。もう一度範囲を選んでください"))
                }
            }
        } catch { fail(errorMessage(error, fallback: "範囲を確認できません。選び直してください")) }
    }

    func acceptReplacement(id: UUID) {
        guard let pending = pendingReplacement, pending.id == id, !isWorking,
              !externalOperationBlocked(), !interface.collectionCopyBlocked,
              sessionID == pending.sessionID, contentRevision == pending.contentRevision,
              assetIDs.indices.contains(pending.index), assetIDs[pending.index] == pending.assetID,
              environmentAvailable() else { return }
        guard permissionCheck(), protectedDataCheck() else {
            invalidate(message: "画面収録の許可かMacの状態が変わりました。"); return
        }
        do {
            _ = try M0ImageComposer.validateChange(existing: assets, replacementIndex: pending.index,
                                                   candidate: pending.candidate, limits: limits)
            trackRetiringImage(assets[pending.index].image)
            assets[pending.index] = pending.candidate
            pendingReplacement = nil; completed = nil
            contentRevision = UUID(); revision = UUID(); phase = .ready
            statusText = "画像を差し替えました"
        } catch { statusText = errorMessage(error, fallback: "差し替えられませんでした。元の画像は残っています。もう一度試してください") }
    }

    func keepOriginalReplacement(id: UUID) {
        guard pendingReplacement?.id == id, !isWorking else { return }
        guard environmentAvailable() else { return }
        guard permissionCheck(), protectedDataCheck() else {
            invalidate(message: "画面収録の許可かMacの状態が変わりました。"); return
        }
        if let image = pendingReplacement?.candidate.image { trackRetiringImage(image) }
        pendingReplacement = nil; revision = UUID(); phase = .ready
        statusText = "今の画像を残しました。内容は変わっていません"
    }

    func retryReplacement(id: UUID) {
        guard let pending = pendingReplacement, pending.id == id, !isWorking else { return }
        let assetID = pending.assetID
        keepOriginalReplacement(id: id)
        replace(assetID: assetID)
    }

    func deletionTarget(assetID: UUID) -> CollectionDeletionTarget? {
        guard let index = assetIDs.firstIndex(of: assetID) else { return nil }
        return deletionTarget(at: index)
    }

    func deletionTarget(at index: Int) -> CollectionDeletionTarget? {
        guard canEdit, !workSlot.isOccupied, assets.indices.contains(index), let sessionID else { return nil }
        guard environmentAvailable() else { return nil }
        guard permissionCheck(), protectedDataCheck() else {
            invalidate(message: CaptureEnvironmentEvent.unspecifiedLossReason + "です。")
            return nil
        }
        return CollectionDeletionTarget(sessionID: sessionID, revision: revision, index: index, assetID: assetIDs[index])
    }

    @discardableResult
    func delete(_ target: CollectionDeletionTarget) -> Bool {
        guard canEdit, !workSlot.isOccupied, sessionID == target.sessionID,
              revision == target.revision, assets.indices.contains(target.index), assetIDs[target.index] == target.assetID else { return false }
        guard environmentAvailable() else { return false }
        guard permissionCheck(), protectedDataCheck() else {
            invalidate(message: CaptureEnvironmentEvent.unspecifiedLossReason + "です。")
            return false
        }
        trackRetiringImage(assets[target.index].image)
        completed = nil; assets.remove(at: target.index); assetIDs.remove(at: target.index)
        revision = UUID(); contentRevision = UUID()
        statusText = assets.isEmpty ? "まだ画像がありません。範囲を選んで追加できます" : "画像を削除しました"
        return true
    }

    func preparePreview() { encodeAndOptionallyCopy(write: false) }
    func copy(thenAnnotate: Bool = false) { encodeAndOptionallyCopy(write: true, annotate: thenAnnotate) }

    private func encodeAndOptionallyCopy(write: Bool, annotate: Bool = false) {
        guard canCopy, environmentAvailable(), let session = sessionID else { return }
        guard permissionCheck(), protectedDataCheck() else { invalidate(message: CaptureEnvironmentEvent.unspecifiedLossReason + "です。"); return }
        interface.rememberCollectionOrigin()
        interface.releaseFinishedAnnotation()
        let identifier = UUID()
        guard workSlot.acquire(identifier, securityTrace: securityTrace, mode: .collection) else { return }
        let token = revision
        let content = contentRevision
        let extra: Int
        do { extra = try additionalRetainedImageBytes() }
        catch {
            fail("ほかの処理がメモリを使っています。少し待ってから、もう一度コピーしてください")
            workSlot.release(identifier, securityTrace: securityTrace, mode: .collection)
            return
        }
        var compositionLimits = limits
        guard extra >= 0, extra < limits.maximumImageBytes else {
            fail("ほかの処理がメモリを使っています。少し待ってから、もう一度コピーしてください"); workSlot.release(identifier, securityTrace: securityTrace, mode: .collection); return
        }
        compositionLimits.maximumImageBytes -= extra
        let sources = assets // Immutable aliases, not duplicated image buffers.
        let cached = completed
        do {
            let admitted = try M0ImageComposer.makePlan(assets: sources, limits: limits, retainingExtraBytes: extra)
            workerImageBytes = cached == nil ? admitted.estimatedPeakBytes - extra
                : try Self.ownerBytes(sources: sources, completed: cached, previewBytes: admitted.previewReserveBytes)
        } catch {
            fail("ほかの処理がメモリを使っています。少し待ってから、もう一度コピーしてください")
            workSlot.release(identifier, securityTrace: securityTrace, mode: .collection)
            return
        }
        completed = nil
        let expectedCount = clipboard.changeCount
        isWorking = true; phase = .encoding; statusText = "完成画像を準備しています…"
        worker = Task { [weak self, workSlot, securityTrace] in
            securityTrace.record(.workerStarted, mode: .collection, phase: .encoding)
            defer {
                securityTrace.record(.workerReturned, mode: .collection, phase: .encoding)
                workSlot.release(identifier, securityTrace: securityTrace, mode: .collection)
            }
            guard let self else { return }
            defer { self.finishWorker(identifier) }
            do {
                guard self.isCurrent(session: session, token: token), !Task.isCancelled else { return }
                let result: M0CompositionResult
                if let cached { result = cached }
                else {
                    _ = try M0ImageComposer.makePlan(assets: sources, limits: self.limits, retainingExtraBytes: extra)
                    result = try await self.compose(sources, compositionLimits)
                }
                self.workerImageBytes = (try? Self.ownerBytes(sources: sources, completed: result,
                    previewBytes: result.plan.previewReserveBytes)) ?? Int.max
                guard self.isCurrent(session: session, token: token), !Task.isCancelled else { return }
                let checkedExtra = max(extra, try self.additionalRetainedImageBytes())
                let checkedPlan = try M0ImageComposer.makePlan(assets: sources, limits: self.limits, retainingExtraBytes: checkedExtra)
                _ = try M0ImageComposer.validateEncodedBytes(plan: checkedPlan, pngByteCount: result.pngData.count, isSingleImage: sources.count == 1, limits: self.limits)
                self.completed = result
                securityTrace.record(.resultAdopted, mode: .collection, phase: .encoding)
                if !write {
                    self.phase = .ready; self.statusText = ""
                    return
                }
                // Last fence, no await before synchronous write.
                guard self.isCurrent(session: session, token: token) else { return }
                self.phase = .writing
                let outcome = self.clipboard.writePNG(result.pngData, expectedChangeCount: expectedCount,
                                                      securityTrace: securityTrace, mode: .collection)
                securityTrace.record(.clipboardOutcome, mode: .collection, phase: .writing,
                                     outcome: outcome.writeAccepted ? .accepted : .rejected)
                if outcome.writeAccepted {
                    self.copiedContentRevision = content
                    self.completed = nil
                    self.phase = .ready
                    self.statusText = ""
                    self.interface.hideCollection()
                    if self.onCaptureResult == nil {
                        self.interface.showFeedback("コピーしました。貼りたい所で、⌘と Vを同時に押してください。集めた画像は続けて編集できます")
                    }
                    // 続けてコメントを書く場合は、元のアプリへ戻さず編集画面へ進む。
                    if annotate { self.onAnnotateRequest?(content) }
                    else if self.interface.isOneClipActive { self.interface.returnToCollectionOrigin() }
                } else {
                    let conflict = outcome.code == .conflictBeforePrepare || outcome.code == .conflictAfterPrepare
                    let reason = conflict ? "ほかのコピーと重なりました。" : "コピーできませんでした。"
                    let boundary = outcome.prepared
                        ? "コピーの準備が進んでいたため、以前コピーした内容は残っていないかもしれません。"
                        : "コピーを始める前にやめました。"
                    self.fail(reason + boundary + "集めた画像は残っています。もう一度コピーしてください")
                }
                self.onCaptureResult?(result.pngData, outcome.writeAccepted, content)
            } catch {
                guard self.isCurrent(session: session, token: token), !Task.isCancelled else { return }
                self.fail(self.errorMessage(error, fallback: "完成画像を作れませんでした。集めた画像は残っています。もう一度コピーしてください"))
            }
        }
    }

    func cancelOperation() {
        guard isActive, !isStopping else { return }
        if phase == .onboarding { discard(); return }
        guard [.selecting, .capturing, .encoding, .permission].contains(phase) else { return }
        guard environmentAvailable() else { return }
        guard permissionCheck(), protectedDataCheck() else {
            invalidate(message: "画面収録の許可かMacの状態が変わりました。")
            return
        }
        if !hasAdoptedSource && assets.isEmpty && worker == nil { discard(); return }
        revision = UUID(); selectionDisplay = nil; replacementIndex = nil
        worker?.cancel(); _ = interface.hideCollectionSelection(); interface.hideCollectionPermission()
        phase = worker == nil ? .ready : .cancelling
        statusText = worker == nil ? "やめました。集めた画像は残っています" + firstLossWarningSuffix()
            : "やめています。少し待ってください。集めた画像\(assets.count)枚は残っています"
        interface.showCollection(activate: interface.isOneClipActive)
    }

    /// 最初の1枚を集めたときだけ、「スリープなどで消える」ことを状態文に添える。
    /// 集めた画像は安全のためメモリにしか置かず、保持せずに先に知らせる方針（docs/ROADMAP.md D06）。
    private func firstLossWarningSuffix() -> String {
        guard hasRetainedImages, !preferences.hasSeenCollectionLossWarning else { return "" }
        preferences.hasSeenCollectionLossWarning = true
        return "。スリープ・ロック・ユーザー切替・画面構成の変更で素材は消えます。"
    }

    func discard() {
        guard canEndSession else { return }
        if worker != nil { securityTrace.record(.cancellationRequested, mode: .collection) }
        worker?.cancel(); releaseSession()
        securityTrace.record(.operationInvalidated, mode: .collection)
        interface.hideCollection(); interface.dismissCollectionUI()
        statusText = "集めてコピーを終えました。クリップボードは変更していません"
        if interface.isOneClipActive { interface.returnToCollectionOrigin() }
    }

    func invalidate(message: String) {
        let oldPhase = CaptureSecurityTrace.Phase(rawValue: phase.rawValue) ?? .none
        let count = assets.count
        let hadCandidate = pendingReplacement != nil
        if count > 0 {
            let copyState = copiedContentRevision == nil ? "集めた画像はコピーできていませんでした。"
                : (isCopiedCurrent ? "集めた内容は、すでにコピーできています。" : "コピー後に変えた分は、コピーできていません。")
            invalidationNotice = "集めた画像\(count)枚が消えました。\(message)必要なら、もう一度集めてください。\(copyState)"
                + (hadCandidate ? "撮り直した画像も消えました。" : "")
        }
        if worker != nil { securityTrace.record(.cancellationRequested, mode: .collection) }
        worker?.cancel(); releaseSession()
        securityTrace.record(.operationInvalidated, mode: .collection, phase: oldPhase)
        interface.hideCollection(); interface.dismissCollectionUI()
        statusText = invalidationNotice ?? message
    }

    func environmentDidChange(_ event: CaptureEnvironmentEvent) {
        invalidate(message: event == .displayChanged ? "ディスプレイの接続や設定が変わりました。" : event.lossReason + "です。")
    }

    func prepareToQuit() {
        guard phase != .writing else { return }
        guard environmentAvailable() else { return }
        if hasRetainedImages && (!permissionCheck() || !protectedDataCheck()) {
            invalidate(message: CaptureEnvironmentEvent.unspecifiedLossReason + "です。"); return
        }
        revision = UUID(); worker?.cancel(); selectionDisplay = nil; replacementIndex = nil
        _ = interface.hideCollectionSelection(); interface.hideCollectionGuide(); interface.hideCollectionPermission()
        phase = worker == nil ? (pendingReplacement != nil ? .reviewingReplacement : (isActive ? .ready : .idle)) : .cancelling
    }
    func stop() { isStopping = true; invalidate(message: "OneClipを終了しました。") }
    func waitForWorker() async { await worker?.value }

    private func releaseSession() {
        for asset in assets { trackRetiringImage(asset.image) }
        if let candidate = pendingReplacement?.candidate.image { trackRetiringImage(candidate) }
        sessionID = nil; revision = UUID(); assets.removeAll(); assetIDs.removeAll(); completed = nil; hasAdoptedSource = false
        pendingReplacement = nil; contentRevision = UUID(); copiedContentRevision = nil
        previewExpanded = false; previewActualPixels = false
        replacementShowsCandidate = true; replacementActualPixels = false
        selectionDisplay = nil; replacementIndex = nil
        #if DEBUG
        selectedPractice = nil
        #endif
        phase = worker == nil ? .idle : .cancelling
    }
    private func finishWorker(_ identifier: UUID) {
        workerImageBytes = 0
        worker = nil; isWorking = false
        if phase == .cancelling {
            phase = isActive ? .ready : .idle
            if isActive { statusText = "やめました。集めた画像\(assets.count)枚は残っています" + firstLossWarningSuffix() }
        }
    }
    private func isCurrent(session: UUID?, token: UUID) -> Bool {
        guard session != nil, sessionID == session, revision == token, !isStopping else { return false }
        guard environmentAvailable() else { return false }
        guard protectedDataCheck(), permissionCheck() else {
            invalidate(message: "画面収録の許可かMacの状態が変わりました。")
            return false
        }
        return sessionID == session && revision == token
    }
    private func environmentAvailable(start: Bool = false) -> Bool {
        let available = start ? interface.prepareCaptureEnvironment() : interface.validateCaptureEnvironment()
        if !available { invalidate(message: interface.captureEnvironmentStatus) }
        return available
    }
    private func fail(_ message: String) {
        _ = interface.hideCollectionSelection(); selectionDisplay = nil; replacementIndex = nil
        phase = .ready; statusText = message + firstLossWarningSuffix()
        interface.showCollection(activate: interface.isOneClipActive)
    }
    private func errorMessage(_ error: any Error, fallback: String) -> String {
        if error as? ScreenshotError == .settingsUnavailable { return "設定が変わったため撮影をやめました。元の画像は残っています。もう一度範囲を選んでください" }
        if let error = error as? M0ImageError { return (error.errorDescription ?? fallback) + " 範囲を小さくするか、いらない画像を削除してください。" }
        if let error = error as? ScreenshotError, error == .imageLimitExceeded { return "画像が大きすぎて追加できません。元の画像は残っています。範囲を小さくして、もう一度選んでください" }
        return fallback
    }
}
