import AppKit
import Foundation
import ImageIO
import QuartzCore

/// Uses fabricated PNGs, temporary archives and an injected fake clipboard.
/// NSApplication is initialized only by the explicit --window-fixture option.
@main
@MainActor
struct CaptureAnnotationControllerTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    @MainActor final class Environment { var available = true }
    @MainActor final class ExternalBytes { var value = 0 }
    @MainActor final class Clipboard: CaptureClipboardWriting {
        enum Mode { case accepted, rejected }
        var mode = Mode.accepted
        var count = 4
        var calls = 0
        var payloads: [Data] = []
        var accepted: [Data] = []
        var changeCount: Int { count }
        func writePNG(_ data: Data, expectedChangeCount: Int) -> M0ClipboardProbe.Outcome {
            calls += 1
            payloads.append(data)
            guard count == expectedChangeCount else {
                return .init(code: .conflictBeforePrepare, expectedChangeCount: expectedChangeCount,
                             observedChangeCount: count, preparedChangeCount: nil)
            }
            count += 1
            guard mode == .accepted else {
                return .init(code: .writeRejected, expectedChangeCount: expectedChangeCount,
                             observedChangeCount: count, preparedChangeCount: count)
            }
            accepted.append(data)
            return .init(code: .writeAccepted, expectedChangeCount: expectedChangeCount,
                         observedChangeCount: count, preparedChangeCount: count)
        }
    }
    @MainActor final class Harness {
        let source: URL
        let sourcePNG: Data
        let archive: CaptureArchive
        let results: CaptureResultController
        let clipboard: Clipboard
        let environment: Environment
        let controller: CaptureAnnotationController
        init(root: URL, name: String, saveWorks: Bool = true, showsWindow: Bool = false,
             securityTrace: CaptureSecurityTrace = .disabled, limits: M0ImageLimits = .init(),
             loader: (@Sendable (URL, M0ImageLimits, Int) throws -> M0ImageAsset)? = nil,
             renderer: (@Sendable (M0ImageAsset, [CaptureAnnotation], M0ImageLimits, Int) throws -> M0CompositionResult)? = nil,
             saver: (@Sendable (Data) throws -> URL)? = nil) throws {
            let directory = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let sourceURL = directory.appendingPathComponent("capture-original.png")
            let encoded = try M0ImageComposer.compose(assets: [M0ImageFixture.make(index: 1, width: 1000, height: 600)]).pngData
            let outputArchive = CaptureArchive(directory: directory.appendingPathComponent("outputs"))
            let outputResults = CaptureResultController(archive: outputArchive, previewsEnabled: false,
                securityTrace: securityTrace, saver: saver)
            let injectedClipboard = Clipboard()
            let injectedEnvironment = Environment()
            try encoded.write(to: sourceURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: sourceURL.path)
            if !saveWorks { try Data([0]).write(to: outputArchive.directory) }
            source = sourceURL
            sourcePNG = encoded
            archive = outputArchive
            results = outputResults
            clipboard = injectedClipboard
            environment = injectedEnvironment
            controller = CaptureAnnotationController(results: outputResults, clipboard: injectedClipboard, showsWindow: showsWindow,
                environmentCheck: { injectedEnvironment.available }, securityTrace: securityTrace, limits: limits,
                colorPreference: AnnotationColorPreference(defaults: UserDefaults(suiteName: "oneclip-test-\(UUID().uuidString)")!),
                loader: loader, renderer: renderer)
        }
        func load() async throws {
            controller.open(source)
            await controller.waitForWorker()
            try expect(controller.image != nil && controller.isOpen && !controller.isWorking,
                       "Fabricated source did not open")
        }
        func draft(_ text: String = "ここを修正してください\nラベルを短くする", at point: CGPoint = CGPoint(x: 0.08, y: 0.1)) {
            controller.tool = .comment
            controller.gesture(from: point, to: point)
            controller.commentDraft = text
        }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("OneClip-AnnotationController-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        if CommandLine.arguments.contains("--window-fixture") || CommandLine.arguments.contains("--show-window") {
            try await writeWindowFixture(root); return
        }
        try await testDraftExport(root)
        print("PASS ANNOTATION-DOC-01 draft comments flatten, save and copy identical PNG while preserving the original")
        try await testEditingAndHistory(root)
        print("PASS ANNOTATION-DOC-02 comment re-editing, grouped movement and Undo/Redo retain one document")
        try await testPartialFailures(root)
        print("PASS ANNOTATION-DOC-03 copy/save outcomes remain independent and save-only retries do not recopy")
        try await testInvalidation(root)
        print("PASS ANNOTATION-DOC-04 invalidation rejects late load and export without reviving a document or copying")
        try await testAdmissionAndDirtyClose(root)
        print("PASS ANNOTATION-DOC-05 dirty close and repeated entry preserve pending annotations")
        try await testClipboardConflict(root)
        print("PASS ANNOTATION-DOC-06 a clipboard change during rendering is not overwritten")
        try await testRemovingLastAnnotation(root)
        print("PASS ANNOTATION-DOC-07 removing the last annotation exports the original pixels and clears dirty state")
        try await testNewDocumentIdentity(root)
        print("PASS ANNOTATION-DOC-08 a new document exports its own pixels rather than a previous result URL")
        try await testSynchronousEnvironmentFences(root)
        print("PASS ANNOTATION-DOC-09 reopen, show, Undo and Redo synchronously invalidate unavailable images")
        try await testQueuedInvalidation(root)
        print("PASS ANNOTATION-DOC-10 invalidated queued tasks never start a file load")
        try await testGatedWorkerLeases(root)
        print("PASS ANNOTATION-DOC-11 load and render keep their finite lease until real uncooperative worker return")
        try await testFreshExternalBudget(root)
        print("PASS ANNOTATION-DOC-12 fresh external capacity loss rejects late load and render adoption")
        try await testHandoffOwnership(root)
        print("PASS ANNOTATION-DOC-13 flattened output handoff includes annotation ownership and independent save worker retention")
        try await testPrivateFailure(root)
        print("PASS ANNOTATION-DOC-14 raw dependency errors do not enter visible status or trace")
        try await testReentryKeepsDocument(root)
        print("PASS ANNOTATION-DOC-15 the latest-image entry returns to a clean open document with its notes and history")
        try await testAddAnotherComment(root)
        print("PASS ANNOTATION-DOC-ADD applying with add-another keeps the comment tool for the next bubble")
        try await testColorTargets(root)
        print("PASS ANNOTATION-DOC-16 colors chosen with a creation tool apply only to the next annotation")
        try await testCommentHitShape(root)
        print("PASS ANNOTATION-DOC-17 empty space beside a bubble tail selects the annotation underneath")
        try await testKeyboardPlacement(root)
        try await testPlacementLifecycle(root)
        print("PASS ANNOTATION-DOC-18 annotations can be placed and selected without a pointer")
        try await testShortStroke(root)
        print("PASS ANNOTATION-DOC-19 a jittering click does not create a freehand dot")
        try await testFourColors(root)
        print("PASS ANNOTATION-DOC-20 four colors: main is the default, custom persists, legacy values fall back, text stays readable")
        try testToolNumberKeys()
        print("PASS ANNOTATION-DOC-21 digit keys map to toolbar tools left to right and ignore other characters")
        try await testCrop(root)
        print("PASS ANNOTATION-DOC-22 crop applies, cancels and undoes; exported PNG is the cut-out with annotations in place")
        try await testFinishedDocument(root)
        print("PASS ANNOTATION-DOC-23 a saved and copied document steps aside for the next capture and stays re-editable")
        try await testLiveDraft(root)
        try await testCroppedPlacement(root)
        try await testTextFirstComment(root)
        print("PASS ANNOTATION-DOC-24 text typed before choosing a place moves to the clicked place as one bubble")
        print("PASS 24 annotation controller groups; injected clipboard and synthetic files only")
    }
    static func expect(_ value: @autoclosure () -> Bool, _ message: String) throws {
        guard value() else { throw Failure(description: message) }
    }
    static func waitUntil(_ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !predicate() {
            guard ContinuousClock.now < deadline else { throw Failure(description: "Worker did not settle") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    static func outputs(_ archive: CaptureArchive) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: archive.directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: archive.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }
    }
    static func testDraftExport(_ root: URL) async throws {
        let h = try Harness(root: root, name: "export")
        try await h.load()
        h.draft()
        try expect(h.controller.annotations.isEmpty && h.controller.hasDraftChanges && h.controller.canExport,
                   "Unapplied comment draft was not eligible for explicit export")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        try expect(h.controller.annotations.count == 1 && h.controller.annotations[0].text.contains("ラベル"),
                   "Export omitted the unapplied Japanese draft")
        try expect(h.clipboard.accepted.count == 1, "Export did not copy its flattened image")
        guard let saved = h.results.latestURL else { throw Failure(description: "Export did not create a saved file") }
        let savedPNG = try Data(contentsOf: saved)
        let originalPNG = try Data(contentsOf: h.source)
        try expect(savedPNG == h.clipboard.accepted[0] && savedPNG != originalPNG && originalPNG == h.sourcePNG,
                   "Saved and copied pixels differ, or the original was changed")
        try expect(!h.controller.isDirty && h.controller.statusText.contains("保存・コピー"), "Complete success remained dirty or was not described")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        let files = try outputs(h.archive)
        try expect(h.clipboard.accepted.count == 2 && files.count == 1 && h.results.latestURL == saved,
                   "Copying unchanged annotations duplicated the archive")
        try expect(h.controller.requestClose() && !h.controller.isOpen && h.controller.image == nil,
                   "A clean exported document did not close")
        let remaining = try Data(contentsOf: saved)
        try expect(remaining == savedPNG, "Closing the document removed or changed its saved PNG")
    }
    static func testAddAnotherComment(_ root: URL) async throws {
        let h = try Harness(root: root, name: "add-another")
        try await h.load()
        h.draft("一つ目", at: CGPoint(x: 0.2, y: 0.2))
        h.controller.applyComment(addAnother: true)
        try expect(h.controller.tool == .comment && h.controller.selectedAnnotation == nil
                   && h.controller.commentDraft.isEmpty, "Add-another did not keep the comment tool ready")
        let first = h.controller.annotations
        h.controller.placeComment(at: .bottomRight)
        try expect(h.controller.commentPosition == .bottomRight && h.controller.commentDraft.isEmpty,
                   "Next comment cannot start from the position menu")
        h.controller.commentDraft = "二つ目"
        h.controller.placeComment(at: .topRight)
        try expect(h.controller.annotations == first && h.controller.commentDraft == "二つ目" &&
                   h.controller.commentPosition == .topRight, "Repositioning changed the previous comment")
        h.controller.applyComment(addAnother: true)
        try expect(h.controller.annotations.count == 2 && h.controller.tool == .comment, "Add-another lost a bubble")
    }
    static func testEditingAndHistory(_ root: URL) async throws {
        let h = try Harness(root: root, name: "history")
        try await h.load()
        h.draft("最初の指示")
        h.controller.applyComment()
        try expect(h.controller.tool == nil, "Applying comment did not switch to selection mode")
        let id = h.controller.annotations[0].id
        h.controller.commentDraft = "改稿した指示\n位置も動かす"
        h.controller.applyComment()
        try expect(h.controller.annotations[0].id == id && h.controller.annotations[0].text.contains("改稿"),
                   "Re-editing changed the annotation identity or lost the text")
        try expect(h.controller.annotations[0].color == .main, "Default color was not main")
        h.controller.setColor(.white)
        try expect(h.controller.annotations[0].color == .white, "Color change was not reflected")
        let beforeTailMove = h.controller.annotations[0].start
        h.controller.beginMove()
        h.controller.moveSelectedTail(by: CGPoint(x: 0.05, y: 0.05))
        h.controller.endMove()
        try expect(h.controller.annotations[0].start != beforeTailMove, "Tail movement did not change start coordinate")
        let beforeMove = h.controller.annotations
        h.controller.beginMove()
        h.controller.moveSelected(by: CGPoint(x: 0.1, y: 0.05))
        h.controller.moveSelected(by: CGPoint(x: 0.02, y: 0.02))
        h.controller.endMove()
        let afterMove = h.controller.annotations
        try expect(afterMove != beforeMove && h.controller.canUndo, "Dragging did not move the selected comment")
        h.controller.undo()
        try expect(h.controller.annotations == beforeMove && h.controller.canRedo, "One Undo did not reverse the whole drag")
        h.controller.redo()
        try expect(h.controller.annotations == afterMove, "Redo did not restore the drag")
        h.controller.tool = nil
        let bounds = try CaptureAnnotationRenderer.bounds(for: h.controller.annotations[0], imageSize: CGSize(width: 1000, height: 600))
        h.controller.select(at: CGPoint(x: bounds.midX / 1000, y: bounds.midY / 600))
        try expect(h.controller.selectedID == id, "Hit testing did not select the comment")

        // Freehand and rectangle tool switching test
        h.controller.tool = .rectangle
        h.controller.gesture(from: CGPoint(x: 0.2, y: 0.2), to: CGPoint(x: 0.4, y: 0.4))
        try expect(h.controller.tool == nil, "Creating rectangle did not switch to selection mode")
        try expect(h.controller.annotations.count == 2, "Rectangle was not added")

        h.controller.tool = .freehand
        h.controller.addFreehand(points: [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.55, y: 0.55), CGPoint(x: 0.6, y: 0.5)])
        try expect(h.controller.tool == nil, "Creating freehand did not switch to selection mode")
        try expect(h.controller.annotations.count == 3 && h.controller.annotations[2].kind == .freehand, "Freehand was not added")

        let manyPoints = (0..<5000).map { CGPoint(x: Double($0) / 5000, y: 0.5) }
        let thinned = CaptureAnnotationController.decimated(manyPoints, limit: 1_500)
        try expect(thinned.count == 1_500 && thinned.first == manyPoints.first && thinned.last == manyPoints.last,
                   "Long freehand strokes were not thinned while keeping both endpoints")

        h.controller.deleteSelected()
        try expect(h.controller.annotations.count == 2, "Selected freehand was not deleted")
        h.controller.undo()
        try expect(h.controller.annotations.count == 3, "Undo did not restore the deleted freehand")
        h.controller.invalidate()
    }
    static func testPartialFailures(_ root: URL) async throws {
        for saveWorks in [false, true] {
            for copyWorks in [false, true] {
                let h = try Harness(root: root, name: "outcome-\(saveWorks)-\(copyWorks)", saveWorks: saveWorks)
                try await h.load()
                h.clipboard.mode = copyWorks ? .accepted : .rejected
                h.draft("AIへ渡す指示")
                h.controller.saveAndCopy()
                await h.controller.waitForWorker()
                try expect(h.clipboard.calls == 1 && (h.clipboard.accepted.count == 1) == copyWorks,
                           "Save failure changed clipboard acceptance")
                try expect((h.results.latestURL != nil) == saveWorks && h.results.hasPendingSave == !saveWorks,
                           "Clipboard failure changed independent save outcome")
                try expect(h.controller.annotations.count == 1, "Partial failure discarded the editing document")
                if let url = h.results.latestURL {
                    let saved = try Data(contentsOf: url)
                    try expect(saved == h.clipboard.payloads[0], "Partial success saved a different PNG")
                }
                if !saveWorks {
                    try FileManager.default.removeItem(at: h.archive.directory)
                    h.results.retrySave()
                    try await waitUntil { !h.results.isSaving }
                    try expect(h.results.latestURL != nil && !h.results.hasPendingSave && h.clipboard.calls == 1,
                               "Save-only retry either copied again or failed to preserve the PNG")
                    let before = try outputs(h.archive)
                    h.clipboard.mode = .accepted
                    h.controller.saveAndCopy()
                    await h.controller.waitForWorker()
                    let after = try outputs(h.archive)
                    try expect(before.count == 1 && after.count == 1 && h.clipboard.calls == 2,
                               "Retrying clipboard after repaired save duplicated the file")
                }
                h.controller.invalidate()
            }
        }
    }
    static func testInvalidation(_ root: URL) async throws {
        let loading = try Harness(root: root, name: "late-load")
        loading.controller.open(loading.source)
        loading.controller.invalidate()
        try expect(loading.controller.isWorking && loading.controller.blocksCapture, "Invalidating a load released its live worker gate")
        loading.controller.open(loading.source)
        try expect(!loading.controller.isOpen, "A new document entered while the old load was returning")
        await loading.controller.waitForWorker()
        try expect(!loading.controller.isOpen && !loading.controller.isWorking && loading.controller.image == nil,
                   "Late load resurrected an invalidated image")
        let exporting = try Harness(root: root, name: "late-export")
        try await exporting.load()
        exporting.draft()
        exporting.controller.applyComment()
        exporting.controller.saveAndCopy()
        exporting.controller.invalidate()
        await exporting.controller.waitForWorker()
        try expect(exporting.clipboard.calls == 0 && exporting.results.latestURL == nil
                   && exporting.controller.annotations.isEmpty && exporting.controller.image == nil && !exporting.controller.isOpen,
                   "Late export copied or revived an invalidated document")
        let unavailable = try Harness(root: root, name: "environment-check")
        try await unavailable.load()
        unavailable.draft()
        unavailable.controller.saveAndCopy()
        unavailable.environment.available = false
        await unavailable.controller.waitForWorker()
        try expect(unavailable.clipboard.calls == 0 && !unavailable.controller.isOpen && unavailable.controller.image == nil,
                   "Final environment fence did not stop export")
    }
    static func testAdmissionAndDirtyClose(_ root: URL) async throws {
        let h = try Harness(root: root, name: "admission")
        h.controller.canOpen = { false }
        h.controller.open(h.source)
        try expect(!h.controller.isOpen && !h.controller.isWorking, "Rejected entry opened a document")
        h.controller.canOpen = { true }
        try await h.load()
        h.draft("保存前のコメント")
        try expect(!h.controller.requestClose() && h.controller.hasDraftChanges && h.controller.isOpen,
                   "Dirty close silently dropped an unapplied comment")
        h.controller.applyComment()
        let oldNotes = h.controller.annotations
        let other = root.appendingPathComponent("different.png")
        let otherPNG = try M0ImageComposer.compose(assets: [M0ImageFixture.make(index: 2, width: 800, height: 400)]).pngData
        try otherPNG.write(to: other)
        h.controller.open(other)
        try expect(h.controller.annotations == oldNotes && h.controller.image?.image.width == 1000,
                   "Repeated entry silently replaced the existing document")
        // A clean re-export is still working: another entry must not close or cancel it.
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        try expect(!h.controller.isDirty, "Export did not leave a clean document")
        h.controller.saveAndCopy()
        try expect(h.controller.isWorking && !h.controller.open(other) && h.controller.isOpen
                   && h.controller.annotations == oldNotes, "Entry during work closed the current document")
        await h.controller.waitForWorker()
        try expect(h.controller.confirmDiscard() && h.controller.isOpen && h.controller.annotations == oldNotes,
                   "Quit consent closed the document before the quit was certain")
        h.controller.invalidate()
        try expect(!h.controller.isOpen && !h.controller.canUndo && !h.controller.canRedo && !h.controller.blocksCapture,
                   "Invalidation retained a document or its history gate")
        try expect(h.controller.lossNotice == nil, "An ordinary close was reported as an environment loss")
        h.controller.environmentDidChange(.displayChanged)
        try expect(h.controller.lossNotice == nil, "A closed editor claimed a loss")
        try await h.load()
        h.draft("未出力")
        h.environment.available = false
        h.controller.undo()
        try expect(!h.controller.isOpen
                   && h.controller.lossNotice == "スリープやロックなどで画面の状態が変わったため、保存・コピーしていないコメントと記号が消えました。保存した画像は残っています",
                   "A fenced edit did not report the discarded annotations")
        h.environment.available = true
        try await h.load()
        try expect(h.controller.lossNotice == nil, "A new document kept the old loss notice")
        h.controller.environmentDidChange(.displayChanged)
        try expect(h.controller.lossNotice?.hasPrefix("ディスプレイの接続や設定が変わったため、コメントの編集画面を閉じ") == true,
                   "A clean document was closed without a notice")
    }
    static func testReentryKeepsDocument(_ root: URL) async throws {
        let h = try Harness(root: root, name: "reentry")
        try await h.load()
        h.draft("再編集する指示")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        let notes = h.controller.annotations
        guard let saved = h.results.latestURL else { throw Failure(description: "Export missing") }
        try expect(!h.controller.isDirty && h.controller.open(saved) && !h.controller.isWorking
                   && h.controller.annotations == notes && h.controller.canUndo,
                   "Re-entry reopened the flattened PNG and lost editable notes or history")
        h.controller.invalidate()
    }
    static func testFinishedDocument(_ root: URL) async throws {
        let h = try Harness(root: root, name: "finished")
        var returns = 0
        h.controller.returnToWork = { returns += 1 }
        try await h.load()
        try expect(h.controller.blocksCapture, "An open document did not hold the capture gate")
        h.draft("指示")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        try expect(h.controller.isFinished && !h.controller.blocksCapture && returns == 1,
                   "A completed export kept blocking capture or did not return to work")
        h.controller.show()
        try expect(!h.controller.isFinished && h.controller.blocksCapture && h.controller.canUndo,
                   "Reopening a finished document lost its gate or history")
        h.controller.releaseFinishedDocument()
        try expect(h.controller.isOpen, "Releasing finished documents closed one being edited")
        h.clipboard.mode = .rejected
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        try expect(!h.controller.isFinished && returns == 1, "A failed copy hid the editor")
        h.clipboard.mode = .accepted
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        try expect(h.controller.isFinished && returns == 2, "A repeated copy did not finish the document")
        let other = root.appendingPathComponent("finished-next.png")
        try M0ImageComposer.compose(assets: [M0ImageFixture.make(index: 2, width: 800, height: 400)]).pngData.write(to: other)
        try expect(h.controller.open(other), "A finished document refused the next image")
        await h.controller.waitForWorker()
        try expect(h.controller.image?.image.width == 800 && h.controller.annotations.isEmpty,
                   "The next image did not replace the finished document")
        h.draft("次の指示")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        h.controller.environmentDidChange(.displayChanged)
        try expect(!h.controller.isOpen && h.controller.lossNotice == nil, "A finished document was reported as lost")
        try await h.load()
        h.draft("もう一度")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        h.controller.releaseFinishedDocument()
        try expect(!h.controller.isOpen && h.controller.image == nil, "A finished image was retained during the next capture")
    }
    static func testLiveDraft(_ root: URL) async throws {
        let h = try Harness(root: root, name: "live-draft")
        try await h.load()
        let c = h.controller
        c.selectTool(.comment)
        c.commentDraft = "一行目\n二行目"
        let first = c.commentPreview.notes.first
        let target = CGPoint(x: 0.3, y: 0.7)
        for _ in 0..<3 { c.gesture(from: target, to: target) }
        let draft = c.commentPreview.notes
        try expect(draft.count == 1 && draft.first?.id == first?.id && draft.first?.start == target
                   && c.annotations.isEmpty && !c.canUndo, "Repositioning committed or duplicated a draft")
        c.applyComment()
        try expect(c.annotations == draft, "Preview differed from applied comment")
        c.commentDraft = "修正"
        try expect(c.commentPreview.notes.first?.text == "修正" && c.annotations == draft, "Preview mutated history")
        try expect(c.canvasDescription.contains("全1件中1件目、吹き出しコメント") && c.canvasDescription.contains("Return"),
                   "Selection lacks a spoken position, kind or editing key")
        let family = "👨‍👩‍👧‍👦"
        let limit = 2_000 / family.utf16.count
        let long = String(repeating: family, count: limit + 3)
        c.commentDraft = " " + long + " "
        try expect(c.commentPreview.error?.contains("あと3文字") == true, "Incorrect UTF-16 recovery count")
        c.commentDraft = String(long.dropLast(3))
        try expect(CaptureAnnotationRenderer.excessCommentCharacters(c.commentDraft) == 0 &&
                   c.commentPreview.error?.contains("上限") != true, "Suggested deletion still exceeds limit")
        c.commentDraft = String(repeating: "あ", count: 501)
        try expect(c.commentPreview.error?.contains("あと1文字") == true, "Incorrect character recovery count")
        c.saveAndCopy()
        try expect(c.commentPreview.error != nil && c.annotations == draft && h.clipboard.calls == 0, "Invalid draft exported")
        c.cancelEditing()
        try expect(c.commentPreview.notes == draft && c.commentPreview.error == nil, "Cancel failed to restore original")
        c.undo()
        try expect(c.annotations.isEmpty, "A draft produced more than one undo step")
        c.selectTool(.comment)
        c.commentDraft = "適用前の本文"
        c.placeComment(at: .bottomRight)
        try expect(c.commentPositionName == "右下" && c.annotations.isEmpty &&
                   c.commentPreview.notes.first?.text == "適用前の本文", "Preset committed or lost draft")
        guard let source = c.image else { throw Failure(description: "Missing draft source") }
        let expected = try CaptureAnnotationRenderer.render(image: source.image, annotations: c.commentPreview.notes)
        c.saveAndCopy()
        await c.waitForWorker()
        let original = try Data(contentsOf: h.source)
        try expect(h.clipboard.accepted == [expected.pngData] && original == h.sourcePNG &&
                   c.annotations.first?.text == "適用前の本文", "Direct save differed from draft or modified source")
        c.invalidate()
    }

    static func testCroppedPlacement(_ root: URL) async throws {
        let h = try Harness(root: root, name: "crop-placement")
        try await h.load()
        let c = h.controller
        c.beginCrop()
        c.updateCropDraft(CGRect(x: 0.6, y: 0.7, width: 0.38, height: 0.28))
        c.applyCrop()
        for tool in [CaptureAnnotation.Kind.rectangle, .number, .number] {
            c.selectTool(tool)
            guard let note = c.selectedAnnotation else { throw Failure(description: "No placement") }
            try expect(!c.extendsBeyondCrop(note), "Automatic placement clipped")
            c.keepPlacement()
        }
        c.selectTool(.comment)
        c.commentDraft = "確認"
        guard let crop = c.crop else { throw Failure(description: "Missing crop") }
        for (index, position) in CaptureAnnotationController.CommentPosition.allCases.enumerated() {
            c.placeComment(at: position)
            guard let point = c.pendingCommentPoint else { throw Failure(description: "Lost target") }
            try expect(crop.contains(point) && c.commentPosition == position && c.annotations.count == 3 &&
                       Int(3 * (point.x - crop.minX) / crop.width) == index % 3 &&
                       Int(3 * (point.y - crop.minY) / crop.height) == index / 3 &&
                       c.commentDraft == "確認", "Comment position ignored crop, order or draft")
        }
        let point = CGPoint(x: 0.62, y: 0.73)
        c.gesture(from: point, to: point)
        try expect(c.commentPosition == nil && c.commentPositionName == "左上付近", "Click location lacks a spatial name")
        let draft = c.commentPreview.notes
        try expect(draft.count == 4 && !c.extendsBeyondCrop(draft[3]) && draft[3].start == point, "Bubble cut off or target moved")
        c.applyComment()
        try expect(c.annotations == draft, "Applied placement diverged from preview")
        c.selectTool(.comment)
        c.commentDraft = "このコメントは切り抜きより長い文章です"
        let wrapped = c.commentPreview.notes
        try expect(wrapped.count == 5 && wrapped[4].commentWidth != nil && !c.extendsBeyondCrop(wrapped[4]), "No crop wrapping")
        c.applyComment()
        c.undo()
        c.redo()
        try expect(c.annotations == wrapped, "History lost wrapping")
        c.saveAndCopy()
        await c.waitForWorker()
        try expect(h.clipboard.accepted.count == 1, "Wrapped note export failed")
        c.beginCrop()
        c.updateCropDraft(CGRect(x: 0.8, y: 0.8, width: 0.01, height: 0.02))
        c.applyCrop()
        c.selectTool(.number)
        try expect(c.annotations == wrapped && !c.hasUntouchedPlacement && !c.statusText.isEmpty, "Tiny crop silently cut off a number")
        c.selectTool(.comment)
        c.commentDraft = "長い注釈"
        try expect(c.commentPreview.notes.last.map(c.extendsBeyondCrop) == true, "No warning for clipped draft")
        c.invalidate()
    }

    static func testTextFirstComment(_ root: URL) async throws {
        let h = try Harness(root: root, name: "text-first")
        try await h.load()
        h.controller.selectTool(.comment)
        h.controller.commentDraft = "ここです"
        h.controller.gesture(from: CGPoint(x: 0.2, y: 0.3), to: CGPoint(x: 0.2, y: 0.3))
        try expect(h.controller.annotations.isEmpty && h.controller.commentDraft == "ここです"
                   && h.controller.pendingCommentPoint == CGPoint(x: 0.2, y: 0.3), "The typed comment did not move to the click")
        h.controller.applyComment()
        try expect(h.controller.annotations.count == 1 && abs(h.controller.annotations[0].start.x - 0.2) < 0.001,
                   "The moved comment was duplicated or misplaced")
        h.controller.invalidate()
    }
    static func testColorTargets(_ root: URL) async throws {
        let h = try Harness(root: root, name: "colors")
        try await h.load()
        h.controller.selectTool(.number)
        h.controller.gesture(from: CGPoint(x: 0.2, y: 0.2), to: CGPoint(x: 0.2, y: 0.2))
        h.controller.setColor(.white)
        try expect(h.controller.annotations[0].color == .main && h.controller.selectedID == nil,
                   "Choosing the next color recolored the number just placed")
        h.controller.gesture(from: CGPoint(x: 0.4, y: 0.4), to: CGPoint(x: 0.4, y: 0.4))
        try expect(h.controller.annotations[1].color == .white, "The next number ignored the chosen color")
        h.controller.selectTool(nil)
        h.controller.setColor(.black)
        try expect(h.controller.annotations[1].color == .black, "Selection mode did not recolor the selected number")
        let numberID = h.controller.annotations[1].id
        h.controller.selectTool(.rectangle)
        try expect(h.controller.selectedID != numberID, "Switching to a creation tool kept the selection")
        h.draft("入力途中")
        h.controller.selectTool(.number)
        try expect(h.controller.annotations.contains { $0.kind == .comment && $0.text == "入力途中" },
                   "Switching tools dropped an unapplied comment")
        h.controller.invalidate()
    }
    static func testFourColors(_ root: URL) async throws {
        try expect(AnnotationColor.presets == [.main, .white, .black], "Presets are not main, white and black")
        for color in AnnotationColor.presets + [.custom(AnnotationRGB(hex: 0x00A6A6)), .custom(AnnotationRGB(hex: 0xFFFF00)),
                                                .custom(AnnotationRGB(hex: 0x101010)), .custom(AnnotationRGB(hex: 0x808080))] {
            let fill = color.rgb.luminance
            let text = color.textOnColor.components![0] > 0.5 ? 1.0 : 0.0075
            try expect(AnnotationRGB.contrast(fill, text) >= 4.5, "Text on \(color.storedValue) is below 4.5:1")
        }
        let suite = "oneclip-color-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for legacy in ["red", "blue", "orange", "#GGGGGG", "#12", ""] {
            defaults.set(legacy, forKey: AnnotationColorPreference.key)
            try expect(AnnotationColorPreference(defaults: defaults).customColor == AnnotationColor.defaultCustomRGB,
                       "Legacy or broken value \(legacy) was not ignored")
            try expect(AnnotationColor(storedValue: legacy) == nil, "Legacy value \(legacy) decoded to a color")
        }
        defaults.set(5, forKey: AnnotationColorPreference.key)
        try expect(AnnotationColorPreference(defaults: defaults).customColor == AnnotationColor.defaultCustomRGB, "Non-string value broke loading")
        let h = try Harness(root: root, name: "four-colors")
        try expect(h.controller.selectedColor == .main, "The initial color is not main")
        try await h.load()
        h.controller.selectTool(.number)
        h.controller.gesture(from: CGPoint(x: 0.3, y: 0.3), to: CGPoint(x: 0.3, y: 0.3))
        h.controller.selectTool(nil)
        _ = h.controller.select(at: CGPoint(x: 0.3, y: 0.3))
        h.controller.setCustomColor(AnnotationRGB(hex: 0x336699))
        try expect(h.controller.annotations[0].color == .custom(AnnotationRGB(hex: 0x336699)), "Custom color was not applied")
        try expect(AnnotationColor(storedValue: "#336699") == .custom(AnnotationRGB(hex: 0x336699)), "Custom hex did not round-trip")
        h.controller.invalidate()
    }
    static func testCommentHitShape(_ root: URL) async throws {
        let h = try Harness(root: root, name: "hit-shape")
        try await h.load()
        let size = CGSize(width: h.controller.image!.image.width, height: h.controller.image!.image.height)
        h.draft("ここ", at: CGPoint(x: 0.2, y: 0.8))
        h.controller.applyComment()
        // Move the tail far to the right, leaving a large empty area inside the union rectangle.
        h.controller.beginMove()
        h.controller.moveSelectedTail(by: CGPoint(x: 0.7, y: 0))
        h.controller.endMove()
        let comment = h.controller.annotations[0]
        let origin = try CaptureAnnotationRenderer.commentBodyOrigin(comment, imageSize: size)
        let union = try CaptureAnnotationRenderer.bounds(for: comment, imageSize: size)
        let empty = CGPoint(x: (union.maxX - 30) / size.width, y: (union.minY + 8) / size.height)
        h.controller.selectTool(.number)
        h.controller.gesture(from: empty, to: empty)
        let number = h.controller.annotations[1]
        // Keep the number older than a second comment so ordering alone cannot pass this test.
        h.controller.selectTool(nil)
        h.controller.select(at: number.start)
        try expect(h.controller.selectedID == number.id, "The number under the bubble's empty area was not selectable")
        h.controller.deleteSelected()
        h.controller.select(at: number.start)
        try expect(h.controller.selectedID == nil, "Empty space in the union rectangle still hit the bubble")
        h.controller.select(at: CGPoint(x: (origin.x + 12) / size.width, y: (origin.y + 12) / size.height))
        try expect(h.controller.selectedID == comment.id, "The bubble body was not selectable")
        h.controller.select(at: comment.start)
        try expect(h.controller.selectedID == comment.id, "The tail tip was not selectable")
        h.controller.invalidate()
    }
    static func testKeyboardPlacement(_ root: URL) async throws {
        let h = try Harness(root: root, name: "keyboard")
        try await h.load()
        let c = h.controller
        // モードを選んだ時点で中央に置く。
        c.selectTool(.number)
        try expect(c.annotations.count == 1 && c.tool == .number && c.hasUntouchedPlacement, "Choosing Number did not place one at the center")
        try expect(abs(c.annotations[0].start.x - 0.5) < 0.001 && abs(c.annotations[0].start.y - 0.5) < 0.001, "Number was not centered")
        // 触らずに別モードへ移ると消え、取り消し履歴も残らない。
        c.selectTool(.rectangle)
        try expect(c.annotations.count == 1 && c.annotations[0].kind == .rectangle && c.tool == .rectangle, "Untouched number was not replaced by the rectangle")
        c.selectTool(nil)
        try expect(c.annotations.isEmpty && !c.canUndo, "Untouched rectangle survived leaving the mode")
        // 動かした注釈は残る。
        c.selectTool(.number)
        c.beginMove(); c.moveSelected(by: CGPoint(x: 0.1, y: 0.1)); c.endMove()
        try expect(!c.hasUntouchedPlacement, "A moved number is still treated as untouched")
        c.selectTool(.comment)
        try expect(c.annotations.count == 1, "A moved number was discarded")
        // コメントは位置だけ置かれ、触らずに離れると消える。
        try expect(c.pendingCommentPoint != nil, "Choosing Comment did not set a position")
        c.selectTool(nil)
        try expect(c.pendingCommentPoint == nil, "Untouched comment position survived leaving the mode")
        c.selectTool(.comment)
        c.commentDraft = "中央の指示"
        c.applyComment()
        try expect(c.annotations.count == 2, "Keyboard comment was not added")
        // 自分で位置を指定したら、自動で置いたものは置き換える。
        c.selectTool(.number)
        c.gesture(from: CGPoint(x: 0.2, y: 0.2), to: CGPoint(x: 0.2, y: 0.2))
        try expect(c.annotations.count == 3, "Clicking in number mode did not replace the auto-placed number")
        let ids = c.annotations.map(\.id)
        let focus = c.canvasFocusRequest
        c.selectAdjacent(1)
        try expect(c.selectedID == ids[0] && c.canvasFocusRequest > focus,
                   "Next selection did not wrap or request the canvas")
        c.selectAdjacent(-1)
        try expect(c.selectedID == ids[2], "Previous selection did not wrap")
        c.selectTool(.freehand)
        try expect(c.annotations.count == 3, "Freehand placed something at the center")
        // 中央に自動配置した直後の注釈は、色を変えると確定して残る。
        c.selectTool(.rectangle)
        try expect(c.annotations.count == 4 && c.hasUntouchedPlacement, "Auto-placed rectangle missing")
        c.setColor(.white)
        try expect(!c.hasUntouchedPlacement && c.annotations.last?.color == .white, "Recoloring auto-placed rectangle did not apply or commit it")
        // 四隅ドラッグによるリサイズとUndoのまとまり。
        let beforeResize = c.annotations
        c.beginMove()
        c.resizeSelectedRectangle(start: CGPoint(x: 0.4, y: 0.4), end: CGPoint(x: 0.75, y: 0.7))
        c.endMove()
        try expect(c.annotations != beforeResize && abs((c.annotations.last?.end.x ?? 0) - 0.75) < 0.001, "Resizing rectangle did not update bounds")
        c.undo()
        try expect(c.annotations == beforeResize, "Undo did not revert rectangle resize")
        c.selectTool(nil)
        try expect(c.annotations.count == 4, "Committed auto-placed rectangle was discarded when leaving the mode")
        c.invalidate()
    }
    static func testPlacementLifecycle(_ root: URL) async throws {
        let h = try Harness(root: root, name: "placement-lifecycle")
        try await h.load()
        let c = h.controller
        c.selectTool(.rectangle)
        c.cancelEditing()
        try expect(c.annotations.isEmpty && !c.canUndo && c.tool == nil, "Esc left a temporary shape")
        c.selectTool(.rectangle)
        c.keepPlacement()
        c.cancelEditing()
        try expect(c.annotations.count == 1 && !c.hasUntouchedPlacement && c.tool == nil, "Esc removed a kept shape")
        c.selectTool(.number)
        c.nudgeSelected(by: CGPoint(x: 0.05, y: 0))
        c.undo()
        c.selectTool(nil)
        try expect(c.annotations.count == 2, "Undo revived a temporary placement")
        c.selectTool(.number)
        c.cancelEditing()
        try expect(c.canRedo, "Discarding a temporary shape erased redo history")
        c.selectTool(.number)
        c.saveAndCopy()
        await c.waitForWorker()
        c.selectTool(nil)
        try expect(c.annotations.count == 3 && !c.isDirty, "Switching tools discarded an exported placement")
        c.selectTool(.comment)
        c.commentDraft = "説明"
        c.selectTool(.freehand)
        try expect(c.annotations.last?.text == "説明" && c.pendingCommentPoint == nil, "Tool switch lost the draft")
        c.beginCrop()
        let region = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)
        c.updateCropDraft(region)
        c.selectTool(.number)
        try expect(c.isCropping && c.cropDraft == region && c.tool == nil, "Tool switch dropped crop adjustments")
        c.invalidate()
    }

    static func testToolNumberKeys() throws {
        let all = EditorTool.all
        for (index, tool) in all.enumerated() {
            let found = EditorTool.item(forKey: String(index + 1))
            try expect(found?.title == tool.title && found?.kind == tool.kind, "digit \(index + 1) selects tool \(tool.title)")
        }
        try expect(EditorTool.item(forKey: "0") == nil, "0 selects nothing")
        try expect(EditorTool.item(forKey: String(all.count + 1)) == nil, "digit past the last tool selects nothing")
        try expect(EditorTool.item(forKey: "a") == nil && EditorTool.item(forKey: "12") == nil && EditorTool.item(forKey: nil) == nil, "non-digit input selects nothing")
        try expect(all.first?.kind == nil, "the first tool is the select tool")
        try expect(all.last?.isCrop == true && all.filter(\.isCrop).count == 1, "crop is the single last tool")
    }

    static func testShortStroke(_ root: URL) async throws {
        let h = try Harness(root: root, name: "short-stroke")
        try await h.load()
        h.controller.selectTool(.freehand)
        h.controller.addFreehand(points: [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.502, y: 0.501), CGPoint(x: 0.501, y: 0.5)])
        try expect(h.controller.annotations.isEmpty && h.controller.tool == .freehand && !h.controller.canUndo,
                   "A jittering click created a freehand dot")
        // A small closed loop ends where it starts but still has a visible size.
        h.controller.addFreehand(points: [CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.53, y: 0.5),
                                          CGPoint(x: 0.53, y: 0.55), CGPoint(x: 0.5, y: 0.5)])
        try expect(h.controller.annotations.count == 1, "A small closed loop was rejected")
        h.controller.invalidate()
    }
    static func testClipboardConflict(_ root: URL) async throws {
        let h = try Harness(root: root, name: "clipboard-race")
        try await h.load()
        h.draft("この範囲を修正")
        h.controller.saveAndCopy()
        h.clipboard.count += 1 // Another app copies after the explicit export starts.
        await h.controller.waitForWorker()
        try expect(h.clipboard.calls == 1 && h.clipboard.accepted.isEmpty && h.results.latestURL != nil,
                   "Clipboard conflict either overwrote a new copy or prevented saving")
        try expect(h.controller.statusText.contains("コピーできません"), "Clipboard conflict was reported as success")
        h.controller.invalidate()
    }
    static func decode(_ png: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure(description: "Could not decode PNG") }
        return image
    }
    static func testCrop(_ root: URL) async throws {
        let h = try Harness(root: root, name: "crop")
        try await h.load()
        let c = h.controller
        // 四角囲みを置く（原画像1000x600の座標）。
        c.selectTool(.rectangle)
        c.gesture(from: CGPoint(x: 0.3, y: 0.3), to: CGPoint(x: 0.6, y: 0.6))
        let notes = c.annotations
        try expect(notes.count == 1, "Rectangle was not created")
        // 全体の出力
        c.saveAndCopy(); await c.waitForWorker()
        let full = try decode(h.clipboard.accepted[0])
        try expect(full.width == 1000 && full.height == 600, "Uncropped export changed size")
        // 取り消しは何も変えない
        c.beginCrop()
        try expect(c.isCropping && !c.canExport && !c.canUndo, "Crop mode did not block export and history")
        c.updateCropDraft(CGRect(x: 0.2, y: 0.25, width: 0.5, height: 0.5))
        c.cancelCrop()
        try expect(!c.isCropping && c.crop == nil && !c.isDirty, "Cancel changed the document")
        // 適用
        c.beginCrop()
        c.updateCropDraft(CGRect(x: 0.2, y: 0.25, width: 0.5, height: 0.5))
        c.applyCrop()
        try expect(c.crop == CGRect(x: 0.2, y: 0.25, width: 0.5, height: 0.5) && c.annotations == notes && c.isDirty,
                   "Applied crop moved annotations or was not dirty")
        try expect(c.outputPixelSize == CGSize(width: 500, height: 300), "Output size did not follow the crop")
        // Undo / Redo
        c.undo()
        try expect(c.crop == nil && c.annotations == notes, "Undo did not remove the crop")
        c.redo()
        try expect(c.crop != nil, "Redo did not restore the crop")
        // 出力は全体出力の該当範囲と一致する
        c.saveAndCopy(); await c.waitForWorker()
        let cut = try decode(h.clipboard.accepted[1])
        try expect(cut.width == 500 && cut.height == 300, "Cropped export has the wrong size")
        guard let region = full.cropping(to: CGRect(x: 200, y: 150, width: 500, height: 300)) else {
            throw Failure(description: "Could not cut reference region")
        }
        let (a, b) = (try rgba(region), try rgba(cut))
        try expect(a == b, "Cropped pixels differ from the same region of the full export")
        try expect(!c.isDirty, "Saved crop remained dirty")
        // 解除
        c.resetCrop()
        try expect(c.crop == nil && c.isDirty, "Reset did not clear the crop")
        c.undo()
        try expect(c.crop != nil && !c.isDirty, "Undoing a reset did not return to the saved crop")
    }
    static func rgba(_ image: CGImage) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try buffer.withUnsafeMutableBytes { bytes in
            guard let color = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: image.width, height: image.height,
                    bitsPerComponent: 8, bytesPerRow: image.width * 4, space: color,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
                throw Failure(description: "Could not inspect synthetic pixels")
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return buffer
    }
    static func testRemovingLastAnnotation(_ root: URL) async throws {
        let h = try Harness(root: root, name: "remove-last")
        try await h.load()
        guard let original = h.controller.image?.image else { throw Failure(description: "Source image missing") }
        let originalPixels = try rgba(original)
        h.draft("あとで削除する指示")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        h.controller.deleteSelected()
        try expect(h.controller.annotations.isEmpty && h.controller.isDirty && h.controller.canExport,
                   "Removing the last note made an unexportable dirty document")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        guard let data = h.clipboard.accepted.last,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let output = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let url = h.results.latestURL else { throw Failure(description: "Empty annotation output missing") }
        let outputPixels = try rgba(output)
        let savedData = try Data(contentsOf: url)
        try expect(outputPixels == originalPixels && savedData == data && !h.controller.isDirty,
                   "Removing all notes failed to export and save the original pixels")
        h.controller.invalidate()
    }
    static func testNewDocumentIdentity(_ root: URL) async throws {
        let h = try Harness(root: root, name: "new-document")
        try await h.load()
        h.draft("前の画像だけに付けた指示")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        guard let firstURL = h.results.latestURL else { throw Failure(description: "First export missing") }
        try expect(h.controller.requestClose(), "First clean document did not close")
        let secondSource = root.appendingPathComponent("new-document-source-B.png")
        let secondPNG = try M0ImageComposer.compose(assets: [M0ImageFixture.make(index: 2, width: 800, height: 400)]).pngData
        try secondPNG.write(to: secondSource)
        h.controller.open(secondSource)
        await h.controller.waitForWorker()
        guard let image = h.controller.image?.image else { throw Failure(description: "Second document did not load") }
        let expectedPixels = try rgba(image)
        try expect(h.controller.annotations.isEmpty && h.controller.canExport, "New document inherited old annotations")
        h.controller.saveAndCopy()
        await h.controller.waitForWorker()
        guard let secondURL = h.results.latestURL, let copied = h.clipboard.accepted.last,
              let source = CGImageSourceCreateWithData(copied as CFData, nil),
              let output = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw Failure(description: "Second document export missing")
        }
        let saved = try Data(contentsOf: secondURL)
        let outputPixels = try rgba(output)
        let sourceUnchanged = try Data(contentsOf: secondSource)
        try expect(secondURL != firstURL && output.width == 800 && output.height == 400
                   && saved == copied && outputPixels == expectedPixels && sourceUnchanged == secondPNG,
                   "New document reused the previous capture's saved URL or pixels")
        h.controller.invalidate()
    }
    static func testSynchronousEnvironmentFences(_ root: URL) async throws {
        for operation in ["show", "open", "undo", "redo"] {
            let h = try Harness(root: root, name: "fence-" + operation)
            try await h.load()
            h.draft("環境失効時に残さない指示")
            h.controller.applyComment()
            if operation == "redo" { h.controller.undo() }
            h.environment.available = false
            switch operation {
            case "show": h.controller.show()
            case "open": h.controller.open(h.source)
            case "undo": h.controller.undo()
            default: h.controller.redo()
            }
            try expect(!h.controller.isOpen && h.controller.image == nil && h.controller.annotations.isEmpty
                       && !h.controller.canUndo && !h.controller.canRedo && !h.controller.blocksCapture
                       && h.clipboard.calls == 0,
                       "A public editing action retained or revived an unavailable document")
        }
    }

    final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private var entered = false, released = false
        var isWaiting: Bool { condition.lock(); defer { condition.unlock() }; return entered && !released }
        func pause() {
            condition.lock(); defer { condition.unlock() }
            entered = true; condition.broadcast()
            while !released { condition.wait() }
        }
        func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    }
    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() { lock.lock(); count += 1; lock.unlock() }
    }

    static func testQueuedInvalidation(_ root: URL) async throws {
        let calls = Count()
        let h = try Harness(root: root, name: "queued-load", loader: { _, _, _ in
            calls.increment()
            return try M0ImageFixture.make(index: 1, width: 1000, height: 600)
        })
        try expect(h.controller.open(h.source), "Queued load did not start its admission gate")
        h.controller.invalidate()
        await h.controller.waitForWorker()
        try expect(calls.value == 0 && !h.controller.isWorking && !h.controller.blocksCapture
                   && h.controller.retainedImageBytes == 0, "Invalidated queued task started new image work")
    }

    static func testGatedWorkerLeases(_ root: URL) async throws {
        typealias Loader = @Sendable (URL, M0ImageLimits, Int) throws -> M0ImageAsset
        typealias Renderer = @Sendable (M0ImageAsset, [CaptureAnnotation], M0ImageLimits, Int) throws -> M0CompositionResult
        for rendering in [false, true] {
            let gate = Gate(); defer { gate.release() }
            let trace = CaptureSecurityTrace(enabled: true, trial: 1)
            let loader: Loader?
            let renderer: Renderer?
            if rendering {
                loader = nil
                renderer = { image, notes, limits, extra in
                    gate.pause()
                    return try CaptureAnnotationRenderer.render(image: image.image, annotations: notes, limits: limits,
                        retainingExtraBytes: extra, checkCancellation: {})
                }
            } else {
                loader = { _, _, _ in
                    gate.pause()
                    // Deliberately ignore cancellation; the product wrapper must still join/reject.
                    return try M0ImageFixture.make(index: 1, width: 1000, height: 600)
                }
                renderer = nil
            }
            let h = try Harness(root: root, name: rendering ? "gated-render" : "gated-load",
                securityTrace: trace, loader: loader, renderer: renderer)
            h.controller.open(h.source)
            if rendering {
                await h.controller.waitForWorker()
                h.draft(); h.controller.applyComment(); h.controller.saveAndCopy()
            }
            try await waitUntil { gate.isWaiting }
            let before = h.controller.retainedImageBytes
            try expect(before > 0 && h.controller.isWorking, "Live worker had no image lease")
            h.controller.invalidate()
            try expect(h.controller.isWorking && h.controller.blocksCapture && h.controller.image == nil
                       && h.controller.retainedImageBytes >= before, "Invalidation dropped the real worker lease")
            try expect(!h.controller.open(h.source), "A replacement document overlapped the cancelled worker")
            gate.release()
            await h.controller.waitForWorker()
            try expect(!h.controller.isWorking && !h.controller.blocksCapture && h.controller.retainedImageBytes == 0
                       && h.clipboard.calls == 0 && h.results.latestURL == nil,
                       "Old worker returned pixels, clipboard or document ownership after invalidation")
            let rows = trace.snapshot().entries
            let invalidated = rows.last(where: { $0.code == .annotationInvalidated })!.sequence
            try expect(!rows.contains { $0.sequence > invalidated && [.annotationResultAdopted, .annotationViewDraw, .clipboardWrite].contains($0.code) }
                       && trace.snapshot().droppedCount == 0, "Late annotation consumer used an invalidated result")
        }
    }

    static func testFreshExternalBudget(_ root: URL) async throws {
        typealias Loader = @Sendable (URL, M0ImageLimits, Int) throws -> M0ImageAsset
        typealias Renderer = @Sendable (M0ImageAsset, [CaptureAnnotation], M0ImageLimits, Int) throws -> M0CompositionResult
        for rendering in [false, true] {
            let gate = Gate(); defer { gate.release() }
            let loader: Loader?
            let renderer: Renderer?
            if rendering {
                loader = nil
                renderer = { image, notes, limits, extra in
                    gate.pause(); return try CaptureAnnotationRenderer.render(image: image.image, annotations: notes,
                        limits: limits, retainingExtraBytes: extra)
                }
            } else {
                loader = { _, _, _ in
                    gate.pause(); return try M0ImageFixture.make(index: 1, width: 1000, height: 600)
                }
                renderer = nil
            }
            let h = try Harness(root: root, name: rendering ? "fresh-render" : "fresh-load", loader: loader, renderer: renderer)
            let external = ExternalBytes()
            h.controller.externalRetainedBytes = { external.value }
            h.controller.open(h.source)
            if rendering { await h.controller.waitForWorker(); h.draft(); h.controller.applyComment(); h.controller.saveAndCopy() }
            try await waitUntil { gate.isWaiting }
            external.value = Int.max
            gate.release(); await h.controller.waitForWorker()
            try expect(h.clipboard.calls == 0 && h.results.latestURL == nil
                       && (rendering ? h.controller.image != nil : h.controller.image == nil),
                       "Stale external image budget permitted late result adoption or export")
            h.controller.invalidate()
            try expect(h.controller.retainedImageBytes == 0, "Rejected fresh budget retained image ownership")
        }
    }

    static func testHandoffOwnership(_ root: URL) async throws {
        let gate = Gate(); defer { gate.release() }
        let name = "handoff-owner"
        let archive = CaptureArchive(directory: root.appendingPathComponent(name).appendingPathComponent("outputs"))
        let trace = CaptureSecurityTrace(enabled: true, trial: 1)
        let h = try Harness(root: root, name: name, securityTrace: trace, saver: { png in
            gate.pause(); return try archive.save(png)
        })
        let controller = h.controller
        h.results.externalRetainedBytes = { [weak controller] in controller?.retainedImageBytes ?? 0 }
        try await h.load()
        let sourceBytes = controller.image!.image.bytesPerRow * controller.image!.image.height
        h.draft(); controller.applyComment(); controller.saveAndCopy()
        try await waitUntil { gate.isWaiting }
        let pngBytes = h.clipboard.payloads.last?.count ?? 0
        try expect(pngBytes > 0 && controller.isWorking && h.results.isSaving
                   && controller.retainedImageBytes >= sourceBytes * 2 + pngBytes,
                   "Handoff dropped the live source, flattened output or PNG before actual return")
        controller.invalidate(); h.results.environmentDidChange()
        await controller.waitForWorker()
        try expect(controller.retainedImageBytes == 0 && h.results.isSaving && h.results.retainedImageBytes > 0,
                   "Annotation cancellation dropped the independent live save worker's ownership")
        gate.release(); try await waitUntil { !h.results.isSaving }
        try expect(h.results.retainedImageBytes == 0 && h.results.latestURL != nil
                   && !h.results.hasPendingSave && !h.results.isPreviewVisible,
                   "Obsolete saved result revived memory/UI ownership")
        let files = try FileManager.default.contentsOfDirectory(at: archive.directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }
        guard files.count == 1 else { throw Failure(description: "Explicit durable save did not finish exactly once") }
        let bytes = try Data(contentsOf: files[0])
        try expect(bytes == h.clipboard.payloads[0], "Saved annotation differed from the flattened clipboard PNG")
    }

    static func testPrivateFailure(_ root: URL) async throws {
        let trace = CaptureSecurityTrace(enabled: true, trial: 1)
        let h = try Harness(root: root, name: "private-loader-error", securityTrace: trace, loader: { _, _, _ in
            throw NSError(domain: "synthetic", code: 1, userInfo: [NSLocalizedDescriptionKey: "SYNTHETIC_RAW_ERROR_MARKER"])
        })
        h.controller.open(h.source); await h.controller.waitForWorker()
        try expect(!h.controller.statusText.contains("SYNTHETIC_RAW_ERROR_MARKER") && h.controller.image == nil,
                   "Raw dependency error entered visible annotation status")
        let encoded = try JSONEncoder().encode(trace.snapshot().entries)
        try expect(!String(decoding: encoded, as: UTF8.self).contains("SYNTHETIC_RAW_ERROR_MARKER"),
                   "Raw dependency error entered fixed annotation trace")
        h.controller.invalidate()
    }
    /// Pump this process's event loop so AppKit and SwiftUI can commit their own layers.
    /// No display pixels, other processes, or screenshot APIs are accessed.
    static func pumpApplication(_ application: NSApplication, seconds: TimeInterval) {
        let timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in
            MainActor.assumeIsolated {
                application.stop(nil)
                if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                    application.postEvent(event, atStart: false)
                }
            }
        }
        application.run()
        timer.invalidate()
    }
    static func usableFixture(_ bitmap: NSBitmapImageRep) throws -> Bool {
        guard let image = bitmap.cgImage else { return false }
        let pixels = try rgba(image)
        var opaque = 0
        var colors = Set<UInt32>()
        // Sample independently of the bitmap's native layout or premultiplication.
        for index in stride(from: 0, to: pixels.count, by: 64) {
            guard index + 3 < pixels.count, pixels[index + 3] > 32 else { continue }
            opaque += 1
            colors.insert(UInt32(pixels[index]) << 16 | UInt32(pixels[index + 1]) << 8 | UInt32(pixels[index + 2]))
        }
        return opaque > max(100, pixels.count / 64 / 10) && colors.count > 16
    }
    static func writeWindowFixture(_ root: URL) async throws {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        application.finishLaunching()
        let h = try Harness(root: root, name: "window-fixture", showsWindow: true)
        try await h.load()
        h.controller.tool = .rectangle
        h.controller.gesture(from: CGPoint(x: 0.07, y: 0.3), to: CGPoint(x: 0.4, y: 0.76))
        h.controller.addFreehand(points: [CGPoint(x: 0.6, y: 0.7), CGPoint(x: 0.5, y: 0.6), CGPoint(x: 0.34, y: 0.45)])
        h.controller.tool = .number
        h.controller.gesture(from: CGPoint(x: 0.11, y: 0.2), to: CGPoint(x: 0.11, y: 0.2))
        h.draft("① 囲んだ説明文を短くする\n② 余白を少し広くしてください", at: CGPoint(x: 0.5, y: 0.1))
        h.controller.applyComment()
        pumpApplication(application, seconds: 0.4)
        guard let window = application.windows.first(where: { $0.title.contains("コメント・記号") && $0.isVisible }),
              let content = window.contentView else { throw Failure(description: "Synthetic annotation editor did not appear") }
        content.needsLayout = true
        content.layoutSubtreeIfNeeded()
        window.display()
        content.displayIfNeeded()
        content.layer?.displayIfNeeded()
        CATransaction.flush()
        pumpApplication(application, seconds: 0.2)
        var rendered: NSBitmapImageRep?
        if let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
            content.cacheDisplay(in: content.bounds, to: bitmap)
            if try usableFixture(bitmap) { rendered = bitmap }
        }
        if rendered == nil, let layer = content.layer {
            let scale = window.backingScaleFactor
            let width = Int(ceil(content.bounds.width * scale)), height = Int(ceil(content.bounds.height * scale))
            if let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32),
               let context = NSGraphicsContext(bitmapImageRep: bitmap) {
                context.cgContext.scaleBy(x: scale, y: scale)
                layer.render(in: context.cgContext)
                if try usableFixture(bitmap) { rendered = bitmap }
            }
        }
        let showWindow = CommandLine.arguments.contains("--show-window")
        if let rendered, let png = rendered.representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: "/private/tmp/oneclip-annotation-fixture.png"))
            print("PASS ANNOTATION-FIXTURE nonblank own editor view rendered; no screenshot API or OS pasteboard used")
        } else if !showWindow {
            h.controller.invalidate()
            throw Failure(description: "Own editor view rendering was transparent or single-color; fixture is not verified")
        } else {
            print("UNVERIFIED ANNOTATION-FIXTURE direct rendering unavailable; own window remains available for inspection")
        }
        if showWindow {
            FileHandle.standardOutput.write(Data("ANNOTATION-FIXTURE_READY own synthetic window retained for 45 seconds\n".utf8))
            pumpApplication(application, seconds: 45)
        }
        h.controller.invalidate()
    }
}
