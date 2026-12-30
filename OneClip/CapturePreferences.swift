import Combine
import Foundation

/// 開発中でまだ公開していない機能（範囲録画・録画編集・SNS投稿）を、画面に出すかどうか。
/// 公開版（Release）では出さない。Debugビルド、またはビルド設定 `ONECLIP_SHOW_UNRELEASED` で出せる。
/// 機能の中身やデータは変えず、メニュー・設定・小窓・案内の入口だけを切り替える。
enum UnreleasedFeatures {
    static let isVisible: Bool = {
        #if DEBUG || ONECLIP_SHOW_UNRELEASED
        true
        #else
        false
        #endif
    }()
}

/// 撮影画像を貼り付けて投稿できる行き先。固定URLをブラウザで開くだけで、画像は送信しない。
enum SocialPostDestination: String, CaseIterable, Identifiable, Sendable {
    case x, threads, bluesky, mastodon, facebook, linkedin, reddit

    var id: String { rawValue }

    var title: String {
        switch self {
        case .x: "X"
        case .threads: "Threads"
        case .bluesky: "Bluesky"
        case .mastodon: "Mastodon（mastodon.social）"
        case .facebook: "Facebook"
        case .linkedin: "LinkedIn"
        case .reddit: "Reddit"
        }
    }

    var composeURL: URL {
        let address = switch self {
        case .x: "https://x.com/compose/post"
        case .threads: "https://www.threads.com/intent/post"
        case .bluesky: "https://bsky.app/intent/compose"
        case .mastodon: "https://mastodon.social/share"
        case .facebook: "https://www.facebook.com/"
        case .linkedin: "https://www.linkedin.com/feed/?shareActive=true"
        case .reddit: "https://www.reddit.com/submit"
        }
        return URL(string: address)!
    }
}

/// 撮影後の小窓を自動で閉じるまでの時間。操作中（ポインタが乗っている間、VoiceOver使用中）は閉じない。
enum ResultPopupDuration: String, CaseIterable, Identifiable, Sendable {
    case seconds8, seconds15, seconds30, untilClosed

    var id: String { rawValue }
    static let standard = ResultPopupDuration.seconds15

    var title: String {
        switch self {
        case .seconds8: "8秒"
        case .seconds15: "15秒（標準）"
        case .seconds30: "30秒"
        case .untilClosed: "自分で閉じるまで"
        }
    }

    /// nil は自動で閉じない。
    var seconds: Int? {
        switch self {
        case .seconds8: 8
        case .seconds15: 15
        case .seconds30: 30
        case .untilClosed: nil
        }
    }
}

/// Only first-use acknowledgements live here. Captured images and sessions never enter defaults.
@MainActor
final class CapturePreferences: ObservableObject {
    static let shared = CapturePreferences()
    static let currentOnboardingVersion = 1

    private let defaults: UserDefaults?
    private var captureGuideSeen: Bool
    private var collectionGuideSeen: Bool
    private var pasteHintSeen: Bool
    private var welcomeSeen: Bool
    private var onboardingVersionSeen: Int
    private var enabledPostDestinations: Set<SocialPostDestination>
    private var collectionLossWarningSeen: Bool
    private var storedPopupDuration: ResultPopupDuration
    private var pendingPermission: CapturePermissionPurpose?

    private static let guideKey = "OneClip.hasSeenCaptureGuide"
    private static let collectionGuideKey = "OneClip.hasSeenCollectionGuide"
    private static let pasteKey = "OneClip.hasSeenPasteHint"
    private static let postDestinationsKey = "OneClip.postDestinations"
    private static let welcomeKey = "OneClip.hasSeenWelcome"
    private static let onboardingVersionKey = "OneClip.completedOnboardingVersion"
    private static let lossWarningKey = "OneClip.hasSeenCollectionLossWarning"
    private static let popupDurationKey = "OneClip.resultPopupDuration"
    private static let pendingPermissionKey = "OneClip.pendingPermissionSetup"

    /// Passing nil creates an isolated, memory-only store for injected tests and Debug panels.
    init(defaults: UserDefaults? = .standard,
         hasSeenCaptureGuide: Bool = false, hasSeenPasteHint: Bool = false,
         hasSeenCollectionGuide: Bool = false, hasSeenWelcome: Bool = false,
         completedOnboardingVersion: Int = 0, hasSeenCollectionLossWarning: Bool = false) {
        self.defaults = defaults
        captureGuideSeen = defaults?.object(forKey: Self.guideKey) as? Bool ?? hasSeenCaptureGuide
        collectionGuideSeen = defaults?.object(forKey: Self.collectionGuideKey) as? Bool ?? hasSeenCollectionGuide
        pasteHintSeen = defaults?.object(forKey: Self.pasteKey) as? Bool ?? hasSeenPasteHint
        welcomeSeen = defaults?.object(forKey: Self.welcomeKey) as? Bool ?? hasSeenWelcome
        onboardingVersionSeen = defaults?.object(forKey: Self.onboardingVersionKey) as? Int ?? completedOnboardingVersion
        enabledPostDestinations = Set((defaults?.stringArray(forKey: Self.postDestinationsKey) ?? [])
            .compactMap(SocialPostDestination.init(rawValue:)))
        collectionLossWarningSeen = defaults?.object(forKey: Self.lossWarningKey) as? Bool ?? hasSeenCollectionLossWarning
        storedPopupDuration = defaults?.string(forKey: Self.popupDurationKey).flatMap(ResultPopupDuration.init(rawValue:))
            ?? .standard
        pendingPermission = defaults?.string(forKey: Self.pendingPermissionKey).flatMap(CapturePermissionPurpose.init(rawValue:))
    }

    /// 画面収録の設定の途中かどうか。macOSがOneClipを開き直しても、同じ案内の続きを出すために残す。
    /// 「やめる」か、許可を確認できた時に消す。
    var pendingPermissionSetup: CapturePermissionPurpose? {
        get { pendingPermission }
        set {
            pendingPermission = newValue
            if let newValue { defaults?.set(newValue.rawValue, forKey: Self.pendingPermissionKey) }
            else { defaults?.removeObject(forKey: Self.pendingPermissionKey) }
        }
    }

    /// Existing users already acknowledged an introduction. Do not interrupt them after upgrading.
    var hasSeenWelcome: Bool {
        get { welcomeSeen || captureGuideSeen || collectionGuideSeen }
        set { welcomeSeen = newValue; defaults?.set(newValue, forKey: Self.welcomeKey) }
    }

    var hasSeenCaptureGuide: Bool {
        get { captureGuideSeen }
        set { captureGuideSeen = newValue; defaults?.set(newValue, forKey: Self.guideKey) }
    }

    var hasSeenPasteHint: Bool {
        get { pasteHintSeen }
        set { pasteHintSeen = newValue; defaults?.set(newValue, forKey: Self.pasteKey) }
    }

    var hasSeenCollectionGuide: Bool {
        get { collectionGuideSeen }
        set { collectionGuideSeen = newValue; defaults?.set(newValue, forKey: Self.collectionGuideKey) }
    }

    /// 投稿の入口に表示する行き先（固定順）。初期値は空で、入口を表示しない。
    var postDestinations: [SocialPostDestination] {
        SocialPostDestination.allCases.filter(enabledPostDestinations.contains)
    }

    func setPostDestination(_ destination: SocialPostDestination, enabled: Bool) {
        objectWillChange.send()
        if enabled { enabledPostDestinations.insert(destination) } else { enabledPostDestinations.remove(destination) }
        defaults?.set(postDestinations.map(\.rawValue), forKey: Self.postDestinationsKey)
    }

    var completedOnboardingVersion: Int {
        get { onboardingVersionSeen }
        set { onboardingVersionSeen = newValue; defaults?.set(newValue, forKey: Self.onboardingVersionKey) }
    }

    /// 集めた画像がスリープ・ロックなどで消えることを、最初の1枚を集めた時に一度だけ知らせた記録。
    var hasSeenCollectionLossWarning: Bool {
        get { collectionLossWarningSeen }
        set { collectionLossWarningSeen = newValue; defaults?.set(newValue, forKey: Self.lossWarningKey) }
    }

    /// 撮影後の小窓を自動で閉じるまでの時間。
    var resultPopupDuration: ResultPopupDuration {
        get { storedPopupDuration }
        set {
            objectWillChange.send()
            storedPopupDuration = newValue
            defaults?.set(newValue.rawValue, forKey: Self.popupDurationKey)
        }
    }

    /// True on initial launch when welcome was never seen, or when a previously completed onboarding version is outdated.
    var shouldPresentOnboardingOnLaunch: Bool {
        if hasSeenWelcome {
            return onboardingVersionSeen > 0 && onboardingVersionSeen < Self.currentOnboardingVersion
        }
        return onboardingVersionSeen < Self.currentOnboardingVersion
    }

    /// 初回の案内を閉じた（「あとで」・撮影の開始・ウインドウを閉じる）ことを記録する。再表示しない。
    func recordOnboardingFinished() {
        completedOnboardingVersion = Self.currentOnboardingVersion
        hasSeenWelcome = true
    }
}

/// 編集画面のカスタム色だけを保存する。選択中の色は毎回メインカラーから始める。
/// 旧版で保存された色名（red など）や壊れた値は読み捨て、既定のカスタム色に戻す。
struct AnnotationColorPreference {
    static let key = "annotationCustomColor"
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var customColor: AnnotationRGB {
        get {
            if let stored = defaults.string(forKey: Self.key),
               case .custom(let rgb)? = AnnotationColor(storedValue: stored) { return rgb }
            return AnnotationColor.defaultCustomRGB
        }
        nonmutating set { defaults.set(newValue.hexString, forKey: Self.key) }
    }
}
