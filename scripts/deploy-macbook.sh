#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TARGET_HOST="${1:-${ECHO_MACBOOK_HOST:-}}"

if [[ -z "$TARGET_HOST" ]]; then
  echo "Usage: $0 <user@macbook-host>" >&2
  echo "Or set ECHO_MACBOOK_HOST environment variable." >&2
  exit 1
fi

"$ROOT_DIR/scripts/build-app.sh"

echo "==> Syncing build/Echo.app to ${TARGET_HOST}:/Applications/Echo.app ..."
rsync -az --delete "$ROOT_DIR/build/Echo.app/" "${TARGET_HOST}:/Applications/Echo.app/"

echo "==> Sync complete. Open /Applications/Echo.app on ${TARGET_HOST} to test."
