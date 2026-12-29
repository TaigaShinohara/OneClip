import AppKit
import SwiftUI

struct AppUpdateSettingsSection: View {
    @ObservedObject private var updates = AppUpdateController.shared
    // Availability is derived from these controllers; observe them even when idle text is hidden.
    @ObservedObject private var capture = SingleCaptureCoordinator.shared
    @ObservedObject private var collection = CollectionCaptureCoordinator.shared
    @ObservedObject private var results = CaptureResultController.shared
    @ObservedObject private var annotation = CaptureAnnotationController.shared
    @ObservedObject private var recording = RecordingCoordinator.shared
    @ObservedObject private var clipEditor = ClipEditorController.shared
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("アップデート", systemImage: "arrow.triangle.2.circlepath").font(.title3.bold())
                    Text("バージョン \(updates.currentVersion.displayText)")
                        .font(.callout).foregroundStyle(OneClipSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button("アップデートを確認…") { updates.checkForUpdates(channel: .stable) }
                    .fixedSize()
                    .disabled(!updates.canCheckForUpdates)
            }
            if updates.presentationStatus != AppUpdateSessionState.initialStatusText {
                Text(updates.presentationStatus)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    .onChange(of: updates.presentationStatus) { _, text in
                        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
                    }
            }
            if updates.hasPostponedInstallation {
                Button("更新して再起動") { updates.resumeInstallationIfReady() }
                    .disabled(!updates.canResumeInstallation)
            }
            DisclosureGroup("更新について", isExpanded: $showsDetails) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("ボタンを押したときだけ更新を確認します。保存した画像やクリップボードの内容は送信しません。")
                    Text("開発版を含めて確認できます。古い公開版へは自動で戻しません。")
                    Button("開発版を確認…") { updates.checkForUpdates(channel: .development) }
                        .disabled(!updates.canCheckForUpdates)
                }
                .font(.callout).foregroundStyle(OneClipSecondary())
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            }
        }
        .oneClipRow()
    }
}
