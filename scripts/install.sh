#!/bin/bash
# 링크 관리자(SymlinkKeeper)를 Release로 빌드해서 /Applications에 설치하고 Finder 서비스 메뉴를 갱신한다.
# 사용법: scripts/install.sh
set -euo pipefail

cd "$(dirname "$0")/.."
APP_NAME="SymlinkKeeper"
BUNDLE_ID="com.ryan.SymlinkKeeper"
DEST="/Applications/$APP_NAME.app"
BUILT="build/DerivedData/Build/Products/Release/$APP_NAME.app"

echo "▶︎ 핵심 로직 테스트"
(cd Packages/LinkKeeperCore && swift test 2>&1 | tail -1)

echo "▶︎ Release 빌드"
SIGN_ARGS=()
if [ "${LK_ADHOC_SIGN:-}" = "1" ] || ! security find-identity -v -p codesigning | grep -q "Apple Development"; then
    # 개발 인증서가 없거나 만료됐으면 임시(ad-hoc) 서명으로. macOS가 권한을 다시 물을 수 있다.
    echo "  ⚠️ 유효한 Apple Development 인증서가 없어 임시 서명으로 빌드합니다."
    SIGN_ARGS=(CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_STYLE=Manual)
fi
xcodebuild -project "$APP_NAME.xcodeproj" -scheme "$APP_NAME" -configuration Release \
    -destination "platform=macOS,arch=arm64" -derivedDataPath build/DerivedData -quiet build ${SIGN_ARGS[@]+"${SIGN_ARGS[@]}"}

if pgrep -xq "$APP_NAME"; then
    echo "▶︎ 실행 중인 앱 종료"
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" || true
    for _ in {1..20}; do pgrep -xq "$APP_NAME" || break; sleep 0.5; done
    if pgrep -xq "$APP_NAME"; then
        echo "앱이 종료되지 않았습니다 (작업 중일 수 있음). 작업이 끝난 뒤 다시 실행하세요." >&2
        exit 1
    fi
fi

echo "▶︎ $DEST 에 설치"
rm -rf "$DEST"
ditto "$BUILT" "$DEST"

echo "▶︎ Finder 서비스 메뉴·아이콘 갱신"
touch "$DEST"   # 수정 시각이 바뀌어야 Dock·Finder가 아이콘을 다시 읽는다
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST"
/System/Library/CoreServices/pbs -flush
/System/Library/CoreServices/pbs -update

open "$DEST"
echo
echo "✅ 설치 완료. Finder에서 폴더를 우클릭 → 서비스(또는 빠른 동작 아래) → '외장 디스크로 옮기기 (원래 자리엔 링크)…'"
echo "   메뉴가 안 보이면: 시스템 설정 › 키보드 › 키보드 단축키… › 서비스 › 파일 및 폴더 에서 켜세요."
