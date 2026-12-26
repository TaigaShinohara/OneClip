import AppKit
import SwiftUI

/// カウントダウンと録画中の小さな表示、録画範囲の枠。どちらもOneClipのウィンドウなので録画には映らない。
/// 前面のアプリを切り替えず、Esc／Enter を横取りしない（キーを受けるウィンドウにしない）。
@MainActor
final class RecordingHUDController {
    static let shared = RecordingHUDController()

    final class Model: ObservableObject {
        @Published var state: RecordingHUDState = .countdown(3)
        var stop: @MainActor () -> Void = {}
        var cancel: @MainActor () -> Void = {}
    }

    private let model = Model()
    private var panel: NSPanel?
    private var outline: NSWindow?

    func show(selection: CaptureSelection, state: RecordingHUDState,
              stop: @escaping @MainActor () -> Void, cancel: @escaping @MainActor () -> Void) {
        hide()
        model.state = state
        model.stop = stop
        model.cancel = cancel
        let outline = OutlineWindow(region: selection.rect)
        outline.orderFrontRegardless()
        self.outline = outline

        let panel = HUDPanel(contentRect: NSRect(x: 0, y: 0, width: 240, height: 44),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isRestorable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.becomesKeyOnlyIfNeeded = true
        let host = NSHostingView(rootView: RecordingHUDView(model: model))
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        panel.setFrameOrigin(Self.origin(for: panel.frame.size, region: selection.rect,
                                         visible: Self.visibleFrame(for: selection.display)))
        panel.orderFrontRegardless()
        self.panel = panel
        announce(state)
    }

    func update(_ state: RecordingHUDState) {
        let previous = model.state
        model.state = state
        if let panel, let content = panel.contentView {
            let size = content.fittingSize
            if size != panel.frame.size {
                let top = panel.frame.maxY
                panel.setFrame(NSRect(x: panel.frame.minX, y: top - size.height, width: size.width,
                                      height: size.height), display: true)
            }
        }
        // 毎秒の経過時間は読み上げない。段階が変わった時だけ伝える。
        switch (previous, state) {
        case (.countdown, .countdown), (.recording, .recording): break
        default: announce(state)
        }
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
        outline?.orderOut(nil)
        outline = nil
    }

    private func announce(_ state: RecordingHUDState) {
        let text: String
        switch state {
        case .countdown(let value): text = "\(value)秒後に録画を始めます"
        case .recording: text = "録画を始めました"
        case .finalizing: text = "録画を保存しています"
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private static func visibleFrame(for display: CaptureDisplaySnapshot) -> CGRect {
        NSScreen.screens.first(where: {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.id
        })?.visibleFrame ?? display.frame
    }

    /// 範囲の上、入らなければ下、どちらも入らなければ画面の右上に置く。
    static func origin(for size: CGSize, region: CGRect, visible: CGRect) -> CGPoint {
        let gap: CGFloat = 8
        let x = min(max(region.maxX - size.width, visible.minX + gap), visible.maxX - size.width - gap)
        if region.maxY + gap + size.height <= visible.maxY { return CGPoint(x: x, y: region.maxY + gap) }
        if region.minY - gap - size.height >= visible.minY { return CGPoint(x: x, y: region.minY - gap - size.height) }
        return CGPoint(x: visible.maxX - size.width - gap, y: visible.maxY - size.height - gap)
    }
}

private final class HUDPanel: NSPanel {
    // 枠なしのパネルは既定でキーになれないため、ボタンの操作に必要な時だけキーになる（becomesKeyOnlyIfNeeded）。
    // OneClipは前面にならず、普段のキー入力は前面のアプリに残る。
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 録画範囲の外側に細い枠を描く。クリックは下のアプリへ通す。
private final class OutlineWindow: NSWindow {
    init(region: CGRect) {
        let inset: CGFloat = -3
        super.init(contentRect: region.insetBy(dx: inset, dy: inset), styleMask: [.borderless],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = OutlineView()
        setAccessibilityElement(false)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class OutlineView: NSView {
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
        path.lineWidth = 2
        path.setLineDash([6, 4], count: 2, phase: 0)
        NSColor.systemRed.withAlphaComponent(0.9).setStroke()
        path.stroke()
    }
}

private struct RecordingHUDView: View {
    @ObservedObject var model: RecordingHUDController.Model
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 8) {
            switch model.state {
            case .countdown(let value):
                Text("\(value)")
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .frame(minWidth: 22)
                    .accessibilityLabel("\(value)秒後に録画を始めます")
                Text("まもなく録画")
                    .font(.callout)
                Button("取消") { model.cancel() }
                    .accessibilityHint("録画を始めずに取り消します")
            case .recording(let elapsed, let limit):
                Image(systemName: "record.circle.fill")
                    .foregroundStyle(.red)
                    .accessibilityHidden(true)
                Text(RecordingCoordinator.clock(elapsed) + " / " + RecordingCoordinator.clock(limit))
                    .font(.body.monospacedDigit().weight(.medium))
                    .accessibilityLabel("録画中、\(elapsed)秒経過、最長\(limit / 60)分")
                Button {
                    model.stop()
                } label: {
                    Label("停止", systemImage: "stop.fill")
                }
                .accessibilityHint("録画を止めて保存します")
            case .finalizing:
                ProgressView().controlSize(.small)
                Text("録画を保存しています…").font(.callout)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .tint(scheme.yohaku.accent)
        .background(scheme.yohaku.surface, in: RoundedRectangle(cornerRadius: YohakuDimens.cardRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: YohakuDimens.cardRadius, style: .continuous)
                .strokeBorder(contrast == .increased ? scheme.yohaku.controlBorder : scheme.yohaku.hairline)
                .allowsHitTesting(false)
        }
        .fixedSize()
        .padding(4)
    }
}

@MainActor
extension NativeCaptureInterface: RecordingInterface {
    func confirmRecordingDownscale(factor: Double) -> Bool {
        let alert = NSAlert()
        alert.messageText = "この範囲はそのままの大きさでは録画できません"
        alert.informativeText = "縦横比を保ったまま、約\(Int((factor * 100).rounded(.down)))%に縮小して録画できます。"
            + "縮小しない場合は、範囲を小さくして選び直してください。"
        alert.addButton(withTitle: "やめる")
        alert.addButton(withTitle: "縮小して録画")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    func showRecordingHUD(selection: CaptureSelection, state: RecordingHUDState,
                          stop: @escaping @MainActor () -> Void, cancel: @escaping @MainActor () -> Void) {
        RecordingHUDController.shared.show(selection: selection, state: state, stop: stop, cancel: cancel)
    }

    func updateRecordingHUD(_ state: RecordingHUDState) { RecordingHUDController.shared.update(state) }
    func hideRecordingHUD() { RecordingHUDController.shared.hide() }
}

@MainActor
extension RecordingCoordinator {
    static let shared: RecordingCoordinator = {
        let services = Services(
            permissionGranted: {
                #if DEBUG
                if M7RecordingPermissionLab.isEnabled { return M7RecordingPermissionLab.permissionGranted() }
                #endif
                return CGPreflightScreenCaptureAccess()
            },
            requestPermission: {
                #if DEBUG
                if M7RecordingPermissionLab.isEnabled { M7RecordingPermissionLab.requestPermission(); return }
                #endif
                _ = CGRequestScreenCaptureAccess()
            },
            displayAtPointer: { try ScreenshotService.snapshotAtPointer() },
            makeSource: { selection, plan in try await ScreenCaptureFrameSource.make(selection: selection, plan: plan) },
            countdownTick: { try await Task.sleep(nanoseconds: 1_000_000_000) },
            now: { Date() })
        let coordinator = RecordingCoordinator(interface: NativeCaptureInterface.shared, services: services,
                                               recorder: ScreenRecorder())
        NativeCaptureInterface.shared.recordingCoordinator = coordinator
        return coordinator
    }()

    /// 録画の保存フォルダを Finder で開く（作られていなければ作る）。
    func openFolder() {
        let archive = RecordingArchive()
        try? archive.prepareDirectory()
        NSWorkspace.shared.open(archive.directory)
    }

    /// 最新の録画を Finder で選択して表示する。
    func revealLatest() {
        guard let url = latestRecordingURL, FileManager.default.fileExists(atPath: url.path) else {
            openFolder()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
