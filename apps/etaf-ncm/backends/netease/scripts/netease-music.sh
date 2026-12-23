#!/usr/bin/env bash
# netease-music — NetEase Cloud Music CLI entrypoint.
# Resolves symlinks, strips proxy env vars for domestic streams, and execs
# scripts/netease_cli.py in a single Python process.
set -euo pipefail

SELF="${BASH_SOURCE[0]}"
while [ -L "$SELF" ]; do
  DIR="$(cd -P "$(dirname "$SELF")" && pwd)"
  TARGET="$(readlink "$SELF")"
  case "$TARGET" in
    /*) SELF="$TARGET" ;;
    *)  SELF="$DIR/$TARGET" ;;
  esac
done
SCRIPT_DIR="$(cd -P "$(dirname "$SELF")" && pwd)"

unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy 2>/dev/null || true
export NO_PROXY="music.163.com,.163.com,.126.net,.127.net,localhost,127.0.0.1${NO_PROXY:+,$NO_PROXY}"
export no_proxy="$NO_PROXY"

exec python3 "$SCRIPT_DIR/netease_cli.py" "$@"
