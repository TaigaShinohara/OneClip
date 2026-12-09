import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

/// 1本の録画を作業ファイルへ書く。呼び出しはすべて同じ直列キューから行う（キューの外で状態を触らない）。
/// フレームはメモリに溜めず、受け取った時点でエンコーダへ渡す。
final class RecordingWriter: @unchecked Sendable {
    enum AppendResult: Equatable, Sendable {
        case appended
        /// 時刻が戻った・エンコーダが受け付けられない等で、このフレームだけを捨てた。
        case skipped
        /// 最長時間を超えたフレーム。呼び出し側は停止へ進む。
        case beyondLimit
        case failed
    }

    let plan: RecordingOutputPlan
    let maximumDuration: CMTime
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private(set) var startTime: CMTime?
    private(set) var lastTime: CMTime?
    private(set) var appendedFrames = 0
    private(set) var skippedFrames = 0
    private var finished = false

    init(url: URL, plan: RecordingOutputPlan, maximumDuration: Double) throws {
        self.plan = plan
        self.maximumDuration = CMTime(seconds: maximumDuration, preferredTimescale: 600)
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            throw RecordingError.writerFailed
        }
        writer.shouldOptimizeForNetworkUse = true
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: plan.encodedWidth,
            AVVideoHeightKey: plan.encodedHeight,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: plan.averageBitRate,
                AVVideoExpectedSourceFrameRateKey: plan.framesPerSecond,
                // 1秒ごとのキーフレーム。録画後のカット（D23）で再エンコードを避けやすくする。
                AVVideoMaxKeyFrameIntervalKey: plan.framesPerSecond,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAllowFrameReorderingKey: false,
            ],
        ]
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: plan.encodedWidth,
            kCVPixelBufferHeightKey as String: plan.encodedHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        guard writer.canAdd(input) else { throw RecordingError.writerFailed }
        writer.add(input)
        guard writer.startWriting() else { throw RecordingError.writerFailed }
    }

    /// 受け取った寸法・形式が計画と違うフレームは採用しない。
    func append(_ buffer: CVPixelBuffer, at time: CMTime) -> AppendResult {
        guard !finished, writer.status == .writing else { return .failed }
        guard time.isValid, time.isNumeric else { skippedFrames += 1; return .skipped }
        guard CVPixelBufferGetWidth(buffer) == plan.captureWidth,
              CVPixelBufferGetHeight(buffer) == plan.captureHeight,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else {
            skippedFrames += 1
            return .skipped
        }
        if let startTime {
            guard CMTimeCompare(CMTimeSubtract(time, startTime), maximumDuration) <= 0 else { return .beyondLimit }
        }
        if let lastTime, CMTimeCompare(time, lastTime) <= 0 { skippedFrames += 1; return .skipped }
        guard input.isReadyForMoreMediaData else { skippedFrames += 1; return .skipped }
        let frame: CVPixelBuffer
        if plan.isPadded {
            guard let padded = paddedCopy(of: buffer) else { skippedFrames += 1; return .skipped }
            frame = padded
        } else {
            frame = buffer
        }
        if startTime == nil {
            writer.startSession(atSourceTime: time)
            startTime = time
        }
        guard adaptor.append(frame, withPresentationTime: time) else {
            return writer.status == .failed ? .failed : .skipped
        }
        lastTime = time
        appendedFrames += 1
        return .appended
    }

    /// 録画の長さ（秒）。最後のフレームは停止した時刻まで表示し、再生時間を実時間に合わせる。
    func finish(at stopTime: CMTime) async throws -> Double {
        guard !finished else { throw RecordingError.writerFailed }
        finished = true
        guard let startTime, let lastTime, appendedFrames > 0 else {
            writer.cancelWriting()
            throw RecordingError.noFrames
        }
        let frame = CMTime(value: 1, timescale: CMTimeScale(plan.framesPerSecond))
        var end = stopTime.isValid && stopTime.isNumeric ? stopTime : CMTimeAdd(lastTime, frame)
        if CMTimeCompare(end, CMTimeAdd(lastTime, frame)) < 0 { end = CMTimeAdd(lastTime, frame) }
        let limit = CMTimeAdd(startTime, maximumDuration)
        if CMTimeCompare(end, limit) > 0 { end = CMTimeCompare(lastTime, limit) < 0 ? limit : CMTimeAdd(lastTime, frame) }
        input.markAsFinished()
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else { throw RecordingError.writerFailed }
        return CMTimeSubtract(end, startTime).seconds
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        writer.cancelWriting()
    }

    /// 奇数の辺だけ、右端・下端へ黒い余白を足す。内容は切り捨てず、拡大縮小もしない。
    private func paddedCopy(of source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(output, [])
        defer {
            CVPixelBufferUnlockBaseAddress(output, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        guard let from = CVPixelBufferGetBaseAddress(source), let to = CVPixelBufferGetBaseAddress(output) else { return nil }
        let fromStride = CVPixelBufferGetBytesPerRow(source)
        let toStride = CVPixelBufferGetBytesPerRow(output)
        let rowBytes = plan.captureWidth * 4
        guard rowBytes <= fromStride, plan.encodedWidth * 4 <= toStride else { return nil }
        for row in 0..<plan.encodedHeight {
            let target = to.advanced(by: row * toStride)
            if row < plan.captureHeight {
                memcpy(target, from.advanced(by: row * fromStride), rowBytes)
                memset(target.advanced(by: rowBytes), 0, toStride - rowBytes)
            } else {
                memset(target, 0, toStride)
            }
        }
        return output
    }
}
