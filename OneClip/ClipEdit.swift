import AVFoundation
import CoreGraphics
import Foundation

/// 元の録画の中で残す範囲（秒、元の録画の時刻）。
struct ClipSegment: Equatable, Sendable {
    var start: Double
    var end: Double
    var duration: Double { end - start }
}

/// クリップ編集（R17・D23）の区間。元の録画の時間軸の上に、残す区間を並べる。
/// 区間の間は削除した部分で、始点・終点の調整で取り戻せる。元の録画は変更しない。
struct ClipTimeline: Equatable, Sendable {
    /// 分割・調整で作れる区間の最短の長さ（秒）。
    static let minimumSegment = 0.1

    let sourceDuration: Double
    private(set) var segments: [ClipSegment]

    init(sourceDuration: Double) {
        self.sourceDuration = max(0, sourceDuration)
        segments = [ClipSegment(start: 0, end: self.sourceDuration)]
    }

    init?(sourceDuration: Double, segments: [ClipSegment]) {
        self.init(sourceDuration: sourceDuration)
        guard Self.isValid(segments, duration: self.sourceDuration) else { return nil }
        self.segments = segments
    }

    static func isValid(_ segments: [ClipSegment], duration: Double) -> Bool {
        guard !segments.isEmpty else { return false }
        var previousEnd = 0.0
        for segment in segments {
            guard segment.start >= previousEnd - 1e-9, segment.end <= duration + 1e-9,
                  segment.duration >= minimumSegment - 1e-9 else { return false }
            previousEnd = segment.end
        }
        return true
    }

    /// 編集していない（元の録画のまま）。
    var isOriginal: Bool { segments == [ClipSegment(start: 0, end: sourceDuration)] }
    var outputDuration: Double { segments.reduce(0) { $0 + $1.duration } }
    var start: Double { segments.first?.start ?? 0 }
    var end: Double { segments.last?.end ?? 0 }

    /// 元の時刻を含む区間。削除した部分なら nil。
    /// 区間の境目は後ろの区間に含める（分割した直後は後半が選ばれる）。最後の区間だけ終わりを含む。
    func segmentIndex(containing time: Double) -> Int? {
        segments.indices.first { index in
            let segment = segments[index]
            guard time >= segment.start - 1e-9 else { return false }
            return index == segments.count - 1 ? time <= segment.end + 1e-9 : time < segment.end - 1e-9
        }
    }

    /// 元の時刻を、残す区間の中の最も近い時刻へ寄せる（削除した部分は次の区間の始めへ）。
    func nearestKept(_ time: Double) -> Double {
        if segmentIndex(containing: time) != nil { return time }
        if let next = segments.first(where: { $0.start > time }) { return next.start }
        return end
    }

    /// 元の時刻 → 書き出す動画の時刻。削除した部分は次の区間の始まりとして扱う。
    func outputTime(forSource time: Double) -> Double {
        var elapsed = 0.0
        for segment in segments {
            if time < segment.start { return elapsed }
            if time <= segment.end { return elapsed + (time - segment.start) }
            elapsed += segment.duration
        }
        return elapsed
    }

    /// 書き出す動画の時刻 → 元の時刻。
    func sourceTime(forOutput time: Double) -> Double {
        var remaining = max(0, time)
        for (index, segment) in segments.enumerated() {
            if remaining < segment.duration - 1e-9 || index == segments.count - 1 {
                return min(segment.start + remaining, segment.end)
            }
            remaining -= segment.duration
        }
        return end
    }

    /// 始点（最初の区間の始まり）を動かす。前は録画の先頭まで、後ろは区間の最短の長さまで。
    @discardableResult
    mutating func setStart(_ time: Double) -> Bool {
        guard var first = segments.first else { return false }
        let value = min(max(0, time), first.end - Self.minimumSegment)
        guard abs(value - first.start) > 1e-9 else { return false }
        first.start = value
        segments[0] = first
        return true
    }

    /// 終点（最後の区間の終わり）を動かす。
    @discardableResult
    mutating func setEnd(_ time: Double) -> Bool {
        guard var last = segments.last else { return false }
        let value = max(min(sourceDuration, time), last.start + Self.minimumSegment)
        guard abs(value - last.end) > 1e-9 else { return false }
        last.end = value
        segments[segments.count - 1] = last
        return true
    }

    /// 再生位置で区間を二つに分ける。両側が最短の長さに満たない位置では分けない。
    @discardableResult
    mutating func split(at time: Double) -> Int? {
        guard let index = segmentIndex(containing: time) else { return nil }
        let segment = segments[index]
        guard time - segment.start >= Self.minimumSegment - 1e-9,
              segment.end - time >= Self.minimumSegment - 1e-9 else { return nil }
        segments[index] = ClipSegment(start: segment.start, end: time)
        segments.insert(ClipSegment(start: time, end: segment.end), at: index + 1)
        return index + 1
    }

    /// 区間を削除する。最後の一つは消さない。
    @discardableResult
    mutating func delete(segmentAt index: Int) -> Bool {
        guard segments.indices.contains(index), segments.count > 1 else { return false }
        segments.remove(at: index)
        return true
    }
}

/// 区間の Undo/Redo。編集画面を閉じたら残さない（D23）。
struct ClipEditHistory: Sendable {
    static let limit = 100
    private(set) var undoStack: [[ClipSegment]] = []
    private(set) var redoStack: [[ClipSegment]] = []
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    mutating func record(_ previous: [ClipSegment]) {
        undoStack.append(previous)
        if undoStack.count > Self.limit { undoStack.removeFirst(undoStack.count - Self.limit) }
        redoStack.removeAll()
    }

    mutating func undo(current: [ClipSegment]) -> [ClipSegment]? {
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(current)
        return previous
    }

    mutating func redo(current: [ClipSegment]) -> [ClipSegment]? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(current)
        return next
    }

    mutating func reset() { undoStack.removeAll(); redoStack.removeAll() }
}

enum ClipExportError: Error, Equatable, Sendable {
    case unreadable, insufficientSpace, archiveUnavailable, failed, cancelled

    var message: String {
        switch self {
        case .unreadable: return "元の録画を読み込めません。保存フォルダのファイルを確認してください"
        case .insufficientSpace: return "空き容量が足りないため、書き出せません（1GB以上が必要です）"
        case .archiveUnavailable: return "書き出した動画を保存できませんでした"
        case .failed: return "動画を書き出せませんでした。元の録画は残っています"
        case .cancelled: return "書き出しを取り消しました"
        }
    }
}

/// 書き出しの方式。区間の始まりがすべてキーフレームなら再エンコードしない（D23）。
enum ClipExportMode: Equatable, Sendable { case passthrough, reencode }

/// 元の録画から区間をつないだ動画を作り、別のMP4として保存する（R17）。元の録画には触れない。
enum ClipExporter {
    static let timescale: CMTimeScale = 600

    static func cmTime(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: timescale) }

    /// 再生と書き出しに使う、区間をつないだ合成。
    static func composition(asset: AVAsset, segments: [ClipSegment]) async throws -> AVMutableComposition {
        guard let source = try await asset.loadTracks(withMediaType: .video).first else {
            throw ClipExportError.unreadable
        }
        let transform = try await source.load(.preferredTransform)
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video,
                                                      preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw ClipExportError.failed
        }
        track.preferredTransform = transform
        var cursor = CMTime.zero
        for segment in segments {
            let range = CMTimeRange(start: cmTime(segment.start), end: cmTime(segment.end))
            do { try track.insertTimeRange(range, of: source, at: cursor) } catch { throw ClipExportError.failed }
            cursor = CMTimeAdd(cursor, range.duration)
        }
        return composition
    }

    /// 各フレームを描き直させる指定。これがないと、画質優先のプリセットでも元の圧縮データがそのまま写され、
    /// 切り取った部分の映像（直前のキーフレームから始点まで）が、再生されないだけでファイルに残ることがある。
    static func renderingComposition(for composition: AVMutableComposition) async throws -> AVMutableVideoComposition {
        let video = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: composition)
        video.frameDuration = CMTime(value: 1, timescale: 30)
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return video
    }

    /// 元の録画のキーフレームの時刻（秒）。圧縮したまま読み、画面の内容は展開しない。
    static func keyframeTimes(asset: AVAsset) async throws -> [Double] {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw ClipExportError.unreadable
        }
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw ClipExportError.unreadable }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ClipExportError.unreadable }
        reader.add(output)
        guard reader.startReading() else { throw ClipExportError.unreadable }
        var times: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            var sync = true
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[CFString: Any]], let first = attachments.first,
               let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
                sync = !notSync
            }
            if sync { times.append(CMSampleBufferGetPresentationTimeStamp(sample).seconds) }
        }
        reader.cancelReading()
        return times
    }

    /// 区間の始まりがすべてキーフレームに一致すれば、再エンコードせずに書き出せる。
    static func mode(for segments: [ClipSegment], keyframes: [Double]) -> ClipExportMode {
        let tolerance = 0.5 / Double(timescale)
        let aligned = segments.allSatisfy { segment in
            keyframes.contains { abs($0 - segment.start) <= tolerance }
        }
        return aligned ? .passthrough : .reencode
    }
}

/// 書き出しの一回分。取消すると AVAssetExportSession を止め、作業ファイルを消す。
final class ClipExportJob: @unchecked Sendable {
    private let lock = NSLock()
    private var session: AVAssetExportSession?
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let current: AVAssetExportSession? = lock.withLock {
            cancelled = true
            return session
        }
        current?.cancelExport()
    }

    /// 書き出して公開名のMP4を返す。失敗・取消では作業ファイルを残さない。
    func run(source: URL, segments: [ClipSegment], keyframes: [Double], archive: RecordingArchive,
             minimumFreeBytes: Int64) async throws -> (url: URL, mode: ClipExportMode) {
        if let free = archive.availableBytes(), free < minimumFreeBytes { throw ClipExportError.insufficientSpace }
        let asset = AVURLAsset(url: source)
        let composition = try await ClipExporter.composition(asset: asset, segments: segments)
        let mode = ClipExporter.mode(for: segments, keyframes: keyframes)
        let preset = mode == .passthrough ? AVAssetExportPresetPassthrough : AVAssetExportPresetHighestQuality
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw ClipExportError.failed
        }
        let working: URL
        do { working = try archive.makeWorkingFileURL() } catch { throw ClipExportError.archiveUnavailable }
        session.outputURL = working
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true
        if mode == .reencode {
            do { session.videoComposition = try await ClipExporter.renderingComposition(for: composition) } catch {
                archive.discard(workingFile: working)
                throw ClipExportError.failed
            }
        }
        let started: Bool = lock.withLock {
            guard !cancelled else { return false }
            self.session = session
            return true
        }
        guard started else { archive.discard(workingFile: working); throw ClipExportError.cancelled }
        let box = SessionBox(session)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            box.session.exportAsynchronously { continuation.resume() }
        }
        lock.withLock { self.session = nil }
        guard box.session.status == .completed, !isCancelled else {
            archive.discard(workingFile: working)
            throw isCancelled || box.session.status == .cancelled ? ClipExportError.cancelled : ClipExportError.failed
        }
        do {
            return (try archive.publish(workingFile: working, prefix: RecordingArchive.clipPrefix), mode)
        } catch {
            archive.discard(workingFile: working)
            throw ClipExportError.archiveUnavailable
        }
    }

    private final class SessionBox: @unchecked Sendable {
        let session: AVAssetExportSession
        init(_ session: AVAssetExportSession) { self.session = session }
    }
}
