#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_NAME="YidongKeepAlive.app"
APP_BUNDLE="$DIST_DIR/$APP_NAME"
BIN_NAME="YidongKeepAlive"

INSTALL=false
UNIVERSAL=false

for arg in "$@"; do
  case "$arg" in
    --install)   INSTALL=true ;;
    --universal) UNIVERSAL=true ;;
    -h|--help)
      cat <<'EOF'
Usage: ./scripts/build.sh [options]

Options:
  --install     构建完成后安装到 ~/Applications/YidongKeepAlive.app
  --universal   构建 Apple Silicon + Intel 通用二进制 (arm64 + x86_64)
  -h, --help    显示帮助
EOF
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "==> Preparing app bundle at $APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$ROOT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

echo "==> Generating AppIcon.icns"
ICONSET="$(mktemp -d)/YidongKeepAlive.iconset"
mkdir -p "$ICONSET"
swift "$ROOT_DIR/scripts/make-icon.swift" "$ICONSET"
iconutil -c icns "$ICONSET" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

COMMON_FLAGS=(
  -O
  -swift-version 5
  -framework AppKit
  -framework SwiftUI
  -framework CoreGraphics
  -framework IOKit
)

if [ "$UNIVERSAL" = true ]; then
  echo "==> Compiling universal binary (arm64 + x86_64)"
  TMP_BUILD="$(mktemp -d)"
  swiftc "${COMMON_FLAGS[@]}" -target arm64-apple-macos13.0 \
    "$ROOT_DIR/Sources/main.swift" -o "$TMP_BUILD/${BIN_NAME}-arm64"
  swiftc "${COMMON_FLAGS[@]}" -target x86_64-apple-macos13.0 \
    "$ROOT_DIR/Sources/main.swift" -o "$TMP_BUILD/${BIN_NAME}-x86_64"
  lipo -create "$TMP_BUILD/${BIN_NAME}-arm64" "$TMP_BUILD/${BIN_NAME}-x86_64" \
    -output "$APP_BUNDLE/Contents/MacOS/$BIN_NAME"
  rm -rf "$TMP_BUILD"
else
  ARCH="$(uname -m)"
  echo "==> Compiling native binary ($ARCH)"
  swiftc "${COMMON_FLAGS[@]}" \
    "$ROOT_DIR/Sources/main.swift" -o "$APP_BUNDLE/Contents/MacOS/$BIN_NAME"
fi

chmod +x "$APP_BUNDLE/Contents/MacOS/$BIN_NAME"

echo "==> Ad-hoc code signing"
codesign --force --deep --sign - "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "==> Built successfully: $APP_BUNDLE"

if [ "$INSTALL" = true ]; then
  TARGET="$HOME/Applications/$APP_NAME"
  echo "==> Installing to $TARGET"
  if pkill -x "$BIN_NAME" 2>/dev/null; then
    sleep 0.6
  fi
  mkdir -p "$HOME/Applications"
  rm -rf "$TARGET"
  cp -R "$APP_BUNDLE" "$TARGET"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$TARGET"
  echo "==> Installed: $TARGET"
  echo "    Run: open \"$TARGET\""
fi
