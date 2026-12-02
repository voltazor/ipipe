#!/usr/bin/env bash
# Bump yt-dlp and the bgutil PO-token provider to their latest releases, rebuild, restart, smoke test.
# The bgutil plugin (pip) and provider (container) must be the same version, so both follow one number.
#
# Usage: upgrade-ytdlp.sh [--sync-only]   (--sync-only: rebuild from the pins as they are, e.g. after a rollback)
set -euo pipefail
cd "$(dirname "$0")/.."
REQ=server/ytdlp/requirements.txt

latest() { curl -fsS "https://pypi.org/pypi/$1/json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["info"]["version"])'; }
pinned() { grep -E "^$1(\[[a-z,]+\])?==" "$REQ" | sed 's/.*==//'; }

if [ "${1:-}" != "--sync-only" ]; then
  ytdlp="$(latest yt-dlp)"; bgutil="$(latest bgutil-ytdlp-pot-provider)"
  echo "yt-dlp $(pinned yt-dlp) -> $ytdlp, bgutil $(pinned bgutil-ytdlp-pot-provider) -> $bgutil"
  sed -i.bak -E "s/^(yt-dlp\[default\])==.*/\1==$ytdlp/; s/^(bgutil-ytdlp-pot-provider)==.*/\1==$bgutil/" "$REQ" && rm "$REQ.bak"
fi

# Keep the provider image tag in .env equal to the pinned plugin version.
bgutil="$(pinned bgutil-ytdlp-pot-provider)"
[ -f .env ] || cp .env.example .env
for file in .env .env.example; do
  sed -i.bak -E "s/^BGUTIL_TAG=.*/BGUTIL_TAG=$bgutil/" "$file" && rm "$file.bak"
done

docker compose up -d --build
sleep 3
./scripts/smoke.sh
echo "Upgrade verified. Commit $REQ and .env.example to make it the new rollback point."
