import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// 実画面のフレーム供給元（R16）。macOS 14 で使える `SCStream` だけを使い、
/// `SCRecordingOutput` とマイク・システム音声は使わない（D22）。OneClip自身のウィンドウは映さない。
final class ScreenCaptureFrameSource: NSObject, RecordingFrameSource, SCStreamOutput, SCStreamDelegate,
                                      @unchecked Sendable {
    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration
    private let lock = NSLock()
    private var stream: SCStream?
    private var onFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)?
    private var onStopped: (@Sendable () -> Void)?
    private var stopping = false

    private init(filter: SCContentFilter, configuration: SCStreamConfiguration) {
        self.filter = filter
        self.configuration = configuration
    }

    /// 選択範囲と計画から、自アプリを除いたディスプレイの録画ストリームを用意する。
    /// 画面の構成や権限が変わっていれば開始しない。
    @MainActor
    static func make(selection: CaptureSelection, plan: RecordingOutputPlan,
                     showsCursor: Bool = true) async throws -> ScreenCaptureFrameSource {
        guard NSApp.isProtectedDataAvailable else { throw RecordingError.permissionRequired }
        guard CGPreflightScreenCaptureAccess() else { throw RecordingError.permissionRequired }
        guard ScreenshotService.currentDisplayMatches(selection.display) else { throw RecordingError.displayChanged }
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw RecordingError.shareableContentUnavailable
        }
        guard ScreenshotService.currentDisplayMatches(selection.display) else { throw RecordingError.displayChanged }
        let snapshot = selection.display
        guard let display = content.displays.first(where: { $0.displayID == snapshot.id }),
              CGFloat(display.width) == snapshot.frame.width,
              CGFloat(display.height) == snapshot.frame.height else { throw RecordingError.displayChanged }
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        guard own.count == 1, let ownApplication = own.first else { throw RecordingError.selfApplicationMissing }
        // 失敗しても除外を外した設定や別の画面へは切り替えない。
        let filter = SCContentFilter(display: display, excludingApplications: [ownApplication], exceptingWindows: [])
        let filterScale = CGFloat(filter.pointPixelScale)
        guard filterScale.isFinite, abs(filterScale - snapshot.scale) <= 0.000_001 else {
            throw RecordingError.displayChanged
        }
        let region: RegionCapturePlan
        do { region = try RegionGeometry.plan(selection: selection, filterScale: filterScale) }
        catch { throw RecordingError.invalidSelection }
        // 縮小を選んでいない計画は、取得寸法が範囲の元px寸法と一致していなければならない。
        if plan.scaleFactor == 1 {
            guard plan.captureWidth == region.pixelWidth, plan.captureHeight == region.pixelHeight else {
                throw RecordingError.invalidSelection
            }
        }
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = region.sourceRect
        configuration.width = plan.captureWidth
        configuration.height = plan.captureHeight
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(plan.framesPerSecond))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = showsCursor
        configuration.capturesAudio = false
        configuration.queueDepth = 5
        configuration.scalesToFit = false
        configuration.ignoreShadowsDisplay = true
        configuration.ignoreShadowsSingleWindow = true
        configuration.captureResolution = .best
        return ScreenCaptureFrameSource(filter: filter, configuration: configuration)
    }

    func start(queue: DispatchQueue,
               onFrame: @escaping @Sendable (CVPixelBuffer, CMTime) -> Void,
               onStopped: @escaping @Sendable () -> Void) async throws {
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        lock.withLock {
            self.stream = stream
            self.onFrame = onFrame
            self.onStopped = onStopped
            self.stopping = false
        }
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
        } catch {
            lock.withLock { self.stream = nil; self.onFrame = nil; self.onStopped = nil }
            throw RecordingError.sourceFailed
        }
    }

    func stop() async {
        let stream: SCStream? = lock.withLock {
            stopping = true
            onFrame = nil
            onStopped = nil
            let current = self.stream
            self.stream = nil
            return current
        }
        guard let stream else { return }
        try? await stream.stopCapture()
    }

    /// ScreenCaptureKit のフレーム時刻はホスト時計で表される。
    func now() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let handler = lock.withLock({ onFrame }) else { return }
        // 画面に変化がない間は画像のないフレームが届くので、完成したフレームだけを使う。
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        handler(buffer, CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            guard !stopping else { return nil }
            return onStopped
        }
        handler?()
    }
}
