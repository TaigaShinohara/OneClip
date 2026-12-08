# Mac App Store 申告と審査メモ

## 申告の案
| 項目 | 内容 | 根拠 |
| --- | --- | --- |
| カテゴリ | ユーティリティ（副：仕事効率化） | `InfoStore.plist` |
| 年齢レーティング | 制限対象の内容なし。質問票の回答は画面で確認 | 利用者投稿・Webの閲覧・課金なし |
| Appのプライバシー | データを収集しない | 通信処理を含まず、`PrivacyInfo.xcprivacy` も収集なし |
| 輸出コンプライアンス | 非免除の暗号化を使用しない | `ITSAppUsesNonExemptEncryption=false` |
| 価格・配信地域 | 未決定 | 公開する本人が決める |

## App Review Information（英語で貼り付け）

OneClip is a menu bar app (no Dock icon). After launch, look for "OneClip" at the right side of the menu bar.
The UI is in Japanese. No account or sign-in is required.

1. Open the menu and choose "範囲をコピー" (Capture area to clipboard).
2. When asked, allow Screen Recording in System Settings > Privacy & Security, then relaunch if macOS asks.
3. Choose the menu item again, drag to select an area. The PNG is copied and saved inside the app container.
4. "集めてコピー…" (Collect and copy) combines 1-4 areas into one image.
5. The thumbnail shown after capture offers "コメント・記号を追加" (Add comments and shapes).

Screen Recording is used only to capture the area the user selects. The app does not transmit images or
clipboard contents. Optional social posting is off by default; it copies the image and opens a fixed
compose URL in the browser. The user pastes and posts manually.

To quit, choose "OneClipを終了" from the menu.

## 提出前に本人が行うこと
1. App Store ConnectでBundle ID `com.taigashinohara.oneclipmac` のAppレコードを作る（アプリ名の空きもここで分かる）。
2. 価格、配信地域、年齢レーティング、Appのプライバシーを確定する。連絡先を入力する。
3. Xcodeで `OneClipStore` をArchiveし、OrganizerからValidate、アップロードする。再提出時はbuild番号を上げる。

## 審査で指摘される可能性
- サポートURLがGitHub Issuesで、投稿にはGitHubアカウントが必要。メール等の連絡先があるページのほうが安全。
- UIは日本語のみ。配信地域や掲載言語を広げる場合は英語化を検討する。

## 公式要件の確認（2026-12-08）
- スクリーンショット：1280×800／1440×900／2560×1600／2880×1800、1〜10枚、透過不可。[出典](https://developer.apple.com/help/app-store-connect/reference/screenshot-specifications/)
- 名前・サブタイトルは各30文字以内。[出典](https://developer.apple.com/help/app-store-connect/reference/app-information/)
- プロモーションテキスト170文字、説明4000文字、キーワード100バイト以内（ページの要約で確認。入力欄で再確認する）。[出典](https://developer.apple.com/help/app-store-connect/reference/platform-version-information/)
- Xcode 26以降でのビルド。[出典](https://developer.apple.com/news/upcoming-requirements/)
