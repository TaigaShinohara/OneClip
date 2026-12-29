# UIカタログ：OneClip

- 最終更新：2026-12-29
- アート方針：`docs/ART_DIRECTION.md` の版 1.6 に準拠

## パーツ一覧

| パーツ名 | 役割 | 正本の場所（コード） | 状態 |
| --- | --- | --- | --- |
| `ActionGlyph` / `CaptureSteps` | 状態の記号と3手順の図解 | `OneClip/OneClipStyle.swift` | 初回・撮影・許可 |
| `OneClipTone` | 色の役割定義（`single`, `collection`, `neutral`, `warning`） | `OneClip/OneClipStyle.swift` | 使用中 |
| `OneClipBadge` | モードや注意を示す背景なしの記号 | `OneClip/OneClipStyle.swift` | 使用中 |
| `OneClipHeading` | バッジ＋見出し＋サブタイトルの画面ヘッダー | `OneClip/OneClipStyle.swift` | 使用中 |
| `.oneClipCard()` | 角丸20ptの主役の面 | `OneClip/OneClipStyle.swift` | 使用中 |
| `.oneClipWindow()` | 左右20pt・上下24pt の標準ウィンドウコンテナ | `OneClip/OneClipStyle.swift` | 使用中 |
| `.oneClipRow()` | 高さ50pt以上、影のない設定行 | `OneClip/OneClipStyle.swift` | 使用中 |
| `OneClipPrimary` / `.oneClipActions()` | 主操作の大きさ・角丸・色を統一 | `OneClip/OneClipStyle.swift` | 使用中 |
| `CaptureDataNotice` | 保存先とクリップボード扱いの共通注記 | `OneClip/CaptureGuides.swift` | 使用中 |
| `ShortcutKeycaps` | ショートカットキーのキートップ表示 | `OneClip/CaptureSettings.swift` | 使用中 |
| `AppUpdateSettingsSection` | 設定画面内の手動アップデート確認セクション | `OneClip/AppUpdateViews.swift` | 使用中（`.oneClipRow()` へ統一） |
| `CaptureResultView` | 撮影後の右下の小窓（縮小画像） | `OneClip/CaptureResultController.swift` | 使用中（`.continuous` 角丸・高コントラスト対応へ統一） |
| `CollectionPanelView` | 集めてコピー（1〜4枚）の編集・合成パネル | `OneClip/CollectionPanel.swift` | 使用中 |
| `CaptureAnnotationEditorView` | コメント・囲み・番号の注釈エディタ | `OneClip/CaptureAnnotationEditor.swift` | 使用中 |
| `CapturePermissionContent` | 画面収録の許可案内コンテンツ | `OneClip/CapturePermission.swift` | 使用中 |
| `CaptureGuideView` / `CaptureUsageGuideView` | 撮影前案内・使い方案内 | `OneClip/CaptureGuides.swift` | 使用中 |
| `OneClipOnboardingView` | 初回ガイド（1ページ、3手順、任意のキー設定） | `OneClip/CaptureOnboarding.swift` | 使用中（`OneClipStyle`・`ART_DIRECTION.md` 準拠） |
| `CaptureProblemView` / `CaptureFeedbackView` | 問題発生時・状態フィードバック表示 | `OneClip/CaptureDialogs.swift` | 使用中 |
| `CaptureDiscardConfirmationView` / `CollectionConfirmationView` | 画像を消す・撮り直しの確認ダイアログ | `OneClip/CaptureDialogs.swift`, `OneClip/CollectionPanel.swift` | 使用中 |
| `ClipEditorView` | 時間軸と右下の「保存してコピー」 | `OneClip/ClipEditorView.swift` | 開発版 |
| `RecordingHUDView` | 録画の経過時間と停止操作 | `OneClip/RecordingHUD.swift` | 開発版 |

## 主要パーツ詳細

### `OneClipTone` / `OneClipBadge` / `OneClipHeading`
- `oneClipTitle()` は初回、共通ヘッダーで使う見出し。読み上げの見出し属性を付ける。設定は16ptの記号を使い、共通見出しの記号は28ptの枠に収める。
- 役割：アプリ全体の色役割と画面導入の統一。
- 使う場面：各ウィンドウ・シート・カードの見出しと状態表現。
- 使わない場面：注釈エディタの描画色パレット（画像上の視認性を優先する描画色は別扱い）。
- 状態：ライト／ダークモード対応（`colorScheme`）。
- 狙い：単発（`single`）とまとめ（`collection`）を即座に区別し、静かで明晰な印象を与える。
- アート方針との対応：「3. 色の性格」「4. 形の言語（アイコンのタッチ）」「5. 文字と密度」。

### `.oneClipCard()` / `.oneClipWindow()`
- 役割：画面と情報グループの余白・角丸・背景・境界線を統一する。
- 使う場面：使い方案内、権限・確認ダイアログなどの標準ウィンドウとカード。
- 使わない場面：小窓（`CaptureResultView`）や注釈エディタなど、作業領域が主役の専用ウィンドウ。
- 状態：通常 ／ 高コントラスト（`colorSchemeContrast == .increased` で境界線を強調）。
- 狙い：面と余白で自然に情報を区切り、認知負荷を下げる。
- アート方針との対応：「4. 形の言語」「5. 文字と密度」。

### `CaptureResultView`
- 役割：撮影直後に右下へ表示し（既定15秒。設定で8・15・30秒・閉じるまで。マウスを重ねている間は消えない）、「コピー・保存できたこと」と「注釈追加への入口」を静かに伝える。
- 状態：通常 ／ 保存中 ／ 保存失敗（再試行・破棄の確認）。コピー成功後に表示できた最初の小窓で⌘Vを補足。小窓を閉じてもメニューから編集できると示す。
- 狙い：作業を邪魔せず、撮った画像サムネイルを主役に見せる。
- アート方針との対応：「4. 形の言語（`.continuous` 角丸、高コントラスト境界線）」。

### 画面ごとの使い分け

- `OneClipHeading`、`OneClipBadge`、標準カード、`CaptureUsageDiagram`、`DisclosureGroup`、既存のボタンを使う。
- `OneClipOnboardingView`：ドラッグ、離してコピー、貼り付けを図にする。コピーの置換と自動保存を示し、主操作の前に許可の予告を置く。「あとで」と「範囲をコピーしてみる」を表示し、任意のキー設定は展開したときだけ未設定の候補を示す。
- `CapturePermissionContent`：許可要求前、設定が必要なとき、設定を開いた後、許可を確認した後で主操作を切り替える。表示中は1秒ごとに許可の状態だけを確かめ、オンになったら自動で「範囲を選ぶ」へ切り替える。設定の操作中は、アプリをドラッグできる `PermissionSettingsGuide` を設定の横で手前に置く。許可が反映されないときは「OneClip を開き直す」を使い、開き直した後は同じ案内の続きを出す。
- `CaptureSettingsView`：モード名とキーを主役にし、通常は1行、幅が足りない場合は2段にする。「ショートカット」と「小窓・保存・更新」に分け、現状の下で未設定分だけを提案し、キー編集中は他の行・画面への切り替えを止める。「保存フォルダを開く」は後者の保存先に置く。初回ガイドへの入口は使い方へ集約する。
- `CaptureAnnotationEditorView`：コメント入力は新規配置・既存コメントの選択時に表示。非コメントのツールでは現在の操作説明を表示する。保存の仕組みは主ボタンのヘルプから確認する。
- `CollectionPanelView`：画像番号は「N枚目」に集約し、補足が必要なときだけ状態文を足す。4枚なら上限と対処を伝える。撮り直しは対象番号と確定前の保護を1つの見出しにまとめ、比較画像と操作を同時に見せる。完成画像の倍率説明はヘルプとアクセシブルヒントに置く。コピーは右端に固定し、集め直しと全削除は「その他」に置く。消す・撮り直し・消えた時の確認は維持する。
- `AppUpdateSettingsSection`：通常は版と確認ボタンを表示し、実際の結果・進捗・失敗は表示する。「更新について」で通信説明と開発版確認を開く。適用を保留している場合は、録画中や動画編集中も含めて現在の理由を示す。
