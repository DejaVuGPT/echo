#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Echo"
INSTALL_DIR="${ECHO_INSTALL_DIR:-/Applications}"
SKIP_TESTS=false
LAUNCH_APP=true

usage() {
  cat <<'EOF'
Usage: ./scripts/install.sh [options]

Run tests, build build/Echo.app, stop any running Echo process,
install to /Applications/Echo.app, and relaunch.

Options:
  --skip-tests      Skip `swift run echo-tests` before building
  --no-launch       Install without launching Echo.app afterward
  --dest <dir>      Target applications directory (default: /Applications)
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-tests)
      SKIP_TESTS=true
      shift
      ;;
    --no-launch)
      LAUNCH_APP=false
      shift
      ;;
    --dest)
      if [[ $# -lt 2 ]]; then
        echo "Error: --dest requires a directory path" >&2
        exit 1
      fi
      INSTALL_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

INSTALL_APP="${INSTALL_DIR%/}/${APP_NAME}.app"
cd "$ROOT_DIR"

if [[ "$SKIP_TESTS" == false ]]; then
  echo "==> Running unit tests..."
  swift run echo-tests
fi

"$ROOT_DIR/scripts/build-app.sh"

if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
  echo "==> Stopping running $APP_NAME..."
  pkill -x "$APP_NAME" || true
  for _ in {1..20}; do
    if ! pgrep -x "$APP_NAME" >/dev/null 2>&1; then
      break
    fi
    sleep 0.1
  done
  if pgrep -x "$APP_NAME" >/dev/null 2>&1; then
    pkill -9 -x "$APP_NAME" || true
    sleep 0.2
  fi
fi

echo "==> Installing to $INSTALL_APP..."
mkdir -p "$INSTALL_DIR"
rm -rf "$INSTALL_APP"
ditto "$ROOT_DIR/build/${APP_NAME}.app" "$INSTALL_APP"

if [[ "$LAUNCH_APP" == true ]]; then
  echo "==> Launching $INSTALL_APP..."
  open "$INSTALL_APP"
fi

echo "==> Installed: $INSTALL_APP"
