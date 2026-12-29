import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
private final class AnnotationImageBorrow {
    weak var image: CGImage?
    init(_ image: CGImage) { self.image = image }
}

/// Return の SwiftUI ショートカットで Shift が無視される場合も連続入力を区別する。
@MainActor
private final class AnnotationEditorWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if (event.keyCode == 36 || event.keyCode == 76), modifiers == [.command, .shift],
           let editor = delegate as? CaptureAnnotationController,
           editor.isOpen, !editor.isWorking, editor.editingOnCanvas || editor.hasDraftChanges {
            if !event.isARepeat && editor.commentPreview.error == nil {
                editor.applyComment(addAnother: true)
            }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class CaptureAnnotationController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = CaptureAnnotationController()
    @Published private(set) var image: M0ImageAsset?
    @Published private(set) var annotations: [CaptureAnnotation] = []
    @Published var tool: CaptureAnnotation.Kind? = nil
    @Published var selectedColor: AnnotationColor = .main
    @Published private(set) var customColor: AnnotationRGB
    @Published private(set) var selectedID: UUID?
    @Published var commentDraft = ""
    @Published private(set) var commentFocusRequest = 0
    @Published private(set) var editingOnCanvas = false
    private var draftID = UUID()
    @Published private(set) var pendingCommentPoint: CGPoint?
    @Published private(set) var isWorking = false
    @Published private(set) var isOpen = false
    @Published private(set) var statusText = ""
    /// 失効で編集内容を破棄した案内。次に画像を開くか、利用者が閉じるまで残す。
    @Published private(set) var lossNotice: String?
    /// キー操作で配置・選択した後、矢印キーやDeleteを画像へ届けるための要求番号。
    @Published private(set) var canvasFocusRequest = 0
    /// 適用済みのトリミング範囲（原画像の左上原点・0...1）。nilは切り抜きなし。
    @Published private(set) var crop: CGRect?
    /// トリミング範囲を調整している間だけtrue。適用するまで保存・コピーには反映しない。
    @Published private(set) var isCropping = false
    @Published private(set) var cropDraft = CGRect(x: 0, y: 0, width: 1, height: 1)

    var canOpen: @MainActor () -> Bool = { true }
    var interactionBlocked: @MainActor () -> Bool = { false }
    var externalRetainedBytes: @MainActor () throws -> Int = { 0 }
    var blocksCapture: Bool { (isOpen && !isFinished) || isWorking }
    /// 保存とコピーを終えて画面を隠した編集内容。次の撮影までは、開き直して続きから直せる。
    var isFinished: Bool { isOpen && finishedURL != nil && !isDirty }
    private var finishedURL: URL?
    /// 保存とコピーを終えた後に、直前まで使っていたアプリへ戻す。
    var returnToWork: @MainActor () -> Void = {}
    let securityTrace: CaptureSecurityTrace
    private let limits: M0ImageLimits
    private let loader: @Sendable (URL, M0ImageLimits, Int) throws -> M0ImageAsset
    private let renderer: @Sendable (M0ImageAsset, [CaptureAnnotation], M0ImageLimits, Int) throws -> M0CompositionResult
    private let usesDefaultRenderer: Bool
    private var workerImageBytes = 0
    private var retiredImages: [AnnotationImageBorrow] = []
    private var retiredImageBytes: Int {
        (try? CaptureRetainedImageBudget.images(retiredImages.compactMap(\.image))) ?? Int.max
    }
    var retainedImageBytes: Int {
        do {
            let current = try image.map { try Self.ownerBytes($0) } ?? 0
            return try CaptureRetainedImageBudget.sum(retiredImageBytes, max(current, workerImageBytes))
        } catch { return Int.max }
    }
    var selectedAnnotation: CaptureAnnotation? { annotations.first { $0.id == selectedID } }
    var hasDraftChanges: Bool {
        if pendingCommentPoint != nil { return !commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return selectedAnnotation?.kind == .comment && commentDraft != selectedAnnotation?.text
    }
    var canUndo: Bool { !isWorking && !isCropping && !hasDraftChanges && !undoStack.isEmpty }
    var canRedo: Bool { !isWorking && !isCropping && !hasDraftChanges && !redoStack.isEmpty }
    var canExport: Bool {
        isOpen && image != nil && !isWorking && !isCropping
            && !results.isSaving && !results.hasPendingSave
    }
    var editorMessage: String {
        if !isWorking && results.isSaving { return "画像を保存しています…" }
        if !isWorking && results.hasPendingSave { return "未保存の画像があります。メニューから保存を再試行できます。" }
        return statusText.isEmpty ? "原本を残し、別のPNGに保存します。" : statusText
    }
    var isDirty: Bool { annotations != savedAnnotations || crop != savedCrop || hasDraftChanges }

    /// 保存・コピーされる画像の大きさ（画素）。トリミング適用後はその大きさ。
    var outputPixelSize: CGSize? {
        guard let image else { return nil }
        let width = image.image.width, height = image.image.height
        guard let crop else { return CGSize(width: width, height: height) }
        return CaptureAnnotationRenderer.pixelCropRect(crop, width: width, height: height).size
    }
    /// 調整中の範囲を適用した場合の大きさ（画素）。
    var cropDraftPixelSize: CGSize? {
        guard let image else { return nil }
        return CaptureAnnotationRenderer.pixelCropRect(cropDraft, width: image.image.width, height: image.image.height).size
    }

    private let results: CaptureResultController
    private let colorPreference: AnnotationColorPreference
    private let clipboard: any CaptureClipboardWriting
    private let environmentCheck: @MainActor () -> Bool
    private let showsWindow: Bool
    private var window: NSWindow?
    private var worker: Task<Void, Never>?
    private var operationID = UUID()
    private var contentID = UUID()
    /// 元に戻す履歴の1件。注釈とトリミング範囲を一緒に戻す。
    private struct EditState { var annotations: [CaptureAnnotation]; var crop: CGRect? }
    private var undoStack: [EditState] = []
    private var redoStack: [EditState] = []
    private var savedAnnotations: [CaptureAnnotation] = []
    private var savedCrop: CGRect?
    private var moveStart: [CaptureAnnotation]?
    private var resultSubscription: AnyCancellable?

    init(results: CaptureResultController = .shared,
         clipboard: any CaptureClipboardWriting = GeneralCaptureClipboard(),
         showsWindow: Bool = true,
         environmentCheck: @escaping @MainActor () -> Bool = { NativeCaptureInterface.shared.validateCaptureEnvironment() },
         securityTrace: CaptureSecurityTrace = .disabled, limits: M0ImageLimits = .init(),
         colorPreference: AnnotationColorPreference = AnnotationColorPreference(),
         loader: (@Sendable (URL, M0ImageLimits, Int) throws -> M0ImageAsset)? = nil,
         renderer: (@Sendable (M0ImageAsset, [CaptureAnnotation], M0ImageLimits, Int) throws -> M0CompositionResult)? = nil) {
        self.results = results
        self.colorPreference = colorPreference
        self.customColor = colorPreference.customColor
        self.clipboard = clipboard
        self.showsWindow = showsWindow
        self.environmentCheck = environmentCheck
        self.securityTrace = securityTrace
        self.limits = limits
        self.usesDefaultRenderer = (renderer == nil)
        self.loader = loader ?? { try CaptureAnnotationRenderer.load(from: $0, limits: $1, retainingExtraBytes: $2) }
        self.renderer = renderer ?? { try CaptureAnnotationRenderer.render(image: $0.image, annotations: $1, limits: $2, retainingExtraBytes: $3) }
        super.init()
        resultSubscription = results.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
    }

    func show() {
        guard isOpen, !interactionBlocked() else { return }
        guard environmentCheck() else { environmentDidChange(); return }
        finishedURL = nil
        showWindow()
    }

    func releaseFinishedDocument() {
        if isFinished, !isWorking { invalidate() }
    }

    @discardableResult func open(_ url: URL) -> Bool {
        guard !interactionBlocked() else {
            statusText = "アップデートが終わるまでお待ちください。"
            return false
        }
        if isOpen {
            guard environmentCheck() else { environmentDidChange(); return false }
            // Never close a document that is still loading or exporting just to refuse the new one.
            guard !isWorking else { statusText = "処理が終わるまでお待ちください。"; return false }
            // 終えた文書とは別の画像なら、終えた方を手放して開く。
            let replacesFinished = isFinished && finishedURL != url
            // 開いている文書へ戻る。焼き込み済みPNGから開き直すと再編集と履歴を失う。
            if image != nil, !replacesFinished { finishedURL = nil; showWindow(); return true }
            // 読込みに失敗した空の画面だけは作り直す。
            invalidate()
        }
        guard !isWorking, !results.isSaving, !results.hasPendingSave, canOpen(), environmentCheck() else {
            statusText = "撮影中または未解決の画像があります。先に処理を終えてください。"
            return false
        }
        lossNotice = nil
        operationID = UUID()
        contentID = UUID()
        let identifier = operationID
        let extra: Int
        do {
            extra = try additionalRetainedBytes()
            guard limits.maximumImageBytes > 0, extra < limits.maximumImageBytes else { throw M0ImageError.memoryLimit }
            // The PNG's dimensions/stride are not known before the safe metadata read. Reserve
            // the available finite capacity; the loader checks each allocation against it.
            workerImageBytes = limits.maximumImageBytes - extra
        } catch {
            statusText = "メモリが足りず、画像を開けませんでした。ほかの処理が終わってから、もう一度開いてください。"
            return false
        }
        let loadingOperation = loader
        let workerLimits = limits
        let trace = securityTrace
        trace.record(.annotationOpened, mode: .annotation, phase: .capturing)
        isOpen = true
        isWorking = true
        statusText = "画像を開いています…"
        showWindow()
        worker = Task { [weak self] in
            guard let self else { return }
            trace.record(.workerStarted, mode: .annotation, phase: .capturing)
            defer { self.finishWorker(phase: .capturing) }
            do {
                guard self.isCurrent(identifier) else { return }
                let loading = Task.detached(priority: .userInitiated) {
                    do {
                        try Task.checkCancellation()
                        let asset = try loadingOperation(url, workerLimits, extra)
                        try Task.checkCancellation()
                        trace.record(.annotationLoaded, mode: .annotation, phase: .capturing, outcome: .success)
                        return asset
                    } catch {
                        trace.record(.annotationLoaded, mode: .annotation, phase: .capturing, outcome: .failure)
                        throw error
                    }
                }
                let asset = try await withTaskCancellationHandler(operation: { try await loading.value }, onCancel: { loading.cancel() })
                self.workerImageBytes = (try? Self.ownerBytes(asset)) ?? Int.max
                guard self.isCurrent(identifier) else { return }
                _ = try CaptureAnnotationRenderer.makePlan(image: asset.image, annotations: [], limits: self.limits,
                    retainingExtraBytes: self.additionalRetainedBytes())
                self.image = asset
                trace.record(.annotationResultAdopted, mode: .annotation, phase: .capturing)
                self.statusText = ""
            } catch {
                guard self.operationID == identifier, self.isOpen else { return }
                self.statusText = "画像を開けませんでした。" + Self.failureText(error)
            }
        }
        return true
    }

    enum CommentPosition: Int, CaseIterable {
        case topLeft, top, topRight, left, center, right, bottomLeft, bottom, bottomRight

        var title: String {
            switch self {
            case .topLeft: "左上"
            case .top: "上中央"
            case .topRight: "右上"
            case .left: "左中央"
            case .center: "中央"
            case .right: "右中央"
            case .bottomLeft: "左下"
            case .bottom: "下中央"
            case .bottomRight: "右下"
            }
        }

        func point(in area: CGRect) -> CGPoint {
            let index = rawValue
            return CGPoint(x: area.minX + area.width * (CGFloat(index % 3) + 0.5) / 3,
                           y: area.minY + area.height * (CGFloat(index / 3) + 0.5) / 3)
        }
    }

    private var commentArea: CGRect { crop ?? CGRect(x: 0, y: 0, width: 1, height: 1) }

    var commentPosition: CommentPosition? {
        guard let point = pendingCommentPoint else { return nil }
        return CommentPosition.allCases.first {
            let target = $0.point(in: commentArea)
            return abs(target.x - point.x) < 1e-9 && abs(target.y - point.y) < 1e-9
        }
    }

    var commentPositionName: String {
        guard let point = pendingCommentPoint else { return "" }
        if let position = commentPosition { return position.title }
        let area = commentArea
        guard (area.minX...area.maxX).contains(point.x), (area.minY...area.maxY).contains(point.y)
        else { return "切り抜き範囲外" }
        let column = Int((point.x - area.minX) / area.width * 3)
        let row = Int((point.y - area.minY) / area.height * 3)
        let near = CommentPosition(rawValue: min(row, 2) * 3 + min(column, 2)) ?? .center
        return near.title + "付近"
    }

    func placeComment(at position: CommentPosition) {
        guard tool == .comment else { return }
        let point = position.point(in: commentArea)
        gesture(from: point, to: point)
    }

    func gesture(from start: CGPoint, to end: CGPoint) {
        guard editable(), let tool else { return }
        // 位置の再指定では本文を確定しない。同一点でも入力欄に戻す。
        if tool == .comment, !isAutoPlacing, pendingCommentPoint != nil {
            guard !hasMarkedComposition else { return }
            autoPlacement = nil
            pendingCommentPoint = clamped(start)
            commentFocusRequest += 1
            statusText = ""
            return
        }
        // 自分で位置を指定した時は、中央に自動で置いた未編集のものを置き換える。
        if !isAutoPlacing { discardUntouchedPlacement() }
        guard finishDraft() else { return }
        if tool == .comment {
            selectedID = nil
            draftID = UUID()
            pendingCommentPoint = clamped(start)
            commentFocusRequest += 1
            commentDraft = ""
            statusText = ""
            return
        }
        if tool == .rectangle {
            guard abs(start.x - end.x) + abs(start.y - end.y) > 0.005 else {
                statusText = "画像の上をドラッグして四角で囲んでください。"; return
            }
            var note = CaptureAnnotation(kind: .rectangle, start: clamped(start), end: clamped(end), color: selectedColor)
            do {
                note = try canonicalized(note)
                try commit(annotations + [note])
                selectID(note.id)
                self.tool = nil
            } catch { statusText = Self.failureText(error) }
            return
        }
        let number = (annotations.filter { $0.kind == .number }.map(\.number).max() ?? 0) + 1
        var note = CaptureAnnotation(kind: tool, start: clamped(start), end: clamped(end), number: number, color: selectedColor)
        do {
            note = try canonicalized(note)
            try commit(annotations + [note])
            selectID(note.id)
        } catch { statusText = Self.failureText(error) }
    }

    // AXPress の応答中に本文欄やウインドウを切り替えると、操作済みでも AXError.failure が返る。
    func performAfterAXPress(_ action: @escaping @MainActor () -> Void) {
        let id = operationID
        DispatchQueue.main.async { [weak self] in
            guard let self, self.operationID == id, self.isOpen, self.window?.isVisible == true,
                  !self.isWorking, !self.interactionBlocked() else { return }
            action()
        }
    }

    /// 作成ツールへ切り替える時は選択を解き、続く色の指定が直前の注釈へ及ばないようにする。
    /// コメント・四角囲み・番号は、選んだ時点で画像の中央へ置く。置いたまま触らずに別のモードへ移ると、その注釈は消す。
    func selectTool(_ kind: CaptureAnnotation.Kind?) {
        guard editable() else { return }
        guard !hasMarkedComposition else {
            statusText = "日本語の変換を確定してから切り替えてください。"
            return
        }
        guard finishDraft() else { return }
        statusText = ""
        discardUntouchedPlacement()
        tool = kind
        if kind != nil { deselectUnlessDrafting() }
        if let kind, kind != .freehand { placeAtCenter(kind) }
    }

    func keepPlacement() {
        guard editable(), hasUntouchedPlacement, pendingCommentPoint == nil else { return }
        autoPlacement = nil
        tool = nil
        statusText = "この位置に置きました。"
        requestCanvasFocus()
    }

    func cancelEditing() {
        guard editable(), !hasMarkedComposition else { return }
        discardUntouchedPlacement()
        cancelComment()
        tool = nil
        statusText = ""
        requestCanvasFocus()
    }

    private func deselectUnlessDrafting() {
        if pendingCommentPoint == nil && !hasDraftChanges { selectID(nil) }
    }

    /// モードを選んだ時に中央へ自動で置いた注釈。`after` のまま変わっていなければ「触っていない」。
    private struct AutoPlacement {
        let kind: CaptureAnnotation.Kind
        let before: [CaptureAnnotation]
        let after: [CaptureAnnotation]
        let previousID: UUID
        let undo: [EditState]
        let redo: [EditState]
    }
    private var autoPlacement: AutoPlacement?
    private var isAutoPlacing = false

    /// 自動配置したものが、まだ動かしも編集もされていない時だけ true。
    var hasUntouchedPlacement: Bool {
        guard let placement = autoPlacement else { return false }
        if placement.kind == .comment {
            return pendingCommentPoint != nil && commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return annotations == placement.after
    }

    /// 触っていない自動配置を取り除く。取り消し履歴にも残さない。
    private func discardUntouchedPlacement() {
        defer { autoPlacement = nil }
        guard let placement = autoPlacement, hasUntouchedPlacement else { return }
        if placement.kind == .comment {
            pendingCommentPoint = nil; commentDraft = ""
            return
        }
        guard editable() else { return }
        // 仮置きで押し出された履歴と再コピー時の保存識別子も元に戻す。
        undoStack = placement.undo
        redoStack = placement.redo
        annotations = placement.before
        contentID = placement.previousID
        selectID(nil)
    }

    /// 自動配置した注釈の上でのドラッグは、作成ではなく移動として扱う。
    func beginMoveOfUntouchedPlacement(at point: CGPoint) -> Bool {
        guard editable(), hasUntouchedPlacement, autoPlacement?.kind != .comment,
              let selected = selectedAnnotation, let image else { return false }
        let size = CGSize(width: image.image.width, height: image.image.height)
        let pixel = CGPoint(x: point.x * size.width, y: point.y * size.height)
        guard hitsAnnotation(selected, at: pixel, size: size) else { return false }
        beginMove()
        return true
    }

    private func placeAtCenter(_ tool: CaptureAnnotation.Kind) {
        guard editable() else { return }
        if hasMarkedComposition { statusText = "日本語の変換を確定してから切り替えてください。"; return }
        isAutoPlacing = true
        defer { isAutoPlacing = false }
        let before = annotations
        let previousID = contentID, undo = undoStack, redo = redoStack
        let area = crop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        let halfWidth = area.width * 0.1, halfHeight = area.height * 0.1
        let number = (annotations.filter { $0.kind == .number }.map(\.number).max() ?? 0) + 1
        // 中央が使用済みなら周辺へずらす。切り抜き後は外周まで入る位置だけを使う。
        var candidate: CaptureAnnotation?
        for step in [0, 1, 2, 3, 4, 5, 6, 7, 8, -1, -2, -3, -4, -5, -6, -7, -8] {
            let offset = CGFloat(step) * 0.05
            let center = CGPoint(x: area.midX + area.width * offset, y: area.midY + area.height * offset)
            let start = tool == .rectangle ? CGPoint(x: center.x - halfWidth, y: center.y - halfHeight) : center
            let end = tool == .rectangle ? CGPoint(x: center.x + halfWidth, y: center.y + halfHeight) : center
            let note = CaptureAnnotation(kind: tool, start: start, end: end, number: number, color: selectedColor)
            if tool != .comment && extendsBeyondCrop(note) { continue }
            if candidate == nil { candidate = note }
            let occupied = annotations.contains { existing in
                let middle = existing.kind == .rectangle
                    ? CGPoint(x: (existing.start.x + existing.end.x) / 2, y: (existing.start.y + existing.end.y) / 2) : existing.start
                return abs(middle.x - center.x) < area.width * 0.01 && abs(middle.y - center.y) < area.height * 0.01
            }
            if !occupied { candidate = note; break }
        }
        guard let candidate else {
            statusText = "切り抜き範囲に収まりません。トリミングを広げてください。"
            return
        }
        gesture(from: candidate.start, to: candidate.end)
        // 四角囲みは作成後に「選択」へ戻る既存の動きだが、自動配置ではモードを保つ。
        self.tool = tool
        guard tool == .comment ? pendingCommentPoint != nil : annotations != before else { return }
        autoPlacement = AutoPlacement(kind: tool, before: before, after: annotations,
                                      previousID: previousID, undo: undo, redo: redo)
        // コメントは本文欄へ、それ以外は画像へ入力先を移す。
        if tool != .comment { canvasFocusRequest += 1 }
    }

    /// 追加順に前後の注釈を選び、「選択」へ切り替える。
    func selectAdjacent(_ step: Int) {
        if hasMarkedComposition { statusText = "日本語の変換を確定してから選んでください。"; return }
        discardUntouchedPlacement()
        guard editable(), finishDraft(), !annotations.isEmpty else { return }
        let count = annotations.count
        let next = annotations.firstIndex(where: { $0.id == selectedID }).map { ($0 + step + count) % count }
            ?? (step > 0 ? 0 : count - 1)
        tool = nil
        selectID(annotations[next].id)
        statusText = canvasDescription
        canvasFocusRequest += 1
    }

    /// 上限を超える手書きは、始点と終点を保ったまま等間隔で間引く（描いた線を失敗で消さない）。
    static func decimated(_ points: [CGPoint], limit: Int) -> [CGPoint] {
        guard limit >= 2, points.count > limit else { return points }
        var result: [CGPoint] = []
        result.reserveCapacity(limit)
        let step = Double(points.count - 1) / Double(limit - 1)
        for i in 0..<limit { result.append(points[min(points.count - 1, Int((Double(i) * step).rounded()))]) }
        result[limit - 1] = points[points.count - 1]
        return result
    }

    /// クリックのぶれを点の注釈にしない最小の大きさ（画像px、または長辺の1%の大きい方）。
    private func isLongEnoughStroke(_ points: [CGPoint]) -> Bool {
        guard let image, points.count >= 2 else { return false }
        let width = CGFloat(image.image.width), height = CGFloat(image.image.height)
        let xs = points.map { $0.x * width }, ys = points.map { $0.y * height }
        return hypot(xs.max()! - xs.min()!, ys.max()! - ys.min()!) >= max(12, max(width, height) * 0.01)
    }

    func addFreehand(points: [CGPoint]) {
        guard editable() else { return }
        guard isLongEnoughStroke(points.map(clamped)) else {
            statusText = "画像の上をドラッグして手書きで囲んでください。"; return
        }
        guard finishDraft() else { return }
        let clampedPoints = Self.decimated(points.map(clamped), limit: 1_500)
        var note = CaptureAnnotation(kind: .freehand, start: clampedPoints.first!, end: clampedPoints.last!,
                                     color: selectedColor, points: clampedPoints)
        do {
            note = try canonicalized(note)
            try commit(annotations + [note])
            selectID(note.id)
            self.tool = nil
        } catch { statusText = Self.failureText(error) }
    }

    /// カスタム色を選び直して適用する。保存するのはカスタム色だけ。
    func setCustomColor(_ rgb: AnnotationRGB) {
        customColor = rgb
        colorPreference.customColor = rgb
        setColor(.custom(rgb))
    }

    func requestCanvasFocus() {
        guard !hasMarkedComposition else { return }
        canvasFocusRequest += 1
    }

    func setColor(_ color: AnnotationColor) {
        selectedColor = color
        // 作成ツール中の色は次の注釈用。ただしモード選択で中央に置いた直後の未編集注釈は色変更で確定させる。
        let recolorUntouched = hasUntouchedPlacement && autoPlacement?.kind != .comment
        guard tool == nil || recolorUntouched else { deselectUnlessDrafting(); return }
        guard editable(), let selectedID, let index = annotations.firstIndex(where: { $0.id == selectedID }) else { return }
        guard annotations[index].color != color else { return }
        var next = annotations
        next[index].color = color
        do {
            try commit(next)
            if recolorUntouched { finishPlacementAdjustment() }
        } catch { statusText = Self.failureText(error) }
    }

    var hasMarkedComposition: Bool {
        showsWindow && (window?.firstResponder as? NSTextView)?.hasMarkedText() == true
    }

    /// `addAnother`: 適用後も「コメント」ツールを保ち、続けて次の吹き出しを置けるようにする。
    func applyComment(addAnother: Bool = false) {
        if hasMarkedComposition {
            statusText = "日本語の変換を確定してから「コメントを適用」を押してください。"; return
        }
        if finishDraft() {
            autoPlacement = nil
            if addAnother {
                tool = .comment
                selectID(nil)
                commentDraft = ""
                statusText = "コメントを適用しました。次の位置を選べます。"
            } else {
                tool = nil
            }
            canvasFocusRequest += 1
        }
    }
    func cancelComment() {
        editingOnCanvas = false
        pendingCommentPoint = nil
        commentDraft = selectedAnnotation?.kind == .comment ? selectedAnnotation?.text ?? "" : ""
    }

    private var cropPixels: CGRect? {
        guard let crop, let image else { return nil }
        return CaptureAnnotationRenderer.pixelCropRect(crop, width: image.image.width, height: image.image.height)
    }

    func extendsBeyondCrop(_ note: CaptureAnnotation) -> Bool {
        guard let cropPixels, let image else { return false }
        let size = CGSize(width: image.image.width, height: image.image.height)
        guard let bounds = try? CaptureAnnotationRenderer.bounds(for: note, imageSize: size) else { return true }
        return !cropPixels.insetBy(dx: -0.001, dy: -0.001).contains(bounds)
    }

    struct CommentPreview {
        let notes: [CaptureAnnotation]
        let error: String?
    }

    // 入力中は書き出し用の履歴に触れず、変更した吹き出しだけを検査する。
    var commentPreview: CommentPreview {
        guard hasDraftChanges, let image else { return CommentPreview(notes: annotations, error: nil) }
        do {
            let note = try draftNote()
            _ = try CaptureAnnotationRenderer.bounds(for: note, imageSize: CGSize(width: image.image.width, height: image.image.height))
            return CommentPreview(notes: replacingDraft(with: note), error: nil)
        } catch CaptureAnnotationError.textLimit {
            let text = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let excess = CaptureAnnotationRenderer.excessCommentCharacters(text)
            return CommentPreview(notes: annotations, error: "文字数の上限を超えています。末尾からあと\(excess)文字削ってください。")
        } catch {
            return CommentPreview(notes: annotations, error: Self.failureText(error))
        }
    }

    private func draftNote() throws -> CaptureAnnotation {
        let text = commentDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CaptureAnnotationError.emptyComment }
        if let point = pendingCommentPoint {
            guard annotations.count < CaptureAnnotationRenderer.maximumAnnotations else {
                throw CaptureAnnotationError.tooManyAnnotations
            }
            let note = CaptureAnnotation(id: draftID, kind: .comment, start: point, end: point, text: text, color: selectedColor)
            guard let cropPixels, let image else { return note }
            let size = CGSize(width: image.image.width, height: image.image.height)
            return try CaptureAnnotationRenderer.fitNewComment(note, imageSize: size, cropPixels: cropPixels)
        }
        guard var note = selectedAnnotation, note.kind == .comment else { throw CaptureAnnotationError.invalidAnnotation }
        note.text = text
        return note
    }

    private func replacingDraft(with note: CaptureAnnotation) -> [CaptureAnnotation] {
        if pendingCommentPoint != nil { return annotations + [note] }
        return annotations.map { $0.id == note.id ? note : $0 }
    }

    private func finishDraft() -> Bool {
        guard editable() else { return false }
        guard !hasMarkedComposition else { return false }
        guard hasDraftChanges else {
            editingOnCanvas = false
            if pendingCommentPoint != nil { pendingCommentPoint = nil; commentDraft = "" }
            return true
        }
        do {
            let adding = pendingCommentPoint != nil
            let note = try draftNote()
            try commit(replacingDraft(with: note))
            selectID(note.id)
            statusText = adding ? "コメントを追加しました。" : "コメントを更新しました。"
            return true
        } catch { statusText = Self.failureText(error); return false }
    }

    func focusSelectedComment(onCanvas: Bool = true) {
        guard editable(), !hasMarkedComposition, selectedAnnotation?.kind == .comment else { return }
        statusText = ""
        editingOnCanvas = onCanvas
        commentFocusRequest += 1
    }

    var canvasDescription: String {
        if isCropping { return "トリミング中" }
        if pendingCommentPoint != nil { return "コメントを追加中。指す位置は\(commentPositionName)です。" }
        guard let index = annotations.firstIndex(where: { $0.id == selectedID }) else {
            return annotations.isEmpty ? "注釈なし" : "全\(annotations.count)件。次へで注釈を選べます。"
        }
        let kind = annotations[index].kind
        if hasUntouchedPlacement { return "\(kind.editorTitle)を仮置き中。この位置に置くか、矢印キーで移動できます。" }
        let edit = kind == .comment ? "Returnで本文を編集、" : ""
        return "全\(annotations.count)件中\(index + 1)件目、\(kind.editorTitle)。\(edit)矢印キーで移動、Deleteで削除できます。"
    }

    var selectedPosition: String {
        guard let index = annotations.firstIndex(where: { $0.id == selectedID }) else { return "全\(annotations.count)件" }
        return "\(index + 1) / \(annotations.count)"
    }

    /// 選択に成功（または何も選ばない）したときだけ true。変換中の文字などで確定できないときは false。
    @discardableResult
    func select(at point: CGPoint) -> Bool {
        guard editable(), finishDraft(), let image else { return false }
        let size = CGSize(width: image.image.width, height: image.image.height)
        let pixel = CGPoint(x: point.x * size.width, y: point.y * size.height)
        // 新しい順に、線の上・小さい注釈を優先して当てる（囲みの内側の注釈を選べるようにする）。
        let hits = annotations.reversed().filter { hitsAnnotation($0, at: pixel, size: size) }
        let note = hits.first { $0.kind == .comment || $0.kind == .number } ?? hits.first
        // 線を短くしても元の指示点をダブルクリックできる。重なった他の注釈を優先。
        let target = note ?? annotations.last { item in
            item.kind == .comment && hypot(item.start.x * size.width - pixel.x,
                                           item.start.y * size.height - pixel.y) <= 6
        }
        selectID(target?.id)
        return true
    }

    private func hitsAnnotation(_ note: CaptureAnnotation, at pixel: CGPoint, size: CGSize) -> Bool {
        guard let bounds = try? CaptureAnnotationRenderer.bounds(for: note, imageSize: size) else { return false }
        let outer = bounds.insetBy(dx: -6, dy: -6)
        guard outer.contains(pixel) else { return false }
        switch note.kind {
        case .comment:
            // 本体と尻尾の形だけを当て、外接矩形の空きは下の注釈へ譲る。
            return (try? CaptureAnnotationRenderer.commentContains(note, pixel: pixel, imageSize: size, tolerance: 6)) == true
        case .number:
            return true
        case .rectangle:
            let inner = bounds.insetBy(dx: 12, dy: 12)
            return inner.isNull || inner.width <= 0 || inner.height <= 0 || !inner.contains(pixel)
        case .freehand:
            let pts = note.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
            guard pts.count >= 2 else { return true }
            for i in 1..<pts.count where Self.distance(from: pixel, toSegment: pts[i - 1], pts[i]) <= 10 { return true }
            return false
        }
    }

    private static func distance(from p: CGPoint, toSegment a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared, 0), 1)
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    func beginMove() { if editable() { moveStart = annotations } }
    func moveSelected(by delta: CGPoint) {
        guard editable(), let image, let index = annotations.firstIndex(where: { $0.id == selectedID }),
              delta.x.isFinite, delta.y.isFinite else { return }
        do {
            let size = CGSize(width: image.image.width, height: image.image.height)
            let bounds = try CaptureAnnotationRenderer.bounds(for: annotations[index], imageSize: size)
            let dx = min(max(delta.x, -bounds.minX / size.width), (size.width - bounds.maxX) / size.width)
            let dy = min(max(delta.y, -bounds.minY / size.height), (size.height - bounds.maxY) / size.height)
            var next = annotations
            next[index].start.x += dx; next[index].end.x += dx
            next[index].start.y += dy; next[index].end.y += dy
            if next[index].kind == .freehand {
                next[index].points = next[index].points.map {
                    CGPoint(x: min(max($0.x + dx, 0), 1), y: min(max($0.y + dy, 0), 1))
                }
            }
            next[index] = try canonicalized(next[index])
            annotations = next
        } catch { statusText = Self.failureText(error) }
    }

    /// 選択中の四角囲みの四隅ドラッグによるリサイズ。最小8pxを保って画像内へ収める。
    func resizeSelectedRectangle(start: CGPoint, end: CGPoint) {
        guard editable(), let image, let index = annotations.firstIndex(where: { $0.id == selectedID }),
              annotations[index].kind == .rectangle,
              start.x.isFinite, start.y.isFinite, end.x.isFinite, end.y.isFinite else { return }
        let minW = min(1, max(8 / CGFloat(image.image.width), 0.01))
        let minH = min(1, max(8 / CGFloat(image.image.height), 0.01))
        let a = clamped(start), b = clamped(end)
        var x0 = min(a.x, b.x), x1 = max(a.x, b.x)
        var y0 = min(a.y, b.y), y1 = max(a.y, b.y)
        if x1 - x0 < minW {
            if b.x >= a.x { x1 = min(1, x0 + minW); x0 = max(0, x1 - minW) }
            else { x0 = max(0, x1 - minW); x1 = min(1, x0 + minW) }
        }
        if y1 - y0 < minH {
            if b.y >= a.y { y1 = min(1, y0 + minH); y0 = max(0, y1 - minH) }
            else { y0 = max(0, y1 - minH); y1 = min(1, y0 + minH) }
        }
        var next = annotations
        next[index].start = CGPoint(x: x0, y: y0)
        next[index].end = CGPoint(x: x1, y: y1)
        do {
            next[index] = try canonicalized(next[index])
            annotations = next
        } catch { statusText = Self.failureText(error) }
    }

    func moveSelectedTail(by delta: CGPoint) {
        guard editable(), let _ = image, let index = annotations.firstIndex(where: { $0.id == selectedID }),
              annotations[index].kind == .comment, delta.x.isFinite, delta.y.isFinite else { return }
        do {
            var next = annotations
            if let image, abs(next[index].start.x - next[index].end.x) < 0.001, abs(next[index].start.y - next[index].end.y) < 0.001 {
                // 自動配置中の本体を、尾を動かす前の位置へ確定して跳びを防ぐ。
                let size = CGSize(width: image.image.width, height: image.image.height)
                if let origin = try? CaptureAnnotationRenderer.commentBodyOrigin(next[index], imageSize: size) {
                    next[index].end = CGPoint(x: min(max(origin.x / size.width, 0), 1), y: min(max(origin.y / size.height, 0), 1))
                }
            }
            next[index].start.x = min(max(next[index].start.x + delta.x, 0), 1)
            next[index].start.y = min(max(next[index].start.y + delta.y, 0), 1)
            next[index] = try canonicalized(next[index])
            annotations = next
        } catch { statusText = Self.failureText(error) }
    }
    private var nudgeSelectedID: UUID?
    private var nudgeContentID: UUID?
    /// 矢印キーの微調整。連続した微調整は元に戻す履歴を1件にまとめる。
    func nudgeSelected(by delta: CGPoint) {
        guard editable(), let id = selectedID else { return }
        let before = annotations
        moveSelected(by: delta)
        guard before != annotations else { return }
        finishPlacementAdjustment()
        if !(nudgeSelectedID == id && nudgeContentID == contentID) {
            appendUndo(before)
            redoStack.removeAll()
        }
        contentID = UUID()
        nudgeSelectedID = id
        nudgeContentID = contentID
    }
    private func finishPlacementAdjustment() {
        if autoPlacement?.kind == .rectangle { tool = nil }
        autoPlacement = nil
        statusText = ""
    }

    func endMove() {
        defer { moveStart = nil }
        guard let before = moveStart, before != annotations else { return }
        finishPlacementAdjustment()
        appendUndo(before)
        redoStack.removeAll()
        contentID = UUID()
    }

    func deleteSelected() {
        guard editable(), !hasMarkedComposition, selectedID != nil, !hasDraftChanges else { return }
        do {
            if hasUntouchedPlacement { cancelEditing(); return }
            try commit(annotations.filter { $0.id != selectedID })
            statusText = "注釈を削除しました。⌘Zで元に戻せます。"
            selectID(nil)
        } catch { statusText = Self.failureText(error) }
    }
    func undo() {
        guard editable(), !hasMarkedComposition, canUndo, let previous = undoStack.popLast() else { return }
        autoPlacement = nil
        statusText = "元に戻しました。"
        redoStack.append(EditState(annotations: annotations, crop: crop))
        annotations = previous.annotations; crop = previous.crop; contentID = UUID(); selectID(nil)
    }
    func redo() {
        guard editable(), !hasMarkedComposition, canRedo, let next = redoStack.popLast() else { return }
        autoPlacement = nil
        statusText = "やり直しました。"
        appendUndo(annotations); annotations = next.annotations; crop = next.crop; contentID = UUID(); selectID(nil)
    }

    func saveAndCopy() {
        guard canExport else { return }
        if hasMarkedComposition {
            statusText = "日本語の変換を確定してから「保存してコピー」を押してください。"; return
        }
        guard finishDraft(), let image, editable() else { return }
        autoPlacement = nil
        let identifier = operationID
        let exportID = contentID
        let notes = annotations
        let savedCropValue = crop
        let cropRect = crop.map { CaptureAnnotationRenderer.pixelCropRect($0, width: image.image.width, height: image.image.height) }
        let expectedWidth = Int(cropRect?.width ?? CGFloat(image.image.width))
        let expectedHeight = Int(cropRect?.height ?? CGFloat(image.image.height))
        let extra: Int
        do {
            extra = try additionalRetainedBytes()
            let plan = try CaptureAnnotationRenderer.makePlan(image: image.image, annotations: notes,
                limits: limits, retainingExtraBytes: extra)
            workerImageBytes = plan.estimatedPeakBytes - extra
        } catch { statusText = "画像を準備できませんでした。" + Self.failureText(error); return }
        let renderingOperation = renderer
        let defaultRenderer = usesDefaultRenderer
        let workerLimits = limits
        let trace = securityTrace
        let expectedCount = clipboard.changeCount
        isWorking = true
        statusText = "コメント・記号を画像にまとめています…"
        worker = Task { [weak self] in
            guard let self else { return }
            trace.record(.workerStarted, mode: .annotation, phase: .encoding)
            defer { self.finishWorker(phase: .encoding) }
            do {
                guard self.isCurrent(identifier) else { return }
                let rendering = Task.detached(priority: .userInitiated) {
                    trace.record(.annotationExportStarted, mode: .annotation, phase: .encoding)
                    do {
                        try Task.checkCancellation()
                        var output: M0CompositionResult
                        if defaultRenderer {
                            output = try CaptureAnnotationRenderer.render(image: image.image, annotations: notes,
                                                                          cropRect: cropRect, limits: workerLimits,
                                                                          retainingExtraBytes: extra)
                            try Task.checkCancellation()
                        } else {
                            output = try renderingOperation(image, notes, workerLimits, extra)
                            try Task.checkCancellation()
                            if let cropRect {
                                output = try CaptureAnnotationRenderer.cropped(output, to: cropRect, limits: workerLimits,
                                                                               retainingExtraBytes: extra)
                                try Task.checkCancellation()
                            }
                        }
                        trace.record(.annotationExportReturned, mode: .annotation, phase: .encoding, outcome: .success)
                        return output
                    } catch {
                        trace.record(.annotationExportReturned, mode: .annotation, phase: .encoding, outcome: .failure)
                        throw error
                    }
                }
                let output = try await withTaskCancellationHandler(operation: { try await rendering.value }, onCancel: { rendering.cancel() })
                self.workerImageBytes = (try? Self.ownerBytes(image, output: output)) ?? Int.max
                guard self.isCurrent(identifier) else { return }
                let freshExtra = try self.additionalRetainedBytes()
                let plan = try CaptureAnnotationRenderer.makePlan(image: image.image, annotations: notes, limits: self.limits,
                    retainingExtraBytes: freshExtra)
                guard output.image.width == expectedWidth, output.image.height == expectedHeight,
                      output.image.bitsPerComponent == 8, output.image.bitsPerPixel == 32,
                      output.image.bytesPerRow >= output.image.width * 4,
                      try CaptureRetainedImageBudget.sum(self.workerImageBytes, freshExtra) <= self.limits.maximumImageBytes else {
                    throw M0ImageError.memoryLimit
                }
                _ = try M0ImageComposer.validateEncodedBytes(plan: plan, pngByteCount: output.pngData.count,
                    isSingleImage: true, limits: self.limits)
                trace.record(.annotationResultAdopted, mode: .annotation, phase: .encoding)
                // Keep the existing conflict checks and use exactly one flattened PNG.
                let copied = self.clipboard.writePNG(output.pngData, expectedChangeCount: expectedCount,
                    securityTrace: trace, mode: .annotation)
                trace.record(.clipboardOutcome, mode: .annotation, phase: .writing, outcome: copied.writeAccepted ? .accepted : .rejected)
                self.results.receive(output.pngData, copied: copied.writeAccepted, id: exportID, mode: .annotation)
                while self.results.isSaving {
                    try await Task.sleep(for: .milliseconds(5))
                    guard self.operationID == identifier, self.isOpen else { return }
                }
                guard self.isCurrent(identifier) else { return }
                let saved = !self.results.hasPendingSave && self.results.savedURL(for: exportID, mode: .annotation) != nil
                if saved { self.savedAnnotations = notes; self.savedCrop = savedCropValue }
                if saved, copied.writeAccepted, !self.isDirty {
                    self.finishedURL = self.results.savedURL(for: exportID, mode: .annotation)
                    self.window?.orderOut(nil)
                    self.returnToWork()
                }
                switch (copied.writeAccepted, saved) {
                case (true, true): self.statusText = "コメント・記号入りの画像を保存・コピーしました。⌘Vでそのまま貼り付けられます。"
                case (true, false): self.statusText = "コピーしました。保存に失敗しています。メニューから保存を再試行できます。"
                case (false, true): self.statusText = "画像は保存しました。コピーできませんでした。「保存してコピー」で再試行できます。"
                case (false, false): self.statusText = "保存もコピーもできませんでした。コメント・記号は残っています。メニューから、もう一度保存するか、消すか選べます。"
                }
            } catch {
                guard self.operationID == identifier, self.isOpen else { return }
                self.statusText = "画像を準備できませんでした。" + Self.failureText(error)
            }
        }
    }

    // MARK: トリミング
    // 切り抜き範囲は原画像の座標で持つ。注釈の座標は変えず、保存・コピー時に焼き込み後の画像から切り出す。

    var canBeginCrop: Bool { isOpen && image != nil && !isWorking && !isCropping && !results.isSaving && !results.hasPendingSave }

    func beginCrop() {
        guard canBeginCrop else { return }
        if hasMarkedComposition { statusText = "日本語の変換を確定してからトリミングしてください。"; return }
        guard editable(), finishDraft() else { return }
        discardUntouchedPlacement()
        tool = nil; selectID(nil)
        cropDraft = crop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        isCropping = true
        statusText = "切り抜きを適用すると保存できます。"
        canvasFocusRequest += 1
    }

    /// 画像の外へ出ない範囲へ丸めて、調整中の枠にする。
    func updateCropDraft(_ rect: CGRect) {
        guard isCropping, let image, rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.width.isFinite, rect.height.isFinite else { return }
        let minW = min(1, 8 / CGFloat(image.image.width)), minH = min(1, 8 / CGFloat(image.image.height))
        let w = min(max(rect.width, minW), 1), h = min(max(rect.height, minH), 1)
        cropDraft = CGRect(x: min(max(rect.minX, 0), 1 - w), y: min(max(rect.minY, 0), 1 - h), width: w, height: h)
    }

    func applyCrop() {
        guard isCropping, let image else { return }
        let pixels = CaptureAnnotationRenderer.pixelCropRect(cropDraft, width: image.image.width, height: image.image.height)
        let w = CGFloat(image.image.width), h = CGFloat(image.image.height)
        let next: CGRect? = (pixels.width >= w && pixels.height >= h) ? nil
            : CGRect(x: pixels.minX / w, y: pixels.minY / h, width: pixels.width / w, height: pixels.height / h)
        isCropping = false
        guard next != crop else { statusText = "トリミングの範囲は変わりませんでした。"; return }
        appendUndo(annotations); redoStack.removeAll(); crop = next; contentID = UUID()
        statusText = next == nil ? "トリミングを解除しました。"
            : "\(Int(pixels.width)) × \(Int(pixels.height)) px に切り抜きます。「保存してコピー」で反映されます。"
        canvasFocusRequest += 1
    }

    func cancelCrop() {
        guard isCropping else { return }
        isCropping = false
        cropDraft = crop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        statusText = "トリミングを取り消しました。"
        canvasFocusRequest += 1
    }

    /// 適用済みのトリミングを外して全体へ戻す（元に戻すで再適用できる）。
    func resetCrop() {
        guard crop != nil, editable() else { return }
        appendUndo(annotations); redoStack.removeAll(); crop = nil; contentID = UUID()
        cropDraft = CGRect(x: 0, y: 0, width: 1, height: 1)
        statusText = "トリミングを解除しました。"
    }

    @discardableResult func requestClose() -> Bool {
        guard confirmDiscard() else { return false }
        invalidate()
        return true
    }

    /// Asks for consent without closing, so a Quit that is cancelled later keeps the document.
    func confirmDiscard() -> Bool {
        guard !isWorking else { statusText = "処理が終わるまでお待ちください。"; return false }
        guard !hasMarkedComposition else { statusText = "日本語の変換を確定してから閉じてください。"; return false }
        if isDirty || (isCropping && cropDraft != (crop ?? CGRect(x: 0, y: 0, width: 1, height: 1))) {
            guard showsWindow else { return false }
            let alert = NSAlert()
            alert.messageText = "保存していない編集内容を破棄しますか？"
            alert.informativeText = "撮った元の画像と、すでに保存・コピーした画像は残ります。"
            alert.addButton(withTitle: "編集に戻る")
            alert.addButton(withTitle: "破棄して閉じる")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertSecondButtonReturn else { return false }
        }
        return true
    }

    /// 環境失効だけがここを通る。通常の閉鎖と終了は`invalidate()`を使う。
    func environmentDidChange(_ event: CaptureEnvironmentEvent? = nil) {
        // 終えた文書は保存もコピーも済んでいるため、失ったとは知らせない。
        if isOpen, !isFinished {
            let reason = event?.lossReason ?? CaptureEnvironmentEvent.unspecifiedLossReason
            let lost = isDirty ? "保存・コピーしていないコメントと記号が消えました"
                : "コメントの編集画面を閉じました"
            lossNotice = reason + "、" + lost + "。保存した画像は残っています"
        }
        invalidate()
    }

    func acknowledgeLoss() { lossNotice = nil }

    func invalidate() {
        securityTrace.record(.annotationInvalidated, mode: .annotation, outcome: .cancelled)
        operationID = UUID()
        finishedURL = nil
        worker?.cancel()
        retiredImages.removeAll { $0.image == nil }
        if let image = image?.image, !retiredImages.contains(where: { $0.image === image }) { retiredImages.append(AnnotationImageBorrow(image)) }
        image = nil; annotations = []; savedAnnotations = []
        crop = nil; savedCrop = nil; isCropping = false; cropDraft = CGRect(x: 0, y: 0, width: 1, height: 1)
        undoStack.removeAll(); redoStack.removeAll(); moveStart = nil
        autoPlacement = nil; tool = nil; editingOnCanvas = false
        selectedID = nil; pendingCommentPoint = nil; commentDraft = ""
        isOpen = false
        let wasVisible = window?.isVisible == true
        window?.orderOut(nil)
        window?.contentView = nil
        if wasVisible { securityTrace.record(.annotationViewHidden, mode: .annotation) }
    }
    func waitForWorker() async { await worker?.value }

    private func editable() -> Bool {
        guard isOpen, !isWorking, !isCropping, image != nil, !interactionBlocked() else { return false }
        guard environmentCheck() else { environmentDidChange(); return false }
        return true
    }
    private func isCurrent(_ identifier: UUID) -> Bool {
        guard operationID == identifier, isOpen, !Task.isCancelled else { return false }
        guard environmentCheck() else { environmentDidChange(); return false }
        return true
    }
    private func clamped(_ p: CGPoint) -> CGPoint { CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1)) }
    private func canonicalized(_ note: CaptureAnnotation) throws -> CaptureAnnotation {
        guard let image else { return note }
        var note = note
        let size = CGSize(width: image.image.width, height: image.image.height)
        let bounds = try CaptureAnnotationRenderer.bounds(for: note, imageSize: size)
        if note.kind == .number { note.start = CGPoint(x: bounds.midX / size.width, y: bounds.midY / size.height) }
        return note
    }
    private func validate(_ next: [CaptureAnnotation]) throws {
        guard let image else { return }
        _ = try CaptureAnnotationRenderer.makePlan(image: image.image, annotations: next, limits: limits,
            retainingExtraBytes: additionalRetainedBytes())
    }
    private func commit(_ next: [CaptureAnnotation]) throws {
        try validate(next)
        guard next != annotations else { return }
        statusText = ""
        appendUndo(annotations); redoStack.removeAll(); annotations = next; contentID = UUID()
    }
    private func appendUndo(_ previous: [CaptureAnnotation]) {
        undoStack.append(EditState(annotations: previous, crop: crop))
        if undoStack.count > 100 { undoStack.removeFirst(undoStack.count - 100) }
    }
    private func selectID(_ id: UUID?) {
        editingOnCanvas = false
        selectedID = id; pendingCommentPoint = nil
        if let selected = selectedAnnotation {
            commentDraft = selected.kind == .comment ? selected.text : ""
            selectedColor = selected.color
        } else {
            commentDraft = ""
        }
    }
    private func showWindow() {
        guard showsWindow else { return }
        if window == nil {
            let value = AnnotationEditorWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 720),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            value.title = "OneClip — コメント・記号を追加"
            value.minSize = NSSize(width: 740, height: 480)
            value.isReleasedWhenClosed = false
            value.isRestorable = false
            value.delegate = self
            value.center()
            window = value
        }
        // NSWindow starts with a plain content view; it is not an editor host.
        if !(window?.contentView is NSHostingView<CaptureAnnotationEditorView>) {
            window?.contentView = NSHostingView(rootView: CaptureAnnotationEditorView(controller: self))
        }
        window?.makeKeyAndOrderFront(nil)
        if window?.isVisible == true { securityTrace.record(.annotationViewShown, mode: .annotation) }
        NSApp.activate(ignoringOtherApps: true)
    }
    /// Called only after the real canvas painted its current image; never by headless probes.
    func recordImageDraw() {
        if isOpen, image != nil { securityTrace.record(.annotationViewDraw, mode: .annotation) }
    }
    private func additionalRetainedBytes() throws -> Int {
        try CaptureRetainedImageBudget.sum(retiredImageBytes, externalRetainedBytes())
    }
    private static func ownerBytes(_ image: M0ImageAsset, output: M0CompositionResult? = nil) throws -> Int {
        let preview = min(image.image.width, 1_024) * min(image.image.height, 1_024) * 4
        return try CaptureRetainedImageBudget.sum(CaptureRetainedImageBudget.images(
            [image.image] + (output.map { [$0.image] } ?? [])), output?.pngData.count ?? 0, preview)
    }
    private func finishWorker(phase: CaptureSecurityTrace.Phase) {
        securityTrace.record(.workerReturned, mode: .annotation, phase: phase)
        workerImageBytes = 0; worker = nil; isWorking = false
    }
    private static func failureText(_ error: any Error) -> String {
        if let known = error as? CaptureAnnotationError { return known.errorDescription ?? "画像の内容を確認してください。" }
        if let known = error as? M0ImageError { return known.errorDescription ?? "画像の上限を確認してください。" }
        return "画像の形式、保存先と空き容量を確認してください。"
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { _ = requestClose(); return false }
}

extension CaptureAnnotation.Kind {
    var editorTitle: String {
        switch self {
        case .comment: return "吹き出しコメント"
        case .rectangle: return "四角囲み"
        case .freehand: return "手書き囲み"
        case .number: return "番号"
        }
    }
}
