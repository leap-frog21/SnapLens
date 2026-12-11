#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="${0:A:h}"
APP_DIR="${APP_DIR:-/Applications/译镜.app}"
SIGN_MODE="${SIGN_MODE:-auto}"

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

# 默认优先使用本机钥匙串中的 Apple Development 证书固定签名（保证自用升级后无需重新授予录屏权限）；对外打包设 SIGN_MODE=adhoc 强制使用无个人信息的本地签名
if [[ "$SIGN_MODE" == "adhoc" ]]; then
  codesign --force --deep --sign - "$APP_DIR"
else
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk '/Apple Development:/ {print $2; exit}')"
  if [[ -n "$SIGN_ID" ]]; then
    codesign --force --deep --options runtime --sign "$SIGN_ID" "$APP_DIR"
  else
    codesign --force --deep --sign - "$APP_DIR"
  fi
fi

codesign --verify --deep --strict "$APP_DIR"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR" >/dev/null 2>&1 || true
touch "$APP_DIR"
echo "Built and verified: $APP_DIR"
