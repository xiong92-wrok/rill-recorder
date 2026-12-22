#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRODUCT="RillRecorder"
APP_NAME="Rill Recorder"
MODE="${1:-native}"

case "$MODE" in
  native)
    ARCHES=("$(uname -m)")
    ;;
  arm64|x86_64)
    ARCHES=("$MODE")
    ;;
  universal)
    ARCHES=(arm64 x86_64)
    ;;
  *)
    echo "用法: $0 [native|arm64|x86_64|universal]" >&2
    exit 2
    ;;
esac

cd "$ROOT"
STAGE_DIR="$ROOT/.build/rill-package"
mkdir -p "$STAGE_DIR"

OUTPUTS=()
EXTRA_BUILD_ARGS=()
if [ -n "${SWIFT_BUILD_EXTRA_ARGS:-}" ]; then
  read -r -a EXTRA_BUILD_ARGS <<< "$SWIFT_BUILD_EXTRA_ARGS"
fi
for ARCH in "${ARCHES[@]}"; do
  swift build "${EXTRA_BUILD_ARGS[@]}" -c release --product "$PRODUCT" --arch "$ARCH"
  BIN_DIR="$(swift build "${EXTRA_BUILD_ARGS[@]}" -c release --arch "$ARCH" --show-bin-path)"
  STAGED="$STAGE_DIR/$PRODUCT-$ARCH"
  cp "$BIN_DIR/$PRODUCT" "$STAGED"
  OUTPUTS+=("$STAGED")
done

APP_DIR="$ROOT/dist/$APP_NAME.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"

if [ "${#OUTPUTS[@]}" -eq 1 ]; then
  cp "${OUTPUTS[0]}" "$APP_DIR/Contents/MacOS/$PRODUCT"
else
  lipo -create "${OUTPUTS[@]}" -output "$APP_DIR/Contents/MacOS/$PRODUCT"
fi

cp "$ROOT/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
chmod +x "$APP_DIR/Contents/MacOS/$PRODUCT"

codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo "已生成: $APP_DIR"
