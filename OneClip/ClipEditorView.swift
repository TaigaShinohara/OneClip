import AppKit
import AVKit
import SwiftUI

/// 編集画面のホスト。`ClipEditorController.showWindow` が作り直しを避けるために見分ける。
final class ClipEditorHostingView: NSHostingView<ClipEditorView>, NSHostingViewMarker {
    init(controller: ClipEditorController) {
        super.init(rootView: ClipEditorView(controller: controller))
    }
    @MainActor required init(rootView: ClipEditorView) { super.init(rootView: rootView) }
    @MainActor required dynamic init?(coder: NSCoder) { nil }
}

/// 再生画面（操作部はこちらで用意するため、AVPlayerView の操作部は出さない）。
private struct ClipPlayerView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        view.setAccessibilityLabel("録画のプレビュー")
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

struct ClipEditorView: View {
    @ObservedObject var controller: ClipEditorController

    var body: some View {
        VStack(spacing: 12) {
            ClipPlayerView(player: controller.player)
                .frame(minHeight: 160, maxHeight: .infinity)
                .background(Color.black)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            if let timeline = controller.timeline {
                ClipTimelineView(controller: controller, timeline: timeline)
                    .frame(height: 64)
                transport(timeline)
                editRow
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 64)
            }
            Divider()
            HStack(spacing: 12) {
                Text(controller.statusText)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
                Spacer()
                if controller.isExporting {
                    ProgressView().controlSize(.small)
                    Button("取消") { controller.cancelExport() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    if controller.canCopyAgain {
                        Button("もう一度コピー") { controller.copyAgain() }
                            .keyboardShortcut("c", modifiers: [.command, .shift])
                            .help("最後に保存した動画を、書き出し直さずにもう一度コピーします（⇧⌘C）")
                    }
                    Button("保存してコピー") { controller.saveAndCopy() }
                        .keyboardShortcut("s", modifiers: .command)
                        .buttonStyle(.borderedProminent).oneClipActions()
                        .disabled(!controller.canEdit)
                        .help("編集した動画を別のファイルとして保存し、クリップボードへコピーします（⌘S）")
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(minWidth: 620, minHeight: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func transport(_ timeline: ClipTimeline) -> some View {
        HStack(spacing: 8) {
            Button { controller.step(by: -1) } label: { Image(systemName: "gobackward") }
                .help("1秒戻る（⇧←）")
                .accessibilityLabel("1秒戻る")
            Button { controller.step(by: -ClipEditorController.frameStep) } label: { Image(systemName: "backward.frame") }
                .help("1コマ戻る（←）")
                .accessibilityLabel("1コマ戻る")
            Button { controller.togglePlay() } label: {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill").frame(width: 20)
            }
                .help("再生・停止（Space）")
                .accessibilityLabel(controller.isPlaying ? "停止" : "再生")
            Button { controller.step(by: ClipEditorController.frameStep) } label: { Image(systemName: "forward.frame") }
                .help("1コマ進む（→）")
                .accessibilityLabel("1コマ進む")
            Button { controller.step(by: 1) } label: { Image(systemName: "goforward") }
                .help("1秒進む（⇧→）")
                .accessibilityLabel("1秒進む")
            Text(Self.time(timeline.outputTime(forSource: controller.playhead)) + " / " + Self.time(timeline.outputDuration))
                .font(.callout.monospacedDigit())
                .accessibilityLabel("書き出す動画の\(Self.spoken(timeline.outputTime(forSource: controller.playhead)))、"
                                    + "全体\(Self.spoken(timeline.outputDuration))")
            Spacer()
            Text("元の録画 " + Self.time(timeline.sourceDuration))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.borderless)
        .disabled(!controller.canEdit)
    }

    private var editRow: some View {
        HStack(spacing: 8) {
            Button("ここを始点に") { controller.setStartAtPlayhead() }
                .help("再生位置より前をカットします（I）")
            Button("ここを終点に") { controller.setEndAtPlayhead() }
                .help("再生位置より後ろをカットします（O）")
            Divider().frame(height: 18)
            Button("分割") { controller.splitAtPlayhead() }
                .disabled(!controller.canSplit)
                .help("再生位置で区間を二つに分けます（S）")
            Button("区間を削除", role: .destructive) { controller.deleteSelected() }
                .disabled(!controller.canDelete)
                .help("選んでいる区間を削除します（Delete）。最後の一つは削除できません")
            Spacer()
            Button { controller.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!controller.history.canUndo)
                .help("元に戻す（⌘Z）")
                .accessibilityLabel("元に戻す")
            Button { controller.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!controller.history.canRedo)
                .help("やり直す（⇧⌘Z）")
                .accessibilityLabel("やり直す")
        }
        .disabled(!controller.canEdit)
    }

    static func time(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }

    static func spoken(_ seconds: Double) -> String {
        let value = max(0, seconds)
        let minutes = Int(value) / 60
        let rest = value - Double(minutes * 60)
        return (minutes > 0 ? "\(minutes)分" : "") + String(format: "%.1f秒", rest)
    }
}

/// 元の録画の時間軸。残す区間を明るく、削除した部分を暗く表示する。
/// クリック・ドラッグで再生位置、両端のつまみで始点・終点を動かす。キーボードでも同じことができる。
private struct ClipTimelineView: View {
    @ObservedObject var controller: ClipEditorController
    let timeline: ClipTimeline
    @State private var dragging: Handle?
    private enum Handle { case start, end, playhead }

    var body: some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let scale = width / max(timeline.sourceDuration, 0.001)
            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(Array(controller.thumbnails.enumerated()), id: \.offset) { _, image in
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: width / CGFloat(max(controller.thumbnails.count, 1)), height: geometry.size.height)
                            .clipped()
                    }
                }
                .frame(width: width, height: geometry.size.height, alignment: .leading)
                .background(Color.secondary.opacity(0.25))
                // 削除した部分（区間の外）を暗くする。
                ForEach(Array(Self.gaps(timeline).enumerated()), id: \.offset) { _, gap in
                    Rectangle()
                        .fill(Color.black.opacity(0.62))
                        .frame(width: max(0, gap.duration * scale), height: geometry.size.height)
                        .offset(x: gap.start * scale)
                }
                ForEach(Array(timeline.segments.enumerated()), id: \.offset) { index, segment in
                    let selected = index == controller.selectedIndex
                    Rectangle()
                        .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.85),
                                      lineWidth: selected ? 3 : 1.5)
                        .frame(width: max(2, segment.duration * scale), height: geometry.size.height)
                        .offset(x: segment.start * scale)
                }
                handle(x: timeline.start * scale, height: geometry.size.height)
                handle(x: timeline.end * scale, height: geometry.size.height)
                Rectangle()
                    .fill(Color.red)
                    .frame(width: 2, height: geometry.size.height + 8)
                    .offset(x: controller.playhead * scale - 1, y: -4)
            }
            .allowsHitTesting(false)
            .frame(width: width, height: geometry.size.height, alignment: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let time = Double(value.location.x / scale)
                    if dragging == nil {
                        let startX = timeline.start * scale, endX = timeline.end * scale
                        if abs(value.startLocation.x - startX) <= 8 { dragging = .start }
                        else if abs(value.startLocation.x - endX) <= 8 { dragging = .end }
                        else { dragging = .playhead }
                    }
                    switch dragging {
                    case .start: controller.setStartDraft(time)
                    case .end: controller.setEndDraft(time)
                    default:
                        controller.pause()
                        controller.seek(to: time)
                    }
                }
                .onEnded { _ in
                    if dragging == .start || dragging == .end { controller.commitDraft() }
                    dragging = nil
                })
            .disabled(!controller.canEdit)
        }
        // 読み上げでは再生位置のスライダーとして扱う（最小・最大・値・増減を持つ）。
        .accessibilityRepresentation {
            Slider(value: Binding(get: { controller.playhead },
                                  set: { controller.pause(); controller.seek(to: $0) }),
                   in: 0...max(timeline.sourceDuration, 0.001)) {
                Text("時間軸")
            }
            .accessibilityValue("再生位置 \(ClipEditorView.spoken(controller.playhead))、"
                + "全体\(ClipEditorView.spoken(timeline.sourceDuration))、区間\(timeline.segments.count)個")
            .accessibilityHint("増減の操作で再生位置を1秒ずつ動かします。I・Oで始点・終点、Sで分割します")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: controller.step(by: 1)
                case .decrement: controller.step(by: -1)
                @unknown default: break
                }
            }
            .disabled(!controller.canEdit)
        }
    }

    private func handle(x: Double, height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 2)
            .fill(Color.yellow)
            .frame(width: 6, height: height)
            .offset(x: x - 3)
    }

    static func gaps(_ timeline: ClipTimeline) -> [ClipSegment] {
        var result: [ClipSegment] = []
        var cursor = 0.0
        for segment in timeline.segments {
            if segment.start > cursor { result.append(ClipSegment(start: cursor, end: segment.start)) }
            cursor = segment.end
        }
        if timeline.sourceDuration > cursor { result.append(ClipSegment(start: cursor, end: timeline.sourceDuration)) }
        return result
    }
}
