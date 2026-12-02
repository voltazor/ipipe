#!/usr/bin/env bash
# End-to-end check of a running server: prepare a video, wait until it is playable,
# fetch the playlist and its first segment, then wait until it is ready.
#
# Usage: smoke.sh [videoId]
# Env:   BASE_URL (default http://127.0.0.1:$PORT), API_TOKEN (default: from .env), KEEP=1 to keep the video cached
set -euo pipefail
cd "$(dirname "$0")/.."
[ -f .env ] && set -a && . ./.env && set +a

VIDEO_ID="${1:-jNQXAC9IVRw}"
BASE_URL="${BASE_URL:-http://127.0.0.1:${PORT:-8080}}"
AUTH=(-H "Authorization: Bearer ${API_TOKEN:?API_TOKEN is not set}")
api() { curl -fsS "${AUTH[@]}" "$@"; }
field() { python3 -c 'import json,sys; v=json.load(sys.stdin)[sys.argv[1]]; print(json.dumps(v) if isinstance(v,(dict,bool)) or v is None else v)' "$1"; }

echo "health: $(api "$BASE_URL/v1/health")"
api -X DELETE "$BASE_URL/v1/videos/$VIDEO_ID" 2>/dev/null || true
api -X POST "$BASE_URL/v1/videos/$VIDEO_ID/prepare" >/dev/null

wait_for() { # wait_for <field> <value> <timeoutSeconds>
  for _ in $(seq "$(( $3 * 2 ))"); do
    job="$(api "$BASE_URL/v1/videos/$VIDEO_ID")"
    if [ "$(field state <<<"$job")" = failed ]; then echo "FAILED: $(field error <<<"$job")"; exit 1; fi
    if [ "$(field "$1" <<<"$job")" = "$2" ]; then return 0; fi
    sleep 0.5
  done
  echo "TIMEOUT waiting for $1=$2: $job"; exit 1
}

start=$(date +%s)
wait_for playable true 60
echo "playable after $(( $(date +%s) - start ))s"
playlist="$(api "$BASE_URL/v1/videos/$VIDEO_ID/hls/index.m3u8")"
grep -q '#EXT-X-MAP:URI="init.mp4"' <<<"$playlist"
segment="$(grep -m1 '^seg_' <<<"$playlist")"
api -o /dev/null "$BASE_URL/v1/videos/$VIDEO_ID/hls/init.mp4"
bytes="$(api -o /dev/null -w '%{size_download}' "$BASE_URL/v1/videos/$VIDEO_ID/hls/$segment")"
[ "$bytes" -gt 0 ]
echo "playlist ok, $segment is $bytes bytes"

wait_for state ready 600
echo "ready after $(( $(date +%s) - start ))s: $job"
api "$BASE_URL/v1/videos/$VIDEO_ID/hls/index.m3u8" | grep -q '#EXT-X-ENDLIST'
[ "${KEEP:-0}" = 1 ] || api -X DELETE "$BASE_URL/v1/videos/$VIDEO_ID"
echo "SMOKE OK"
