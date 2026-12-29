import AppKit
import AVFoundation
import CoreVideo
import Foundation

/// クリップ編集（R17・T17）を、合成した動画・一時フォルダ・専用のpasteboardで確かめる。
/// 実画面、利用者の保存フォルダ、共有のクリップボードには触れない。
@main
@MainActor
struct ClipEditTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(description: message) }
    }
    static func near(_ a: Double, _ b: Double, _ tolerance: Double = 0.001) -> Bool { abs(a - b) <= tolerance }

    /// 64×48、30fps、指定秒数の合成動画を、録画と同じ書き込み器で作る。
    static func makeMovie(at url: URL, seconds: Double) async throws {
        let plan = try RecordingOutputPlan.make(pixelWidth: 64, pixelHeight: 48, framesPerSecond: 30)
        let writer = try RecordingWriter(url: url, plan: plan, maximumDuration: 300)
        let frames = Int(seconds * 30)
        for index in 0..<frames {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &buffer)
            guard let buffer else { throw Failure(description: "buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                memset(base, Int32(index * 7 % 255), CVPixelBufferGetDataSize(buffer))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            // 実時間向けの入力なので、エンコーダが受け付けるまで少し待って同じフレームを渡す。
            var appended = false
            for _ in 0..<200 {
                if case .appended = writer.append(buffer, at: CMTime(value: CMTimeValue(index), timescale: 30)) {
                    appended = true
                    break
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard appended else { throw Failure(description: "append \(index)") }
        }
        _ = try await writer.finish(at: CMTime(value: CMTimeValue(frames), timescale: 30))
    }

    static func duration(_ url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    /// 再生されないのにファイルに残っているフレームの数。編集リストの範囲に入らないサンプルを数える。
    static func hiddenFrames(_ url: URL) async throws -> Int {
        guard let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else {
            throw Failure(description: "no samples in \(url.lastPathComponent)")
        }
        let ranges = try await track.load(.segments).filter { !$0.isEmpty }.map(\.timeMapping.source)
        var hidden = 0
        repeat {
            let start = cursor.presentationTimeStamp, end = CMTimeAdd(start, cursor.currentSampleDuration)
            if !ranges.contains(where: { CMTimeCompare(end, $0.start) > 0 && CMTimeCompare(start, $0.end) < 0 }) {
                hidden += 1
            }
        } while cursor.stepInDecodeOrder(byCount: 1) == 1
        return hidden
    }

    static func workingFiles(_ directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(RecordingArchive.workingPrefix) }
    }

    static func settle(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw Failure(description: "condition not reached")
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OneClip-ClipEditTests-\(UUID().uuidString)", isDirectory: true)
        let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
        let archive = RecordingArchive(directory: recordings, availableCapacity: { _ in 10 * 1_024 * 1_024 * 1_024 })
        try archive.prepareDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var groups = 0
        func pass(_ text: String) { groups += 1; print("PASS " + text) }

        // CE-01 区間の計算。
        do {
            var t = ClipTimeline(sourceDuration: 10)
            try expect(t.isOriginal && near(t.outputDuration, 10), "original")
            try expect(t.split(at: 0.05) == nil && t.split(at: 9.95) == nil, "too short to split")
            try expect(t.split(at: 4) == 1 && t.segments.count == 2, "split")
            try expect(t.split(at: 7) == 2, "split again")
            try expect(t.delete(segmentAt: 1), "delete middle")
            try expect(t.segments == [ClipSegment(start: 0, end: 4), ClipSegment(start: 7, end: 10)], "segments after delete")
            try expect(near(t.outputDuration, 7) && near(t.outputTime(forSource: 8), 5), "output mapping")
            try expect(near(t.sourceTime(forOutput: 4.5), 7.5) && near(t.outputTime(forSource: 5), 4), "source mapping / gap")
            try expect(near(t.nearestKept(5), 7) && t.segmentIndex(containing: 5) == nil, "gap snaps forward")
            try expect(near(t.sourceTime(forOutput: 4), 7) && t.segmentIndex(containing: 4) == nil, "boundary maps to the next segment")
            var b = ClipTimeline(sourceDuration: 6)
            b.split(at: 3)
            try expect(b.segmentIndex(containing: 3) == 1 && b.segmentIndex(containing: 6) == 1, "boundary belongs to the later segment")
            t.setStart(-3)
            try expect(near(t.start, 0), "start clamps at 0")
            t.setStart(3.99)
            try expect(near(t.start, 3.9), "start keeps minimum length")
            t.setEnd(20)
            try expect(near(t.end, 10), "end clamps at duration")
            t.setStart(0); t.setEnd(9)
            try expect(t.delete(segmentAt: 0) && !t.delete(segmentAt: 0), "last segment is kept")
            try expect(ClipTimeline(sourceDuration: 5, segments: [ClipSegment(start: 2, end: 3),
                                                                   ClipSegment(start: 1, end: 4)]) == nil, "overlap rejected")
        }
        pass("CE-01 trim, split, delete and time mapping")

        // CE-02 Undo/Redo。
        do {
            var h = ClipEditHistory()
            let a = [ClipSegment(start: 0, end: 1)], b = [ClipSegment(start: 0, end: 2)], c = [ClipSegment(start: 0, end: 3)]
            h.record(a)
            try expect(h.undo(current: b) == a && h.redo(current: a) == b, "undo then redo")
            h.record(b)
            try expect(!h.canRedo, "new edit clears redo")
            for i in 0..<150 { h.record([ClipSegment(start: 0, end: Double(i + 1))]) }
            try expect(h.undoStack.count == ClipEditHistory.limit, "history is bounded")
            _ = c
        }
        pass("CE-02 undo, redo and the history limit")

        let source = recordings.appendingPathComponent("OneClip-Recording-test.mp4")
        try await makeMovie(at: source, seconds: 3)
        let originalSize = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int
        let keyframes = try await ClipExporter.keyframeTimes(asset: AVURLAsset(url: source))
        try expect(keyframes.count >= 3 && near(keyframes[0], 0, 0.01), "keyframes \(keyframes)")
        try expect(keyframes.contains { near($0, 1, 0.05) } && keyframes.contains { near($0, 2, 0.05) }, "one per second")
        pass("CE-03 the synthetic recording has a keyframe every second")

        // CE-04 キーフレームで始まる区間は再エンコードしない。
        do {
            let segments = [ClipSegment(start: 0, end: 2)]
            let output = try await ClipExportJob().run(source: source, segments: segments, keyframes: keyframes,
                                                       archive: archive, minimumFreeBytes: 0)
            try expect(output.mode == .passthrough, "passthrough")
            try expect(output.url.lastPathComponent.hasPrefix(RecordingArchive.clipPrefix), "clip name")
            let length = try await duration(output.url)
            try expect(near(length, 2, 0.1), "duration 2s \(length)")
            let hidden = try await hiddenFrames(output.url)
            try expect(hidden == 0, "trimmed tail is not in the file: \(hidden) hidden frames")
        }
        pass("CE-04 a trimmed tail is written without re-encoding")

        // CE-05 途中から始まる区間は再エンコードし、区間の合計の長さになる。
        do {
            let segments = [ClipSegment(start: 0.5, end: 1.2), ClipSegment(start: 1.8, end: 2.6)]
            try expect(ClipExporter.mode(for: segments, keyframes: keyframes) == .reencode, "reencode chosen")
            let output = try await ClipExportJob().run(source: source, segments: segments, keyframes: keyframes,
                                                       archive: archive, minimumFreeBytes: 0)
            let length = try await duration(output.url)
            try expect(near(length, 1.5, 0.1), "duration 1.5s \(length)")
            // 切り取った部分の映像は、再生されない形でもファイルに残さない。
            let hidden = try await hiddenFrames(output.url)
            try expect(hidden == 0, "removed parts are not in the file: \(hidden) hidden frames")
            let size = try FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int
            try expect(size == originalSize, "original untouched")
            try expect(workingFiles(recordings).isEmpty, "no working files")
        }
        pass("CE-05 split segments are joined, and the original recording is kept")

        // CE-06 取消と空き容量。
        do {
            let job = ClipExportJob()
            job.cancel()
            do {
                _ = try await job.run(source: source, segments: [ClipSegment(start: 0.5, end: 2.5)],
                                      keyframes: keyframes, archive: archive, minimumFreeBytes: 0)
                throw Failure(description: "cancelled export succeeded")
            } catch ClipExportError.cancelled {}
            try expect(workingFiles(recordings).isEmpty, "cancelled export leaves nothing")
            let full = RecordingArchive(directory: recordings, availableCapacity: { _ in 1 })
            do {
                _ = try await ClipExportJob().run(source: source, segments: [ClipSegment(start: 0, end: 1)],
                                                  keyframes: keyframes, archive: full, minimumFreeBytes: 1_024)
                throw Failure(description: "export without space succeeded")
            } catch ClipExportError.insufficientSpace {}
        }
        pass("CE-06 cancelled and out-of-space exports leave no files")

        // CE-07 縮小画像の予算。
        do {
            let images = await ClipEditorController.makeThumbnails(url: source, duration: 3)
            try expect(!images.isEmpty && images.count <= ClipEditorController.thumbnailCount, "count \(images.count)")
            try expect(images.allSatisfy { $0.width <= 160 && $0.height <= 90 }, "size budget")
        }
        pass("CE-07 timeline thumbnails stay within the budget")

        // CE-08 編集画面の状態（ウィンドウなし・専用pasteboard）。
        do {
            let board = NSPasteboard(name: NSPasteboard.Name("OneClip-ClipEditTests-\(UUID().uuidString)"))
            defer { board.releaseGlobally() }
            var copyWorks = true
            var confirmAnswer = false
            var confirmAsked = 0
            let editor = ClipEditorController(services: .init(
                archive: archive, minimumFreeBytes: 0,
                copyFile: { url in
                    guard copyWorks else { return false }
                    board.clearContents()
                    return board.writeObjects([url as NSURL])
                },
                confirmDiscard: { confirmAsked += 1; return confirmAnswer },
                showsWindow: false))
            let opened = await editor.open(url: source)
            try expect(opened, "opened")
            try expect(!editor.isDirty && editor.canEdit, "clean after open")
            try expect(editor.confirmDiscard() && confirmAsked == 0, "clean editor closes without asking")
            // 1キー操作は物理キーの番号で扱う（矢印の function フラグ、Delete の U+007F に左右されない）。
            editor.seek(to: 1.0)
            try expect(editor.handleKey(keyCode: 124, modifiers: [.function, .numericPad]) && near(editor.playhead, 1 + 1.0 / 30, 0.01),
                       "right arrow with real flags")
            try expect(editor.handleKey(keyCode: 123, modifiers: [.shift, .function, .numericPad]) && near(editor.playhead, 1.0 / 30, 0.01),
                       "shift-left steps a second")
            try expect(!editor.handleKey(keyCode: 1, modifiers: .command) && !editor.handleKey(keyCode: 0, modifiers: []),
                       "command keys and other keys are left alone")
            editor.seek(to: 1.0)
            try expect(editor.handleKey(keyCode: 1, modifiers: []) && editor.timeline?.segments.count == 2, "S splits")
            try expect(editor.handleKey(keyCode: 51, modifiers: []) && editor.timeline?.segments == [ClipSegment(start: 0, end: 1)],
                       "Delete removes the later segment")
            try expect(editor.handleKey(keyCode: 6, modifiers: .command) && editor.timeline?.segments.count == 2, "command-Z undoes")
            try expect(editor.handleKey(keyCode: 6, modifiers: [.command, .shift]) && editor.timeline?.segments.count == 1,
                       "shift-command-Z redoes")
            editor.undo(); editor.undo()
            try expect(!editor.isDirty, "back to original")
            editor.seek(to: 1.5)
            editor.splitAtPlayhead()
            try expect(editor.timeline?.segments.count == 2 && editor.isDirty, "split is dirty")
            editor.undo()
            try expect(!editor.isDirty && editor.history.canRedo, "undo returns to original")
            editor.redo()
            editor.deleteSelected()
            try expect(editor.timeline?.segments == [ClipSegment(start: 0, end: 1.5)], "second segment deleted")
            try expect(!editor.confirmDiscard() && confirmAsked == 1, "dirty close asks, default stays")

            editor.saveAndCopy()
            try expect(editor.isExporting && !editor.canEdit, "exporting")
            try expect(!editor.confirmDiscard() && confirmAsked == 1, "cannot close while exporting")
            try await settle { !editor.isExporting }
            let saved = try editor.lastExportURL.unwrap("export url: \(editor.statusText)")
            let copied = board.readObjects(forClasses: [NSURL.self]) as? [URL]
            try expect(copied == [saved], "file URL copied to the board")
            try expect(!editor.isDirty && editor.statusText.contains("保存してコピーしました"), "saved state")
            let pasteboardRevision = board.changeCount
            editor.setStartDraft(0.25)
            editor.copyAgain()
            try expect(!editor.canCopyAgain && board.changeCount == pasteboardRevision, "draft copied a stale video")
            editor.commitDraft()
            try expect(!editor.canCopyAgain && editor.statusText.contains("まだ保存"), "changed video offered old output")
            editor.undo()
            try expect(editor.canCopyAgain, "undo to exported segments lost retry")
            let reopened = await editor.open(url: saved)
            try expect(reopened && !editor.canCopyAgain && editor.lastExportURL == saved, "reopen reused another document")
            editor.copyAgain()
            try expect(board.changeCount == pasteboardRevision, "cross-document copy")
            let savedLength = try await duration(saved)
            try expect(near(savedLength, 1.5, 0.1), "exported length \(savedLength)")

            // 保存できてもコピーに失敗したら、分けて伝える。
            copyWorks = false
            editor.setEnd(1.0)
            editor.saveAndCopy()
            try await settle { !editor.isExporting }
            try expect(editor.statusText.contains("コピーできませんでした") && editor.lastExportURL != saved,
                       "copy failure is reported separately")
            try expect(editor.copyFailed && editor.canCopyAgain, "copy can be retried")
            let second = editor.lastExportURL
            let filesBefore = try FileManager.default.contentsOfDirectory(atPath: recordings.path).count
            copyWorks = true
            editor.copyAgain()
            let retried = board.readObjects(forClasses: [NSURL.self]) as? [URL]
            try expect(!editor.copyFailed && retried == [second!] && editor.statusText.hasPrefix("コピーしました"),
                       "copy-only retry reuses the saved file")
            try expect(try FileManager.default.contentsOfDirectory(atPath: recordings.path).count == filesBefore,
                       "retry writes no new file")
            try FileManager.default.removeItem(at: second!)
            editor.copyAgain()
            try expect(!editor.canCopyAgain && editor.statusText.contains("見つかりません"), "missing file is explained")
            copyWorks = false

            // 取り消した書き出しの遅い結果は採用しない。
            editor.setStart(0.3)
            let before = editor.lastExportURL
            editor.saveAndCopy()
            editor.cancelExport()
            try expect(!editor.isExporting && editor.isDirty, "cancelled, still dirty")
            try await Task.sleep(nanoseconds: 1_500_000_000)
            try expect(editor.lastExportURL == before && editor.isDirty, "stale result ignored")
            try expect(workingFiles(recordings).isEmpty, "cancelled export removed its working file")

            confirmAnswer = true
            try expect(editor.requestClose() && !editor.isOpen && editor.timeline == nil, "discard and close")
            try expect(!editor.history.canUndo, "history is not kept after closing")
            var failures: [String] = []
            editor.onReadFailure = { failures.append($0) }
            let missing = await editor.open(url: source.deletingLastPathComponent().appendingPathComponent("missing.mp4"))
            try expect(!missing && failures == [ClipExportError.unreadable.message] && !editor.isOpen
                && !editor.copyFailed && !editor.canCopyAgain, "failure recovery on an unreadable recording")
            try expect(FileManager.default.fileExists(atPath: source.path), "original kept after closing")
        }
        pass("CE-08 editor: dirty close, export lock, copy result, cancellation and stale results")
        print("PASS \(groups) clip edit groups; synthetic movies, temporary folders and a private pasteboard only")
    }
}

extension Optional {
    func unwrap(_ what: String) throws -> Wrapped {
        guard let value = self else { throw ClipEditTests.Failure(description: "missing \(what)") }
        return value
    }
}
