#!/bin/bash
# READMEの機能紹介画像を再生成する。架空素材と製品の合成・注釈処理だけを使い、画面収録の許可は不要。
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d -t oneclip-readme-images)"
if ps -axo comm= | grep -E 'xcodebuild|swift-frontend|swift-build'; then echo 'Another build is active.' >&2; exit 1; fi
sed 's/^@main$//' OneClip/OneClipApp.swift > "$work/OneClipApp.swift"
sources=()
for source in OneClip/*.swift; do
    [[ "$source" == OneClip/OneClipApp.swift ]] || sources+=("$source")
done
xcrun swiftc -swift-version 6 -parse-as-library -module-cache-path "$work/module-cache" \
    "${sources[@]}" "$work/OneClipApp.swift" scripts/readme_images.swift -o "$work/images"
"$work/images" "${1:-docs/images}"
