import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Foundation

/// 合成した単色フレームと一時ディレクトリだけを使う。実画面、画面収録の許可、
/// クリップボード、利用者の保存フォルダには触れない（T16）。
@main
@MainActor
struct RecordingEngineTests {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(description: message) }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OneClip-RecordingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var groups = 0
        func pass(_ text: String) { groups += 1; print("PASS " + text) }

        try testPlans(); pass("REC-01 even sizes pass through, odd sizes pad, oversize asks before downscaling")
        try testArchive(root); pass("REC-02 working files stay hidden, publish is exclusive, stale cleanup is bounded")
        try await testUserStop(root); pass("REC-03 user stop writes an MP4 with real-time duration and no audio")
        try await testPadding(root); pass("REC-04 odd capture sizes keep content and add a dark edge")
        try await testDurationLimit(root); pass("REC-05 maximum duration stops and keeps the recording")
        try await testDiskSpace(root); pass("REC-06 low space refuses to start and stops while recording")
        try await testEnvironment(root); pass("REC-07 environment change stops and keeps the recording")
        try await testNoFrames(root); pass("REC-08 a recording without frames fails and leaves no working file")
        try await testBusyAndSourceStop(root); pass("REC-09 a second start is busy; a stopped source finalizes once")
        try await testStartFailure(root); pass("REC-10 a failed source start removes the working file")
        print("PASS \(groups) recording groups; synthetic frames and temporary files only")
    }

    // MARK: - Plans

    static func testPlans() throws {
        let even = try RecordingOutputPlan.make(pixelWidth: 1_280, pixelHeight: 720)
        try expect(even.captureWidth == 1_280 && even.encodedHeight == 720 && !even.isPadded && even.scaleFactor == 1,
                   "even size should pass through")
        let odd = try RecordingOutputPlan.make(pixelWidth: 63, pixelHeight: 47)
        try expect(odd.captureWidth == 63 && odd.encodedWidth == 64 && odd.encodedHeight == 48 && odd.isPadded,
                   "odd size should pad by one pixel")
        try expect(odd.averageBitRate == RecordingOutputPlan.minimumBitRate, "tiny plans use the minimum bit rate")
        let big = try RecordingOutputPlan.make(pixelWidth: 3_840, pixelHeight: 2_160)
        try expect(big.averageBitRate == Int((3_840.0 * 2_160 * 30 * 0.12).rounded())
                   && big.averageBitRate <= RecordingOutputPlan.maximumBitRate, "bit rate follows pixels")
        try expect(RecordingOutputPlan.bitRate(width: 4_096, height: 4_096, framesPerSecond: 60)
                   == RecordingOutputPlan.maximumBitRate, "bit rate is capped")
        do {
            _ = try RecordingOutputPlan.make(pixelWidth: 5_120, pixelHeight: 2_880)
            throw Failure(description: "5K must not be silently accepted")
        } catch RecordingPlanError.requiresDownscale(let factor) {
            try expect(factor > 0 && factor < 1, "downscale factor should be in (0, 1)")
        }
        let scaled = try RecordingOutputPlan.make(pixelWidth: 5_120, pixelHeight: 2_880, allowDownscale: true)
        try expect(scaled.encodedWidth % 2 == 0 && scaled.encodedHeight % 2 == 0 && !scaled.isPadded,
                   "downscaled sizes are even")
        try expect(RecordingOutputPlan.fits(width: scaled.encodedWidth, height: scaled.encodedHeight,
                                            encoder: .init()), "downscaled size fits the encoder")
        let ratio = Double(scaled.captureWidth) / Double(scaled.captureHeight)
        try expect(abs(ratio - 16.0 / 9.0) < 0.01, "aspect ratio is kept")
        // 面積の上限ちょうどで、余白を足すと超える場合も無断で通さない。
        let limits = RecordingEncoderLimits(maximumWidth: 100, maximumHeight: 100, maximumPixels: 99 * 99)
        do {
            _ = try RecordingOutputPlan.make(pixelWidth: 99, pixelHeight: 99, encoder: limits)
            throw Failure(description: "padding over the pixel limit must ask first")
        } catch RecordingPlanError.requiresDownscale { }
        for (w, h) in [(0, 10), (10, 1), (-4, 4)] {
            do { _ = try RecordingOutputPlan.make(pixelWidth: w, pixelHeight: h); throw Failure(description: "invalid") }
            catch RecordingPlanError.invalidSize { }
        }
    }

    // MARK: - Archive

    static func testArchive(_ root: URL) throws {
        let folder = root.appendingPathComponent("archive/Recordings", isDirectory: true)
        let archive = RecordingArchive(directory: folder, availableCapacity: { _ in 10 })
        let working = try archive.makeWorkingFileURL()
        try expect(working.lastPathComponent.hasPrefix(".oneclip-rec-"), "working file is hidden")
        var info = stat()
        try expect(lstat(folder.path, &info) == 0 && info.st_mode & 0o777 == 0o700, "folder is private")
        try Data([1, 2, 3]).write(to: working)
        let published = try archive.publish(workingFile: working)
        try expect(published.lastPathComponent.hasPrefix("OneClip-Recording-") && published.pathExtension == "mp4",
                   "published name")
        try expect(lstat(published.path, &info) == 0 && info.st_mode & 0o777 == 0o600, "published file is private")
        try expect(!FileManager.default.fileExists(atPath: working.path), "working file was renamed")
        // 保存先の外や作業ファイル以外の名前は公開・削除しない。
        let outside = root.appendingPathComponent(".oneclip-rec-outside.tmp")
        try Data([1]).write(to: outside)
        do { _ = try archive.publish(workingFile: outside); throw Failure(description: "outside publish") }
        catch RecordingArchive.ArchiveError.invalidSource { }
        try expect(!archive.discard(workingFile: outside), "outside discard refused")
        try expect(!archive.discard(workingFile: published), "published file is never discarded")
        // 空の作業ファイルは公開しない。
        let empty = try archive.makeWorkingFileURL()
        FileManager.default.createFile(atPath: empty.path, contents: Data())
        do { _ = try archive.publish(workingFile: empty); throw Failure(description: "empty publish") }
        catch RecordingArchive.ArchiveError.invalidSource { }
        try expect(archive.discard(workingFile: empty), "empty working file discarded")
        // 起動前の作業ファイルだけを消す。
        let stale = try archive.makeWorkingFileURL()
        try Data([9]).write(to: stale)
        var times = [timespec(tv_sec: 1_000, tv_nsec: 0), timespec(tv_sec: 1_000, tv_nsec: 0)]
        try expect(utimensat(AT_FDCWD, stale.path, &times, 0) == 0, "set old time")
        let fresh = try archive.makeWorkingFileURL()
        try Data([8]).write(to: fresh)
        try expect(archive.removeStaleWorkingFiles(createdBefore: Date()) == 1, "only the stale file is removed")
        try expect(FileManager.default.fileExists(atPath: fresh.path)
                   && FileManager.default.fileExists(atPath: published.path), "fresh and published files remain")
        // リンク経由の保存先は拒否する。
        let real = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        let linkedParent = root.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: linkedParent, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedParent.appendingPathComponent("Recordings"),
                                                   withDestinationURL: real)
        let linked = RecordingArchive(directory: linkedParent.appendingPathComponent("Recordings"))
        do { _ = try linked.makeWorkingFileURL(); throw Failure(description: "symlinked folder accepted") }
        catch RecordingArchive.ArchiveError.invalidSource { }
    }

    // MARK: - Recorder

    final class Space: @unchecked Sendable {
        private let lock = NSLock()
        private var bytes: Int64
        init(_ bytes: Int64) { self.bytes = bytes }
        func set(_ value: Int64) { lock.withLock { bytes = value } }
        func get() -> Int64 { lock.withLock { bytes } }
    }

    final class SyntheticSource: RecordingFrameSource, @unchecked Sendable {
        let width: Int
        let height: Int
        var failStart = false
        private var queue: DispatchQueue?
        private var onFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)?
        private var onStopped: (@Sendable () -> Void)?
        private var clock = CMTime(value: 1_000, timescale: 600)
        private(set) var stopCount = 0

        init(width: Int, height: Int) { self.width = width; self.height = height }

        func start(queue: DispatchQueue, onFrame: @escaping @Sendable (CVPixelBuffer, CMTime) -> Void,
                   onStopped: @escaping @Sendable () -> Void) async throws {
            if failStart { throw RecordingError.sourceFailed }
            self.queue = queue; self.onFrame = onFrame; self.onStopped = onStopped
        }
        func stop() async { stopCount += 1; onFrame = nil; onStopped = nil }
        func now() -> CMTime { clock }

        /// 赤（BGRA）で塗ったフレームを、指定した経過時間に流す。
        func emit(at seconds: Double, blue: UInt8 = 0, green: UInt8 = 0, red: UInt8 = 220) {
            clock = CMTimeAdd(CMTime(value: 1_000, timescale: 600), CMTime(seconds: seconds, preferredTimescale: 600))
            guard let queue, let onFrame else { return }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &buffer)
            guard let buffer else { return }
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height {
                for x in 0..<width {
                    let p = base + y * stride + x * 4
                    p[0] = blue; p[1] = green; p[2] = red; p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let time = clock
            nonisolated(unsafe) let frame = buffer
            queue.sync { onFrame(frame, time) }
        }

        func advance(to seconds: Double) {
            clock = CMTimeAdd(CMTime(value: 1_000, timescale: 600), CMTime(seconds: seconds, preferredTimescale: 600))
        }

        func failMidway() { onStopped?() }
    }

    static func archive(_ root: URL, _ space: Space) -> RecordingArchive {
        RecordingArchive(directory: root.appendingPathComponent("rec-\(UUID().uuidString)/Recordings", isDirectory: true),
                         availableCapacity: { _ in space.get() })
    }

    static let plenty: Int64 = 10 * 1_024 * 1_024 * 1_024

    final class Outcome {
        var result: Result<RecordingResult, RecordingError>?
    }

    static func waitFor(_ outcome: Outcome) async throws -> Result<RecordingResult, RecordingError> {
        for _ in 0..<400 {
            if let result = outcome.result { return result }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw Failure(description: "recording did not finish")
    }

    static func record(_ root: URL, width: Int = 64, height: Int = 48, limits: RecordingLimits = .init(),
                       space: Space = Space(plenty), frames: Int, stop: RecordingStopReason? = .user,
                       stopAt: Double? = nil) async throws -> (Result<RecordingResult, RecordingError>, RecordingArchive) {
        let archive = archive(root, space)
        let recorder = ScreenRecorder(archive: archive, limits: limits)
        let source = SyntheticSource(width: width, height: height)
        let plan = try RecordingOutputPlan.make(pixelWidth: width, pixelHeight: height)
        let outcome = Outcome()
        try await recorder.start(source: source, plan: plan) { outcome.result = $0 }
        try expect(recorder.phase == .recording, "recording phase")
        for i in 0..<frames { source.emit(at: Double(i) / 30) }
        if let stopAt { source.advance(to: stopAt) }
        if let stop {
            if stop == .environmentChanged { recorder.environmentDidChange() } else { recorder.requestStop(stop) }
        }
        let result = try await waitFor(outcome)
        try expect(recorder.phase == .idle, "returns to idle")
        try expect(source.stopCount >= 1, "source stopped")
        return (result, archive)
    }

    static func workingFiles(_ archive: RecordingArchive) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: archive.directory.path)) ?? [])
            .filter { $0.hasPrefix(RecordingArchive.workingPrefix) }
    }

    static func inspect(_ url: URL) async throws -> (duration: Double, width: Int, height: Int, audio: Int) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard let track = video.first else { throw Failure(description: "no video track") }
        let size = try await track.load(.naturalSize)
        return (duration, Int(size.width), Int(size.height), audio.count)
    }

    static func testUserStop(_ root: URL) async throws {
        let (result, archive) = try await record(root, frames: 30, stopAt: 2.0)
        guard case .success(let output) = result else { throw Failure(description: "user stop failed: \(result)") }
        try expect(output.reason == .user && output.width == 64 && output.height == 48, "result metadata")
        try expect(abs(output.duration - 2.0) < 0.05, "duration follows the stop time, got \(output.duration)")
        let info = try await inspect(output.url)
        try expect(abs(info.duration - 2.0) < 0.1, "file duration \(info.duration)")
        try expect(info.width == 64 && info.height == 48 && info.audio == 0, "file size and no audio")
        try expect(workingFiles(archive).isEmpty, "no working file remains")
    }

    static func testPadding(_ root: URL) async throws {
        let (result, _) = try await record(root, width: 63, height: 47, frames: 10, stopAt: 0.5)
        guard case .success(let output) = result else { throw Failure(description: "padding failed") }
        let info = try await inspect(output.url)
        try expect(info.width == 64 && info.height == 48, "padded to even size")
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: output.url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let image = try await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600)).image
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure(description: "context")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            // CGContext の行は下から上。画像の上からの y に変換する。
            let row = image.height - 1 - y
            let p = pixels + row * image.width * 4 + x * 4
            return (Int(p[0]), Int(p[1]), Int(p[2]))
        }
        let inside = pixel(20, 20)
        try expect(inside.0 > 150 && inside.1 < 80 && inside.2 < 80, "content keeps its color: \(inside)")
        let edge = pixel(63, 20)
        try expect(edge.0 < inside.0, "right edge is the added padding: \(edge)")
    }

    static func testDurationLimit(_ root: URL) async throws {
        var limits = RecordingLimits()
        limits.maximumDuration = 1
        let (result, _) = try await record(root, limits: limits, frames: 60, stop: nil)
        guard case .success(let output) = result else { throw Failure(description: "limit failed") }
        try expect(output.reason == .durationLimit, "reason is duration limit")
        try expect(output.duration <= 1.0 + 1.0 / 30 + 0.001, "duration capped, got \(output.duration)")
        let info = try await inspect(output.url)
        try expect(info.duration <= 1.1, "file duration capped \(info.duration)")
    }

    static func testDiskSpace(_ root: URL) async throws {
        let low = Space(1_024)
        let archive = archive(root, low)
        let recorder = ScreenRecorder(archive: archive)
        do {
            try await recorder.start(source: SyntheticSource(width: 64, height: 48),
                                     plan: try RecordingOutputPlan.make(pixelWidth: 64, pixelHeight: 48)) { _ in }
            throw Failure(description: "started without space")
        } catch RecordingError.insufficientSpace { }
        try expect(recorder.phase == .idle && workingFiles(archive).isEmpty, "nothing left after refusal")

        let space = Space(plenty)
        var limits = RecordingLimits()
        limits.freeSpaceCheckInterval = 0.05
        let archive2 = Self.archive(root, space)
        let recorder2 = ScreenRecorder(archive: archive2, limits: limits)
        let source = SyntheticSource(width: 64, height: 48)
        let outcome = Outcome()
        try await recorder2.start(source: source, plan: try RecordingOutputPlan.make(pixelWidth: 64, pixelHeight: 48)) {
            outcome.result = $0
        }
        for i in 0..<5 { source.emit(at: Double(i) / 30) }
        space.set(10)
        let result = try await waitFor(outcome)
        guard case .success(let output) = result, output.reason == .diskSpace else {
            throw Failure(description: "low space during recording: \(result)")
        }
    }

    static func testEnvironment(_ root: URL) async throws {
        let (result, _) = try await record(root, frames: 10, stop: .environmentChanged, stopAt: 0.4)
        guard case .success(let output) = result else { throw Failure(description: "environment failed") }
        try expect(output.reason == .environmentChanged && FileManager.default.fileExists(atPath: output.url.path),
                   "recording is kept")
        try expect(output.reason.notice != nil && RecordingStopReason.user.notice == nil, "notices")
    }

    static func testNoFrames(_ root: URL) async throws {
        let (result, archive) = try await record(root, frames: 0)
        guard case .failure(.noFrames) = result else { throw Failure(description: "expected noFrames: \(result)") }
        try expect(workingFiles(archive).isEmpty, "working file removed")
        let published = ((try? FileManager.default.contentsOfDirectory(atPath: archive.directory.path)) ?? [])
        try expect(published.isEmpty, "nothing published")
    }

    static func testBusyAndSourceStop(_ root: URL) async throws {
        let archive = archive(root, Space(plenty))
        let recorder = ScreenRecorder(archive: archive)
        let source = SyntheticSource(width: 64, height: 48)
        let plan = try RecordingOutputPlan.make(pixelWidth: 64, pixelHeight: 48)
        let outcome = Outcome()
        var deliveries = 0
        try await recorder.start(source: source, plan: plan) { outcome.result = $0; deliveries += 1 }
        do {
            try await recorder.start(source: SyntheticSource(width: 64, height: 48), plan: plan) { _ in }
            throw Failure(description: "second start accepted")
        } catch RecordingError.busy { }
        for i in 0..<5 { source.emit(at: Double(i) / 30) }
        source.failMidway()
        let result = try await waitFor(outcome)
        recorder.requestStop(.user)
        try await Task.sleep(nanoseconds: 100_000_000)
        guard case .success(let output) = result, output.reason == .sourceStopped else {
            throw Failure(description: "source stop: \(result)")
        }
        try expect(deliveries == 1, "finish delivered once")
    }

    static func testStartFailure(_ root: URL) async throws {
        let archive = archive(root, Space(plenty))
        let recorder = ScreenRecorder(archive: archive)
        let source = SyntheticSource(width: 64, height: 48)
        source.failStart = true
        do {
            try await recorder.start(source: source, plan: try RecordingOutputPlan.make(pixelWidth: 64, pixelHeight: 48)) { _ in }
            throw Failure(description: "failed start accepted")
        } catch RecordingError.sourceFailed { }
        try expect(recorder.phase == .idle, "idle after failed start")
        try expect(workingFiles(archive).isEmpty, "working file removed after failed start: \(workingFiles(archive))")
    }
}
