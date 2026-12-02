#!/usr/bin/env bash
# Milestone 0: prove the download-while-serving pipeline.
#   yt-dlp -J (one extraction)  ->  two yt-dlp downloads into FIFOs  ->  ffmpeg remux to fMP4 HLS
# Runs inside the "media" image (see `make spike`), or anywhere with yt-dlp, ffmpeg and python3.
#
# Usage: spike-hls.sh <videoId> [outDir]
# Env:   POT_URL (default http://pot-provider:4416), MAX_HEIGHT (default 1080)
set -euo pipefail

VIDEO_ID="${1:?usage: spike-hls.sh <videoId> [outDir]}"
OUT="${2:-/out}/${VIDEO_ID}"
POT_URL="${POT_URL:-http://pot-provider:4416}"
MAX_HEIGHT="${MAX_HEIGHT:-1080}"
FORMAT="bv[vcodec^=avc1][height<=${MAX_HEIGHT}][protocol=https]+ba[acodec^=mp4a][protocol=https]"
YTDLP=(yt-dlp --no-playlist --extractor-args "youtubepot-bgutilhttp:base_url=${POT_URL}")

rm -rf "$OUT"; mkdir -p "$OUT"; cd "$OUT"
log() { printf '[%s] %s\n' "$(date +%T)" "$*"; }

log "extracting $VIDEO_ID"
"${YTDLP[@]}" -J -f "$FORMAT" "https://www.youtube.com/watch?v=${VIDEO_ID}" > info.json

read -r VID AID DURATION HEIGHT < <(python3 - <<'PY'
import json
info = json.load(open("info.json"))
video, audio = info["requested_formats"]
print(video["format_id"], audio["format_id"], info.get("duration") or 0, video.get("height"))
PY
)
log "formats video=$VID (${HEIGHT}p) audio=$AID duration=${DURATION}s"

mkfifo video.fifo audio.fifo
"${YTDLP[@]}" --load-info-json info.json -f "$VID" -q --no-progress -o - > video.fifo 2> video.log &
VPID=$!
"${YTDLP[@]}" --load-info-json info.json -f "$AID" -q --no-progress -o - > audio.fifo 2> audio.log &
APID=$!
trap 'kill $VPID $APID 2>/dev/null || true' EXIT

# Report when the playlist first becomes playable (>= 2 segments), while ffmpeg is still running.
START=$(date +%s)
(
  while [ ! -f index.m3u8 ] || [ "$(grep -c '^seg_' index.m3u8)" -lt 2 ]; do sleep 0.2; done
  log "PLAYABLE after $(( $(date +%s) - START ))s (2 segments listed, download still running)"
) &

log "remuxing to HLS"
ffmpeg -hide_banner -loglevel warning -nostats \
  -i video.fifo -i audio.fifo \
  -map 0:v:0 -map 1:a:0 -c copy \
  -f hls -hls_time 6 -hls_list_size 0 -hls_playlist_type event \
  -hls_segment_type fmp4 -hls_fmp4_init_filename init.mp4 \
  -hls_segment_filename 'seg_%05d.m4s' -hls_flags independent_segments \
  index.m3u8

wait $VPID $APID
rm -f video.fifo audio.fifo
log "DONE in $(( $(date +%s) - START ))s: $(grep -c '^seg_' index.m3u8) segments, $(du -sh . | cut -f1)"
tail -n 1 index.m3u8
