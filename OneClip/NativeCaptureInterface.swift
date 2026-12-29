import AppKit
import SwiftUI

enum CaptureUIOwner: Equatable { case single, collection, recording }

@MainActor
private final class CaptureReturnOrigin {
    var application: NSRunningApplication?
    weak var settingsWindow: NSWindow?
    var usesSettings = false
}

@MainActor
final class NativeCaptureInterface: NSObject, SingleCaptureInterface, NSWindowDelegate, CollectionCaptureInterface {
    static let shared = NativeCaptureInterface()

    /// Result ownership participates in the same synchronous invalidation route as capture.
    /// Only production uses the shared result controller; test instances default to no services.
    struct ResultServices {
        let blocksCapture: @MainActor () -> Bool
        let invalidate: @MainActor (CaptureEnvironmentEvent) -> Void
        let dismissPreview: @MainActor () -> Void

        static var live: ResultServices {
            ResultServices(blocksCapture: {
                CaptureResultController.shared.isSaving
            }, invalidate: { CaptureResultController.shared.environmentDidChange($0) },
               dismissPreview: { CaptureResultController.shared.dismissPreview() })
        }
        static var isolated: ResultServices {
            ResultServices(blocksCapture: { false }, invalidate: { _ in }, dismissPreview: {})
        }
    }
    /// Annotation is a separate image owner; diagnostics never resolve its live singleton.
    struct AnnotationServices {
        let blocksCapture: @MainActor () -> Bool
        let invalidate: @MainActor (CaptureEnvironmentEvent) -> Void
        /// 編集中で受け付けられない操作の理由を示し、編集画面を前面へ戻す。
        var explainBlocked: @MainActor (String) -> Void = { _ in }
        var releaseFinished: @MainActor () -> Void = {}
        static var live: AnnotationServices {
            AnnotationServices(blocksCapture: { CaptureAnnotationController.shared.blocksCapture },
                invalidate: { CaptureAnnotationController.shared.environmentDidChange($0) },
                explainBlocked: {
                    CaptureAnnotationController.shared.show()
                    NativeCaptureInterface.shared.showFeedback($0)
                }, releaseFinished: { CaptureAnnotationController.shared.releaseFinishedDocument() })
        }
        static var isolated: AnnotationServices {
            AnnotationServices(blocksCapture: { false }, invalidate: { _ in })
        }
    }

    weak var coordinator: SingleCaptureCoordinator?
    weak var collectionCoordinator: CollectionCaptureCoordinator?
    var collectionExpanded = false {
        didSet {
            if oldValue != collectionExpanded {
                if usesLiveApplicationServices { ProductHotKeyController.shared.discardQueuedPresses() }
                collectionCoordinator?.objectWillChange.send()
            }
        }
    }
    var collectionConfirmationPending = false {
        didSet {
            if oldValue != collectionConfirmationPending {
                if usesLiveApplicationServices { ProductHotKeyController.shared.discardQueuedPresses() }
                collectionCoordinator?.objectWillChange.send()
            }
        }
    }
    var collectionPresentationBlocksEntry: Bool { collectionExpanded || collectionConfirmationPending }
    var isOneClipActive: Bool { NSApp.isActive }
    var settingsBlockCapture: (@MainActor () -> Bool)?
    var updateBlocksCapture: (@MainActor () -> Bool)?
    /// 録画の選択・カウントダウン・録画・確定の間は、単発・まとめ撮り・注釈を始めない。
    var recordingBlocksCapture: (@MainActor () -> Bool)?
    var recordingEnvironmentDidChange: (@MainActor (CaptureEnvironmentEvent) -> Void)?
    var hasDiscardConfirmation: Bool { discardWindow != nil || !discardHandlers.isEmpty || endAllWindow != nil }
    var collectionCopyBlocked: Bool {
        recordingBlocksCapture?() == true || updateBlocksCapture?() == true || annotationServices.blocksCapture() || resultServices.blocksCapture() || settingsBlockCapture?() == true || collectionConfirmationPending || captureGuideWindow?.isVisible == true
            || usageGuideWindow?.isVisible == true || onboardingWindow?.isVisible == true || hasDiscardConfirmation
    }
    var captureEntryBlocked: Bool {
        recordingBlocksCapture?() == true || updateBlocksCapture?() == true || annotationServices.blocksCapture() || resultServices.blocksCapture() || settingsBlockCapture?() == true || collectionPresentationBlocksEntry || captureGuideWindow?.isVisible == true
            || usageGuideWindow?.isVisible == true || onboardingWindow?.isVisible == true || hasDiscardConfirmation
    }
    var captureBlockedExplanation: String {
        if resultServices.blocksCapture() {
            return "画像を保存しています。終わってから、もう一度お試しください"
        }
        return "今開いている画面や処理が終わってから、もう一度お試しください"
    }
    func explainAnnotationBlock(_ message: String) {
        guard annotationServices.blocksCapture() else { return }
        annotationServices.explainBlocked(message)
    }
    func releaseFinishedAnnotation() { annotationServices.releaseFinished() }
    func focusCapturePrompt() { focusCapturePrompt(owner: .single) }
    func focusCapturePrompt(owner: CaptureUIOwner) {
        let window = permissionOwner == owner ? permissionWindow
            : (captureGuideOwner == owner ? captureGuideWindow : nil)
        guard let window else { return }
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    var selectionWindow: SelectionWindow?
    var selectionOwner: CaptureUIOwner?
    var selectionSettingsFrame: CGRect?
    var selectionSettingsScope: SettingsCaptureScope?
    var captureGuideWindow: NSWindow?
    var captureGuideOwner: CaptureUIOwner?
    var captureGuideCancelled: (@MainActor () -> Void)?
    var usageGuideWindow: NSWindow?
    weak var usageReturnWindow: NSWindow?
    var onboardingWindow: NSWindow?
    weak var onboardingReturnWindow: NSWindow?
    var permissionOwner: CaptureUIOwner?
    /// 録画の許可画面が表示する状態の持ち主（製品では RecordingCoordinator.shared）。
    weak var recordingCoordinator: RecordingCoordinator?
    var permissionWindow: NSWindow?
    var permissionFrameBeforePrompt: NSRect?
    var problemWindow: NSWindow?
    var discardWindow: NSWindow?
    var endAllWindow: NSWindow?
    var endAllCompletion: (@MainActor (Bool) -> Void)?
    var feedbackWindow: NSPanel?
    var feedbackRevision = 0
    private var lastExternalApplication: NSRunningApplication?
    private let singleOrigin = CaptureReturnOrigin()
    private let collectionOrigin = CaptureReturnOrigin()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var environmentRouter: CaptureEnvironmentRouter!
    private let usesLiveApplicationServices: Bool
    let resultServices: ResultServices
    private let annotationServices: AnnotationServices
    let securityTrace: CaptureSecurityTrace
    var captureEnvironmentStatus: String { environmentRouter.statusText }
    #if DEBUG
    var captureSessionDiagnostics: String {
        environmentRouter.diagnosticText
    }
    #endif
    func prepareCaptureEnvironment() -> Bool {
        environmentRouter.prepare()
    }
    func validateCaptureEnvironment() -> Bool {
        environmentRouter.validate()
    }
    func stopEnvironmentMonitoring() {
        environmentRouter.stop()
    }
    var discardHandlers: [@MainActor (Bool) -> Void] = []
    #if DEBUG
    var welcomeWindow: NSWindow?
    var practiceWindow: NSWindow?
    var practiceGeneration: UInt64 = 0
    #endif

    override init() {
        usesLiveApplicationServices = true
        resultServices = .live
        annotationServices = .live
        securityTrace = .disabled
        super.init()
        installEnvironment(sources: .live, sessionBackend: .live, consoleBackend: .live)
        environmentRouter.start()
        rememberExternalApplication()
        let workspace = NSWorkspace.shared.notificationCenter
        let activation = workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                               object: nil, queue: .main) { [weak self] notification in
            let processID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                guard let self, let processID, processID != ProcessInfo.processInfo.processIdentifier,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
                      let application = NSRunningApplication(processIdentifier: processID) else { return }
                let isPermissionSettingsVisit = self.permissionOwner != nil
                    && application.bundleIdentifier == "com.apple.systempreferences"
                if !isPermissionSettingsVisit { self.lastExternalApplication = application }
                // A permission-settings visit must not replace either operation's return target.
                if self.coordinator?.phase == .selecting { self.coordinator?.cancel() }
                if self.collectionCoordinator?.phase == .selecting { self.collectionCoordinator?.cancelOperation() }
            }
        }
        observers.append((workspace, activation))
    }

    /// Explicit test dependencies. This initializer never reads foreground application state,
    /// starts global hotkey services or installs the application-activation observer.
    init(environmentSources: CaptureEnvironmentRouter.NotificationSources,
         sessionBackend: CaptureSessionMonitor.Backend,
         consoleBackend: CaptureConsoleUserMonitor.Backend,
         securityTrace: CaptureSecurityTrace = .disabled, startMonitoring: Bool = true,
         resultServices: ResultServices = .isolated, annotationServices: AnnotationServices = .isolated) {
        usesLiveApplicationServices = false
        self.resultServices = resultServices
        self.annotationServices = annotationServices
        self.securityTrace = securityTrace
        super.init()
        installEnvironment(sources: environmentSources, sessionBackend: sessionBackend, consoleBackend: consoleBackend)
        if startMonitoring { environmentRouter.start() }
    }

    private func installEnvironment(sources: CaptureEnvironmentRouter.NotificationSources,
                                    sessionBackend: CaptureSessionMonitor.Backend,
                                    consoleBackend: CaptureConsoleUserMonitor.Backend) {
        environmentRouter = CaptureEnvironmentRouter(sources: sources, sessionBackend: sessionBackend,
            consoleBackend: consoleBackend, securityTrace: securityTrace) { [weak self] event in
                self?.invalidateEnvironmentConsumers(event)
            }
    }

    func protectedDataWillBecomeUnavailable() {
        environmentDidChange(.protectedDataUnavailable)
    }

    func environmentDidChange(_ event: CaptureEnvironmentEvent) {
        environmentRouter.receive(event)
    }

    private func invalidateEnvironmentConsumers(_ event: CaptureEnvironmentEvent) {
        // The router has already recorded the source event. Clear editor/result ownership
        // before either capture owner can adopt a queued image. Delivery codes prove routing,
        // not that a disabled/isolated consumer had an image or a real window.
        securityTrace.record(.annotationInvalidationDelivered)
        annotationServices.invalidate(event)
        securityTrace.record(.resultInvalidationDelivered)
        resultServices.invalidate(event)
        coordinator?.environmentDidChange(event)
        collectionCoordinator?.environmentDidChange(event)
        recordingEnvironmentDidChange?(event)
    }

    func showCollection(activate: Bool) {
        resultServices.dismissPreview()
        guard let collectionCoordinator else { return }
        collectionCoordinator.objectWillChange.send()
        CollectionPanelController.shared.show(coordinator: collectionCoordinator, interface: self, activate: activate)
    }
    func hideCollection() { CollectionPanelController.shared.hide() }

    func rememberExternalApplication() {
        guard usesLiveApplicationServices else { return }
        rememberOrigin(singleOrigin)
    }

    var isStillAtCollectionOrigin: Bool {
        if NSApp.isActive { return true }
        guard usesLiveApplicationServices, let origin = collectionOrigin.application else { return false }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == origin.processIdentifier
    }

    func rememberCollectionOrigin() {
        guard usesLiveApplicationServices else { return }
        rememberOrigin(collectionOrigin)
    }

    private func rememberOrigin(_ origin: CaptureReturnOrigin) {
        if let app = NSWorkspace.shared.frontmostApplication,
           app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            lastExternalApplication = app
            origin.application = app
            origin.usesSettings = false
            origin.settingsWindow = nil
        } else if NSApp.isActive, let window = CaptureSettingsController.shared.captureWindow, window.isKeyWindow {
            origin.usesSettings = true
            origin.settingsWindow = window
        } else {
            // This method marks a new, explicit operation. A panel button can follow work in a
            // different external app, so use the latest target rather than an earlier operation's.
            origin.application = lastExternalApplication
            origin.usesSettings = false
            origin.settingsWindow = nil
        }
    }

    func rememberSettingsWindow(_ window: NSWindow?) {
        guard NSApp.isActive, let window, window.isVisible, window.isKeyWindow else { return }
        singleOrigin.usesSettings = true
        singleOrigin.settingsWindow = window
    }

    func returnToExternalApplication() {
        returnToOrigin(singleOrigin)
    }

    func returnToCollectionOrigin() {
        returnToOrigin(collectionOrigin)
    }

    /// コメントを付け終えたら、直前まで使っていたアプリへ戻す。OneClipが前面でなければ何もしない。
    func returnToLatestExternalApplication() {
        guard usesLiveApplicationServices, NSApp.isActive,
              let app = lastExternalApplication, !app.isTerminated else { return }
        _ = app.activate(options: [])
    }

    private func returnToOrigin(_ origin: CaptureReturnOrigin) {
        guard NSApp.isActive else { return }
        if origin.usesSettings {
            // A closed settings window is never reopened, nor replaced by an old external target.
            if let window = origin.settingsWindow, CaptureSettingsController.shared.captureWindow === window {
                window.makeKeyAndOrderFront(nil)
            }
            return
        }
        guard let app = origin.application, !app.isTerminated else { return }
        _ = app.activate(options: [])
    }

    func notifyEntryGateChanged() {
        ProductHotKeyController.shared.discardQueuedPresses()
        coordinator?.objectWillChange.send()
        collectionCoordinator?.objectWillChange.send()
    }

    func dismissAll() {
        _ = hideSelection()
        hideCaptureGuide()
        if let sheet = discardWindow { problemWindow?.endSheet(sheet, returnCode: .cancel) }
        hidePermission()
        hideProblem()
        feedbackRevision &+= 1
        feedbackWindow?.orderOut(nil)
    }

    func dismissCollectionUI() {
        hideCollection()
        _ = hideCollectionSelection()
        hideCollectionGuide()
        hideCollectionPermission()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === problemWindow, coordinator?.hasRetainedImage == true { closeProblem(); return false }
        return true
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === endAllWindow {
            answerEndAll(false)
        } else if window === onboardingWindow {
            CapturePreferences.shared.recordOnboardingFinished()
            if NSApp.isActive, let returnWindow = onboardingReturnWindow, returnWindow.isVisible {
                returnWindow.makeKeyAndOrderFront(nil)
            }
            onboardingReturnWindow = nil
            notifyEntryGateChanged()
        } else if window === usageGuideWindow {
            closeUsageGuide()
        } else if window === captureGuideWindow {
            let cancelled = captureGuideCancelled
            captureGuideCancelled = nil
            captureGuideOwner = nil
            cancelled?()
        } else if window === permissionWindow {
            restorePermissionFrame()
            let owner = permissionOwner
            permissionOwner = nil
            CapturePreferences.shared.pendingPermissionSetup = nil
            if owner == .collection { collectionCoordinator?.cancelOperation() }
            else if owner == .single { coordinator?.cancel() }
            else if owner == .recording { recordingCoordinator?.cancel() }
        } else if window === problemWindow {
            coordinator?.cancel()
        }
        #if DEBUG
        if window === practiceWindow { practiceDidChange() }
        #endif
    }

    #if DEBUG
    func windowDidMove(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === practiceWindow { practiceDidChange() }
    }
    func windowDidResize(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === practiceWindow { practiceDidChange() }
    }
    #endif
}
