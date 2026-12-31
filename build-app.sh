#!/bin/bash
# dist/AgentDesk.app 을 만든다.
set -euo pipefail
cd "$(dirname "$0")"
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
# 배포한 앱에 빌드한 사람의 폴더 경로가 남지 않게 한다.
swift build -c release -Xswiftc -file-prefix-map -Xswiftc "$PWD=/AgentDesk"
APP=dist/AgentDesk.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/checkouts/SwiftTerm/LICENSE "$APP/Contents/Resources/SwiftTerm-LICENSE.txt"
cp "$(swift build -c release --show-bin-path)/AgentDesk" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
strip -S -x "$APP/Contents/MacOS/AgentDesk"
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"
codesign --force --sign - "$APP"
echo "완성: $PWD/$APP"
