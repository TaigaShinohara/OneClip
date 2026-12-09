import CoreMedia
import CoreVideo
import Foundation

/// フレームの供給元。実画面は `ScreenCaptureFrameSource`、試験は合成フレームを使う。
/// `onFrame` は `queue` の上で呼ばれ、フレームの時刻は `now()` と同じ時計で表す。
protocol RecordingFrameSource: AnyObject, Sendable {
    func start(queue: DispatchQueue,
               onFrame: @escaping @Sendable (CVPixelBuffer, CMTime) -> Void,
               onStopped: @escaping @Sendable () -> Void) async throws
    func stop() async
    func now() -> CMTime
}

struct RecordingResult: Equatable, Sendable {
    let url: URL
    let duration: Double
    let reason: RecordingStopReason
    let width: Int
    let height: Int
}

enum RecordingPhase: Equatable, Sendable { case idle, starting, recording, finalizing }

/// 録画1本の開始・停止・確定を受け持つ（R16・D22）。UIや他の撮影との排他は呼び出し側（P2）が行う。
/// 停止の理由に関わらず、それまでの録画を確定して残す。確定できなかった作業ファイルは削除する。
@MainActor
final class ScreenRecorder {
    private(set) var phase: RecordingPhase = .idle
    private(set) var startedAt: Date?
    private let archive: RecordingArchive
    private let limits: RecordingLimits
    private let queue = DispatchQueue(label: "OneClip.recording", qos: .userInitiated)
    private var source: RecordingFrameSource?
    private var writer: RecordingWriter?
    private var workingFile: URL?
    private var plan: RecordingOutputPlan?
    private var monitor: Task<Void, Never>?
    private var stopReason: RecordingStopReason?
    private var onFinish: (@MainActor (Result<RecordingResult, RecordingError>) -> Void)?

    init(archive: RecordingArchive = RecordingArchive(), limits: RecordingLimits = .init()) {
        self.archive = archive
        self.limits = limits
    }

    /// 開始できたら戻る。結果は停止・確定の後に `onFinish` で一度だけ届く。
    func start(source: RecordingFrameSource, plan: RecordingOutputPlan,
               onFinish: @escaping @MainActor (Result<RecordingResult, RecordingError>) -> Void) async throws {
        guard phase == .idle else { throw RecordingError.busy }
        phase = .starting
        do {
            guard let free = archive.availableBytes(), free >= limits.minimumFreeBytesToStart else {
                throw RecordingError.insufficientSpace
            }
            let url: URL
            do { url = try archive.makeWorkingFileURL() } catch let error as RecordingArchive.ArchiveError {
                throw error == .notPermitted ? RecordingError.notPermitted : RecordingError.archiveUnavailable
            }
            workingFile = url
            let writer = try RecordingWriter(url: url, plan: plan, maximumDuration: limits.maximumDuration)
            self.writer = writer
            self.plan = plan
            self.source = source
            self.onFinish = onFinish
            stopReason = nil
            let limitReached: @Sendable () -> Void = { [weak self] in
                Task { @MainActor in self?.requestStop(.durationLimit) }
            }
            let stopped: @Sendable () -> Void = { [weak self] in
                Task { @MainActor in self?.requestStop(.sourceStopped) }
            }
            try await source.start(queue: queue, onFrame: { buffer, time in
                // `queue` の上だけで writer を触る。
                if writer.append(buffer, at: time) == .beyondLimit { limitReached() }
            }, onStopped: stopped)
            guard phase == .starting else { throw RecordingError.cancelled }
            phase = .recording
            startedAt = Date()
            startMonitor()
        } catch {
            await abandon()
            throw (error as? RecordingError) ?? .sourceFailed
        }
    }

    /// 停止を求める。最初の理由だけを採用し、二重の停止はしない。
    func requestStop(_ reason: RecordingStopReason = .user) {
        guard phase == .recording, stopReason == nil else { return }
        stopReason = reason
        phase = .finalizing
        Task { await finalize(reason) }
    }

    /// 録画を残さずに破棄する（開始直後に取り消された場合だけ使う）。結果は届けない。
    func discard() async {
        guard phase == .recording || phase == .starting else { return }
        onFinish = nil
        await abandon()
    }

    /// ロック・スリープ・画面構成の変更など（D06）。それまでの録画を確定して残す（D22）。
    func environmentDidChange() { requestStop(.environmentChanged) }

    private func startMonitor() {
        let interval = limits.freeSpaceCheckInterval
        let maximum = limits.maximumDuration
        let minimumFree = limits.minimumFreeBytesWhileRecording
        let archive = archive
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(max(0.05, min(interval, 1)) * 1_000_000_000))
                guard let self, self.phase == .recording else { return }
                if let free = archive.availableBytes(), free < minimumFree {
                    self.requestStop(.diskSpace)
                    return
                }
                // フレームが届かない静止画面でも、最長時間で止める。
                if let startedAt = self.startedAt, Date().timeIntervalSince(startedAt) >= maximum + 0.5 {
                    self.requestStop(.durationLimit)
                    return
                }
            }
        }
    }

    private func finalize(_ reason: RecordingStopReason) async {
        monitor?.cancel()
        monitor = nil
        guard let source, let writer, let workingFile, let plan else {
            deliver(.failure(.writerFailed))
            return
        }
        await source.stop()
        let stopTime = source.now()
        // source.stop の後は新しいフレームが届かない。キューに残った処理を終えてから確定する。
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { continuation.resume() }
        }
        let duration: Double
        do {
            duration = try await writer.finish(at: stopTime)
        } catch {
            archive.discard(workingFile: workingFile)
            deliver(.failure((error as? RecordingError) ?? .writerFailed))
            return
        }
        do {
            let url = try archive.publish(workingFile: workingFile)
            deliver(.success(RecordingResult(url: url, duration: duration, reason: reason,
                                             width: plan.encodedWidth, height: plan.encodedHeight)))
        } catch {
            archive.discard(workingFile: workingFile)
            deliver(.failure(.archiveUnavailable))
        }
    }

    private func abandon() async {
        monitor?.cancel()
        monitor = nil
        if let source { await source.stop() }
        if let writer { queue.sync { writer.cancel() } }
        if let workingFile { archive.discard(workingFile: workingFile) }
        reset()
    }

    private func deliver(_ result: Result<RecordingResult, RecordingError>) {
        let callback = onFinish
        reset()
        callback?(result)
    }

    private func reset() {
        source = nil
        writer = nil
        workingFile = nil
        plan = nil
        onFinish = nil
        startedAt = nil
        stopReason = nil
        phase = .idle
    }
}
