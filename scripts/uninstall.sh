#!/bin/bash
# 앱만 지운다. 링크와 외장 디스크의 데이터, 기록(~/Library/Application Support/SymlinkKeeper)은 그대로 둔다.
set -euo pipefail
APP_NAME="SymlinkKeeper"
DEST="/Applications/$APP_NAME.app"

osascript -e 'tell application id "com.ryan.SymlinkKeeper" to quit' 2>/dev/null || true
sleep 1
if [ -d "$DEST" ]; then
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$DEST" || true
    rm -rf "$DEST"
fi
/System/Library/CoreServices/pbs -flush
/System/Library/CoreServices/pbs -update
echo "앱을 지웠습니다. 기록은 ~/Library/Application Support/$APP_NAME 에 남아 있습니다."
