#!/usr/bin/env bash
# Builds the minerva-webhooks helper (../relay/cmd/minerva-webhooks) for Linux into the
# destination directory (next to the Minerva binary, where lib/webhooks/webhooks.dart looks).
# Without Go or the relay sources the app still builds, just without webhooks.
set -euo pipefail

dest_dir="${1:?usage: build_webhooks_helper.sh <dest_dir>}"
script_dir="$(cd "$(dirname "$0")" && pwd)"
src="$script_dir/../../relay"
dest="$dest_dir/minerva-webhooks"

if [ ! -d "$src" ]; then
  echo "warning: relay sources not found at $src; Minerva is built without webhooks (minerva-webhooks)." >&2
  exit 0
fi

if ! command -v go >/dev/null 2>&1; then
  echo "warning: Go not found; Minerva is built without webhooks (minerva-webhooks)." >&2
  exit 0
fi

mkdir -p "$dest_dir"
cd "$src"
CGO_ENABLED=0 GOTOOLCHAIN=local \
  go build -trimpath -ldflags='-s -w' -o "$dest" ./cmd/minerva-webhooks
chmod 755 "$dest"
