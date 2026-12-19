#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Echo"
BUNDLE_ID="${ECHO_BUNDLE_ID:-com.robbin.echo}"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/${APP_NAME}.app"
SIGN_IDENTITY="${ECHO_SIGN_IDENTITY:--}"

cd "$ROOT_DIR"

GIT_TAG="$(git describe --tags --abbrev=0 2>/dev/null || true)"
DEFAULT_VERSION="${GIT_TAG#v}"
if [[ -z "$DEFAULT_VERSION" ]]; then
  DEFAULT_VERSION="1.0.0"
fi

if [[ -n "${ECHO_VERSION:-}" ]]; then
  APP_VERSION="${ECHO_VERSION#v}"
  BUILD_DISPLAY_VERSION="v${APP_VERSION}"
else
  APP_VERSION="$DEFAULT_VERSION"
  if [[ -n "$GIT_TAG" ]]; then
    BUILD_DISPLAY_VERSION="$(git describe --tags --always --dirty 2>/dev/null || echo "v${APP_VERSION}")"
  else
    SHORT_SHA="$(git rev-parse --short HEAD 2>/dev/null || true)"
    if [[ -n "$SHORT_SHA" ]]; then
      BUILD_DISPLAY_VERSION="v${APP_VERSION} (${SHORT_SHA})"
    else
      BUILD_DISPLAY_VERSION="v${APP_VERSION}"
    fi
  fi
fi
BUNDLE_VERSION="$(git rev-list --count HEAD 2>/dev/null || echo "1")"

echo "==> Building release binary (EchoApp)..."
swift build -c release --product EchoApp

BIN_PATH="$(swift build -c release --show-bin-path)/EchoApp"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "Error: compiled binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "==> Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
if [[ -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
  cp "$ROOT_DIR/Resources/AppIcon.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${APP_VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUNDLE_VERSION}</string>
  <key>EchoBuildVersion</key>
  <string>${BUILD_DISPLAY_VERSION}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>Echo 需要访问麦克风以进行实时语音转文字。</string>
</dict>
</plist>
EOF

echo "==> Signing $APP_BUNDLE with identity: $SIGN_IDENTITY"
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --verbose=1 "$APP_BUNDLE"

echo "==> Done: $APP_BUNDLE (${BUILD_DISPLAY_VERSION}, build ${BUNDLE_VERSION})"
