# 検証状況とテストの実行方法

このファイルは、READMEから移した「どこまで確かめたか」の要約です。使い方を知りたいだけの方は、[README](../README.md)の先頭だけで足ります。
M0〜M4は開発計画の工程名です（[開発計画](ROADMAP.md)）。「M3まで完了」は、記録した版・環境・範囲に限った完了を指し、全OSや公開版全体の合格を意味しません。

## 検証の状況

1.0.1は公開に必要な最小確認を記録条件の範囲で完了しました。注釈画面の関連確認、universal Releaseビルド、署名・公証・チケット添付、公開ZIPとmainフィードの再取得・署名照合、1.0.0からの製品実更新・再起動・版表示・保存画像と設定の保持を確認しています。[1.0.1の結果と限定条件](RELEASE-1.0.1.md)を参照してください。必要な確認を満たしたため、追加検証は終了します。

1.0.0はApple Silicon / macOS 27.2で、公開に必要な最小確認を完了しました。署名・公証・公開先の照合、0.2.0からのアプリ内更新・再起動・データと設定の保持を確認しています。[結果と限定条件](RELEASE-1.0.0.md)を参照してください。
1.0.0では基本の撮影・集めてコピー・注釈・保存ロジックを0.2.0から変えておらず、有効な既存結果を継承しています。1.0.1では注釈の表示とツールを変更しており、今回の確認状況を[1.0.1の記録](RELEASE-1.0.1.md)へ分けて記載します。
M2「単発alpha」とM3「まとめ撮りbeta」は、記録された版・環境・対象範囲で限定完了しました。
M3の対象Collection VoiceOverは未実証のまま持ち越しています。

M4の追加評価と対象Collection VoiceOverは保留です。個別に報告された不具合は、その依頼の範囲で改善します。
最小対象OSの実機、Intel Mac、全面的なVoiceOver対応、全表示構成・貼付け先、厳密な画質・性能は未確認です。
一部の取得失敗の原因は未確定です。公開文書の整理によって製品の未解決事項が解消したとは扱いません。

手動更新は実SDKでのuniversal Releaseビルド、関連Swift回帰172グループ、Python279件、専用テストアプリでの正常更新・再起動／不正署名拒否を確認しています。署名・公証・初回配布と公開ZIPの再取得も確認しています。0.2.0→1.0.0と1.0.0→1.0.1で製品版同士の実更新と版表示を確認しました。全面的なUI・IME・VoiceOver評価とは区別します。[限定検証の詳細](UPDATES.md#2026-11-02の限定検証)を参照してください。

検証の根拠と残件は [M0](M0-VERIFICATION.md)、[M1](M1-VERIFICATION.md)、[M2](M2-VERIFICATION.md)、[M3](M3-VERIFICATION.md)、[M4](M4-VERIFICATION.md) を参照してください。
公開の検証要約には技術的な結果・限定条件・失敗・未実証を記載します。

## テストの実行

`Tests/` には架空素材や専用pasteboardを使う独立したCLI試験があります。座標計算の最小例は次のとおりです。
コンパイル前には上と同じ資源確認を行います。

```sh
ONECLIP_TEST_DIR="$(mktemp -d -t oneclip-tests)"
xcrun swiftc -swift-version 6 -strict-concurrency=complete -parse-as-library \
  -module-cache-path "$ONECLIP_TEST_DIR/module-cache" \
  OneClip/RegionGeometry.swift Tests/RegionGeometryTests.swift \
  -o "$ONECLIP_TEST_DIR/geometry"
"$ONECLIP_TEST_DIR/geometry"
```

実画面や一般クリップボードを使う確認は、架空素材の内部試験と分けて明示的に実行します。
画面・クリップボードの内容を不具合報告やGitへ含めないでください。

設定撮影・画像内注釈に関係する架空サービスの回帰試験は `bash scripts/test_settings_capture.sh` で実行できます。
各コンパイル前に実行中ビルド・メモリ・ディスクを確認し、別ビルドがあれば停止します。
実画面取得・画面収録の許可要求・一般クリップボードの操作は行いません。
