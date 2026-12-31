#!/bin/bash
# 빌드해서 응용 프로그램 폴더에 설치한다. 업데이트할 때도 다시 실행하면 된다.
# 대화 기록과 설정은 앱 밖에 저장되므로 그대로 남는다.
set -euo pipefail
cd "$(dirname "$0")"
TARGET=/Applications/AgentDesk.app
NEW=/Applications/.AgentDesk-new.app
if pgrep -xq AgentDesk; then
  echo "AgentDesk가 실행 중입니다. 종료한 뒤 다시 실행해 주세요." >&2
  exit 1
fi
if [ -e "$TARGET" ] && [ "$(defaults read "$TARGET/Contents/Info" CFBundleIdentifier 2>/dev/null)" != local.agentdesk.app ]; then
  echo "$TARGET 은 다른 앱이라 덮어쓰지 않습니다." >&2
  exit 1
fi
./build-app.sh
# 복사가 끝난 뒤에 바꿔 넣어, 도중에 실패해도 기존 앱이 남게 한다.
rm -rf "$NEW"
ditto dist/AgentDesk.app "$NEW"
codesign --verify --strict "$NEW"
rm -rf "$TARGET"
mv "$NEW" "$TARGET"
# 같은 앱이 두 개로 보이지 않게 빌드 사본은 지운다.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u "$PWD/dist/AgentDesk.app" 2>/dev/null || true
rm -rf dist/AgentDesk.app
"$LSREGISTER" -f "$TARGET"
echo "설치 완료: $TARGET"
