#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
APP_DIR="${APP_DIR:-/Applications/译镜.app}"
SIGN_MODE="${SIGN_MODE:-adhoc}"

cd "$SCRIPT_DIR"
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/SnapLens"

if [[ "$APP_DIR" == "/Applications/译镜.app" ]]; then
  pkill -f "译镜.app/Contents/MacOS/SnapLens" || true
  sleep 0.2
fi

rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_PATH" "$APP_DIR/Contents/MacOS/SnapLens"
cp "$SCRIPT_DIR/Packaging/Info.plist" "$APP_DIR/Contents/Info.plist"
cp "$SCRIPT_DIR/Packaging/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"
rm -rf "$SCRIPT_DIR/.build"

# 默认使用不含个人证书信息的本地 ad-hoc 签名（避免对外打包误带本机 Apple Development 证书与 Team ID）；本机自用可设 SIGN_MODE=development 以在重编后保持录屏权限
if [[ "$SIGN_MODE" == "development" ]]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development:/ {print $2; exit}')"
  if [[ -n "$SIGN_ID" ]]; then
    codesign --force --deep --options runtime --sign "$SIGN_ID" "$APP_DIR"
  else
    codesign --force --deep --sign - "$APP_DIR"
  fi
else
  codesign --force --deep --sign - "$APP_DIR"
fi

codesign --verify --deep --strict "$APP_DIR"
if [[ "$SIGN_MODE" != "development" ]]; then
  TEAM_LINE="$(codesign -dvv "$APP_DIR" 2>&1 | awk -F= '/^TeamIdentifier=/{print $2; exit}')"
  if [[ -n "$TEAM_LINE" && "$TEAM_LINE" != "not set" ]]; then
    echo "Unexpected TeamIdentifier ($TEAM_LINE) in ad-hoc build: $APP_DIR" >&2
    exit 1
  fi
fi
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true
touch "$APP_DIR"
echo "Built and verified: $APP_DIR"
