#!/bin/bash
# docs/store/screenshots を再生成する。架空素材のみを使い、画面収録の許可は不要。
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d -t oneclip-store-shots)"
if ps -axo comm= | grep -E 'xcodebuild|swift-frontend|swift-build'; then echo 'Another build is active.' >&2; exit 1; fi
sed 's/^@main$//' OneClip/OneClipApp.swift > "$work/OneClipApp.swift"
sources=()
for source in OneClip/*.swift; do
    [[ "$source" == OneClip/OneClipApp.swift ]] || sources+=("$source")
done
xcrun swiftc -swift-version 6 -parse-as-library -D APP_STORE -module-cache-path "$work/module-cache" \
    "${sources[@]}" "$work/OneClipApp.swift" scripts/store_screenshots.swift -o "$work/shots"
"$work/shots" docs/store/screenshots
