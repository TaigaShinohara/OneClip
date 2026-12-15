import CoreMedia
import CoreVideo
import Foundation

/// 録画の流れ（選択・カウントダウン・録画・停止・取消・環境変化・縮小の同意）を、合成の画面と
/// 合成フレームで確かめる。実画面、画面収録の許可、利用者の保存フォルダには触れない（T16）。
@main
@MainActor
struct RecordingCoordinatorTests {
    struct Failure: Error, CustomStringConvertible { let description: String }
    static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        guard try condition() else { throw Failure(description: message) }
    }

    @MainActor final class FakeInterface: RecordingInterface {
        var selected: (@MainActor (CaptureSelection) -> Void)?
        var cancelled: (@MainActor () -> Void)?
        var selectionVisible = false
        var hud: [RecordingHUDState] = []
        var hudVisible = false
        var stop: (@MainActor () -> Void)?
        var feedback: [String] = []
        var downscaleAnswer = false
        var downscaleAsked: Double?
        var prepareAllowed = true
        var permissionVisible = false
        var permissionShown = 0

        func prepareForRecordingSelection() -> Bool { prepareAllowed }
        func showRecordingSelection(on display: CaptureDisplaySnapshot,
                                    selected: @escaping @MainActor (CaptureSelection) -> Void,
                                    cancelled: @escaping @MainActor () -> Void) {
            self.selected = selected; self.cancelled = cancelled; selectionVisible = true
        }
        func hideRecordingSelection() { selectionVisible = false }
        func showRecordingPermission() { permissionVisible = true; permissionShown += 1 }
        func hideRecordingPermission() { permissionVisible = false }
        func confirmRecordingDownscale(factor: Double) -> Bool { downscaleAsked = factor; return downscaleAnswer }
        func showRecordingHUD(selection: CaptureSelection, state: RecordingHUDState,
                              stop: @escaping @MainActor () -> Void, cancel: @escaping @MainActor () -> Void) {
            hud.append(state); hudVisible = true; self.stop = stop
        }
        func updateRecordingHUD(_ state: RecordingHUDState) { hud.append(state) }
        func hideRecordingHUD() { hudVisible = false }
        func showFeedback(_ message: String) { feedback.append(message) }
    }

    final class Source: RecordingFrameSource, @unchecked Sendable {
        let width: Int, height: Int
        private var queue: DispatchQueue?
        private var onFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)?
        private var clock = CMTime(value: 600, timescale: 600)
        private(set) var stopped = 0
        init(width: Int, height: Int) { self.width = width; self.height = height }
        func start(queue: DispatchQueue, onFrame: @escaping @Sendable (CVPixelBuffer, CMTime) -> Void,
                   onStopped: @escaping @Sendable () -> Void) async throws {
            self.queue = queue; self.onFrame = onFrame
        }
        func stop() async { stopped += 1; onFrame = nil }
        func now() -> CMTime { clock }
        func emit(frames: Int) {
            for i in 0..<frames {
                clock = CMTimeAdd(CMTime(value: 600, timescale: 600), CMTime(value: CMTimeValue(i * 20), timescale: 600))
                var buffer: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                    [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary, &buffer)
                guard let buffer, let queue, let onFrame else { return }
                let time = clock
                nonisolated(unsafe) let frame = buffer
                queue.sync { onFrame(frame, time) }
            }
        }
    }

    /// 試験が進めるまでカウントダウンを止めておく。
    @MainActor final class Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        var pending: Int { waiting.count }
        func wait() async { await withCheckedContinuation { waiting.append($0) } }
        func release() { let all = waiting; waiting = []; all.forEach { $0.resume() } }
    }

    @MainActor final class Harness {
        let interface = FakeInterface()
        let gate = Gate()
        var permission = true
        var permissionRequests = 0
        /// 「許可を求める」で許可されたことにするか。
        var grantOnRequest = false
        var sources: [Source] = []
        var plans: [RecordingOutputPlan] = []
        var sourceError: RecordingError?
        var activityChanges = 0
        var recorded: [URL] = []
        let coordinator: RecordingCoordinator
        let root: URL

        init(root: URL, display: CaptureDisplaySnapshot) {
            self.root = root
            let archive = RecordingArchive(directory: root.appendingPathComponent("r-\(UUID().uuidString)/Recordings"),
                                           availableCapacity: { _ in 10 * 1_024 * 1_024 * 1_024 })
            var services: RecordingCoordinator.Services!
            let box = Box()
            services = RecordingCoordinator.Services(
                permissionGranted: { box.harness?.permission ?? false },
                requestPermission: {
                    guard let harness = box.harness else { return }
                    harness.permissionRequests += 1
                    if harness.grantOnRequest { harness.permission = true }
                },
                displayAtPointer: { display },
                makeSource: { _, plan in
                    guard let harness = box.harness else { throw RecordingError.sourceFailed }
                    if let error = harness.sourceError { throw error }
                    harness.plans.append(plan)
                    let source = Source(width: plan.captureWidth, height: plan.captureHeight)
                    harness.sources.append(source)
                    return source
                },
                countdownTick: { await box.harness?.gate.wait() },
                now: { Date() })
            coordinator = RecordingCoordinator(interface: interface, services: services,
                                               recorder: ScreenRecorder(archive: archive))
            box.harness = self
            coordinator.activityDidChange = { [weak self] in self?.activityChanges += 1 }
            coordinator.onRecorded = { [weak self] url in self?.recorded.append(url) }
        }
        @MainActor final class Box { weak var harness: Harness? }
    }

    static func settle(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw Failure(description: "condition not reached")
    }

    static func runCountdown(_ h: Harness, ticks: Int = 3) async throws {
        for _ in 0..<ticks {
            try await settle { h.gate.pending == 1 }
            h.gate.release()
        }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OneClip-RecordingCoordinatorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let display = try CaptureDisplaySnapshot(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 600), scale: 1)
        let small = try CaptureSelection(display: display, rect: CGRect(x: 10, y: 10, width: 64, height: 48))
        var groups = 0
        func pass(_ text: String) { groups += 1; print("PASS " + text) }

        // RC-01 許可がなければ選択を出さない。
        do {
            let h = Harness(root: root, display: display)
            h.permission = false
            h.coordinator.begin()
            try expect(h.coordinator.phase == .permission && !h.interface.selectionVisible, "no selection without permission")
            try expect(h.interface.permissionVisible && h.permissionRequests == 0, "permission screen without an OS request")
            h.coordinator.cancel()
            try expect(h.coordinator.phase == .idle && !h.interface.permissionVisible, "permission screen cancelled")
            h.permission = true
            h.coordinator.externalBlocked = { true }
            h.coordinator.begin()
            try expect(h.coordinator.phase == .idle && !h.interface.selectionVisible, "blocked entry ignored")
            h.coordinator.externalBlocked = { false }
            h.interface.prepareAllowed = false
            h.coordinator.begin()
            try expect(h.coordinator.phase == .idle, "selection refused by the interface")
        }
        pass("RC-01 permission, other captures and blocking UI prevent starting")

        // RC-02 通常の流れ。
        do {
            let h = Harness(root: root, display: display)
            h.coordinator.begin()
            try expect(h.coordinator.phase == .selecting && h.interface.selectionVisible, "selecting")
            try expect(h.coordinator.isActive && h.activityChanges == 1, "becomes active once")
            h.interface.selected?(small)
            try expect(!h.interface.selectionVisible && h.coordinator.phase == .countdown, "countdown after selection")
            try expect(h.interface.hud.first == .countdown(3), "countdown starts at 3")
            try await runCountdown(h)
            try await settle { h.coordinator.phase == .recording }
            try expect(h.interface.hud.contains(.countdown(2)) && h.interface.hud.contains(.countdown(1)), "counts down")
            try expect(h.interface.hud.contains(.recording(elapsed: 0, limit: 300)), "recording HUD")
            try expect(h.plans.first?.captureWidth == 64 && h.plans.first?.scaleFactor == 1, "plan is the original size")
            h.sources[0].emit(frames: 10)
            h.interface.stop?()
            try expect(h.coordinator.phase == .finalizing && h.interface.hud.last == .finalizing, "finalizing")
            try await settle { h.coordinator.phase == .idle }
            try expect(!h.interface.hudVisible, "HUD hidden")
            let url = try h.coordinator.latestRecordingURL.unwrap("latest recording: \(h.interface.feedback) plans=\(h.plans)")
            try expect(FileManager.default.fileExists(atPath: url.path), "file kept")
            try expect(h.interface.feedback.last?.hasPrefix("録画を保存しました") == true, "saved feedback")
            try expect(h.activityChanges == 2 && !h.coordinator.isActive, "inactive again")
            try expect(h.recorded == [url], "editor is opened once with the recording")
        }
        pass("RC-02 select, count down, record, stop and keep the file")

        // RC-03 取消。
        do {
            let h = Harness(root: root, display: display)
            h.coordinator.begin()
            h.interface.cancelled?()
            try expect(h.coordinator.phase == .idle && !h.interface.selectionVisible, "selection cancelled")
            h.coordinator.begin()
            h.interface.selected?(small)
            try await settle { h.gate.pending == 1 }
            h.coordinator.cancel()
            try expect(h.coordinator.phase == .idle && !h.interface.hudVisible, "countdown cancelled")
            h.gate.release()
            try await Task.sleep(nanoseconds: 50_000_000)
            try expect(h.sources.isEmpty && h.coordinator.latestRecordingURL == nil, "no recording was started")
            try expect(h.interface.feedback.last == "録画を取り消しました", "cancel feedback")
        }
        pass("RC-03 cancelling selection or countdown starts no recording")

        // RC-04 縮小の同意。
        do {
            let large = try CaptureDisplaySnapshot(id: 2, frame: CGRect(x: 0, y: 0, width: 5_120, height: 2_880), scale: 1)
            let whole = try CaptureSelection(display: large, rect: large.frame)
            let h = Harness(root: root, display: large)
            h.coordinator.begin()
            h.interface.downscaleAnswer = false
            h.interface.selected?(whole)
            try expect(h.interface.downscaleAsked != nil && h.coordinator.phase == .idle, "declined downscale stops")
            h.coordinator.begin()
            h.interface.downscaleAnswer = true
            h.interface.selected?(whole)
            try expect(h.coordinator.phase == .countdown, "accepted downscale continues")
            try await runCountdown(h)
            try await settle { h.coordinator.phase == .recording }
            let plan = try h.plans.first.unwrap("plan")
            try expect(plan.scaleFactor < 1 && plan.captureWidth <= 4_096, "plan is downscaled")
            h.coordinator.stop()
            try await settle { h.coordinator.phase == .idle }
        }
        pass("RC-04 oversize ranges are downscaled only after consent")

        // RC-05 環境の変化。
        do {
            let h = Harness(root: root, display: display)
            h.coordinator.begin()
            h.interface.selected?(small)
            try await settle { h.gate.pending == 1 }
            h.coordinator.environmentDidChange()
            try expect(h.coordinator.phase == .idle && h.interface.feedback.last?.contains("取り消しました") == true,
                       "countdown cancelled on environment change")
            h.gate.release()
            h.coordinator.begin()
            h.interface.selected?(small)
            try await runCountdown(h)
            try await settle { h.coordinator.phase == .recording }
            h.sources[0].emit(frames: 5)
            h.coordinator.environmentDidChange()
            try await settle { h.coordinator.phase == .idle }
            try expect(h.coordinator.latestRecordingURL != nil, "recording kept")
            try expect(h.recorded.isEmpty, "editor is not opened while the session changes")
            try expect(h.interface.feedback.last?.contains("最新の録画を編集") == true, "menu route explained")
            try expect(h.interface.feedback.last?.contains("画面の状態") == true
                       && h.interface.feedback.last?.contains("録画を保存しました") == true, "reason and save shown")
        }
        pass("RC-05 environment changes cancel before recording and keep a started recording")

        // RC-06 取得元を作れない。
        do {
            let h = Harness(root: root, display: display)
            h.sourceError = .displayChanged
            h.coordinator.begin()
            h.interface.selected?(small)
            try await runCountdown(h)
            try await settle { h.coordinator.phase == .idle }
            try expect(h.interface.feedback.last == RecordingCoordinator.message(for: .displayChanged), "failure explained")
            try expect(!h.interface.hudVisible && h.coordinator.latestRecordingURL == nil, "nothing kept")
        }
        pass("RC-06 a source that cannot start returns to idle with a reason")

        // RC-08 録画用の許可画面：OSの要求はボタンだけ、確認できるまで範囲選択へ進まない。
        do {
            let h = Harness(root: root, display: display)
            h.permission = false
            h.coordinator.begin()
            try expect(h.coordinator.phase == .permission && h.coordinator.isActive, "permission phase blocks other captures")
            try expect(h.coordinator.permissionStatus == .notConfirmed && h.permissionRequests == 0, "not requested on entry")
            try expect(h.coordinator.permissionMessage == RecordingCoordinator.permissionNeededMessage, "purpose shown")
            h.coordinator.begin()
            try expect(h.interface.permissionShown == 1, "begin again does not reopen")
            h.coordinator.refreshPermissionStatus()
            try expect(h.permissionRequests == 0 && h.coordinator.phase == .permission, "refresh never requests")
            try expect(h.coordinator.permissionMessage == RecordingCoordinator.permissionNeededMessage,
                       "activation right after showing keeps the purpose")
            h.coordinator.refreshPermissionStatus(explicit: true)
            try expect(h.coordinator.permissionMessage.contains("まだ許可を確認できません"), "explicit check reports")
            h.coordinator.retryPermission()
            try expect(h.coordinator.phase == .permission && !h.interface.selectionVisible, "retry waits for permission")
            h.coordinator.requestPermission()
            try expect(h.permissionRequests == 1 && h.coordinator.permissionStatus == .requestUnconfirmed,
                       "denied request stays unconfirmed")
            try expect(h.coordinator.phase == .permission && !h.interface.selectionVisible, "no recording after request")
            h.permission = true
            h.coordinator.refreshPermissionStatus()
            try expect(h.coordinator.permissionStatus == .granted && h.coordinator.phase == .permission,
                       "returning from settings only refreshes")
            h.coordinator.retryPermission()
            try expect(h.coordinator.phase == .selecting && h.interface.selectionVisible && !h.interface.permissionVisible,
                       "explicit retry moves to selection")
            h.interface.cancelled?()
            try expect(h.coordinator.phase == .idle, "selection cancelled")

            // 一度許可を確認した後に失われた場合は、許可が外れたことを示す。
            h.permission = false
            h.coordinator.begin()
            try expect(h.coordinator.permissionStatus == .noLongerAvailable
                       && h.coordinator.permissionMessage.contains("以前の許可"), "lost permission explained")
            h.coordinator.environmentDidChange()
            try expect(h.coordinator.phase == .idle && !h.interface.permissionVisible, "environment change closes it")

            // 許可を求めた結果すぐ許可された場合も、範囲選択は「範囲を選ぶ」まで始めない。
            h.grantOnRequest = true
            h.coordinator.begin()
            h.coordinator.stop()
            try expect(h.coordinator.phase == .idle && !h.interface.permissionVisible, "stop cancels the permission screen")
            h.coordinator.begin()
            h.coordinator.requestPermission()
            try expect(h.coordinator.permissionStatus == .granted && h.coordinator.phase == .permission
                       && !h.interface.selectionVisible, "granted request still waits for the explicit choice")
            h.coordinator.prepareToQuit()
            try expect(h.coordinator.phase == .idle && !h.interface.permissionVisible, "quit closes it")
            try expect(h.sources.isEmpty && h.recorded.isEmpty, "no source started")
        }
        pass("RC-08 recording permission screen requests only on demand and starts selection only on retry")

        try expect(RecordingCoordinator.clock(65) == "1:05" && RecordingCoordinator.clock(-3) == "0:00", "clock")
        pass("RC-07 elapsed time format")
        print("PASS \(groups) recording coordinator groups; fake UI and synthetic frames only")
    }
}

extension Optional {
    func unwrap(_ what: String) throws -> Wrapped {
        guard let value = self else { throw RecordingCoordinatorTests.Failure(description: "missing \(what)") }
        return value
    }
}
