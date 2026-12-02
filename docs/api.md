# Media server API (v1)

The server turns a YouTube video ID into an HLS stream. It never talks to the YouTube Data API and holds no
account credentials.

- Base URL: `https://<host>.<tailnet>.ts.net` (via `tailscale serve`; the container itself listens on `127.0.0.1:8080`).
- Every request needs `Authorization: Bearer <API_TOKEN>`. That includes playlist and segment requests, so the
  player must send the header too (`AVURLAssetHTTPHeaderFieldsKey` on iOS).
- Bodies are JSON except playlists and media segments.

## Endpoints

| Method | Path | Result |
|---|---|---|
| `POST` | `/v1/videos/{videoId}/prepare` | Idempotent. Starts a job, or returns the existing one; a `failed` job is restarted. `202` + Job while not ready, `200` + Job when `ready`. |
| `GET` | `/v1/videos/{videoId}` | `200` + Job, `404` if unknown. |
| `GET` | `/v1/videos` | `200` + `{ "videos": [Job], "usedBytes": n, "maxBytes": n }`, most recently used first. |
| `DELETE` | `/v1/videos/{videoId}` | Cancels a running job and deletes its files. `204`, or `404` if unknown. |
| `GET` | `/v1/videos/{videoId}/hls/index.m3u8` | The playlist (`application/vnd.apple.mpegurl`, `Cache-Control: no-store`). `409 not_playable` until the job is `playable`. |
| `GET` | `/v1/videos/{videoId}/hls/{file}` | `init.mp4` or `seg_NNNNN.m4s`. Range requests supported. |
| `GET` | `/v1/videos/{videoId}/download` | The whole video as one MP4 file (`video/mp4`, with `Content-Length`), for saving on the phone. It is the init segment followed by all media segments. `409 not_ready` until the job is `ready`. |
| `GET` | `/v1/health` | `{ "status": "ok" \| "degraded", "ytDlpVersion", "ffmpegVersion", "potProviderOk", "cache": { "usedBytes", "maxBytes" } }` |

`videoId` must match `^[A-Za-z0-9_-]{11}$`.

## Job

```json
{
  "videoId": "aqz-KE-bpKQ",
  "state": "downloading",
  "playable": true,
  "progress": 0.42,
  "durationSeconds": 635.0,
  "availableSeconds": 266.7,
  "sizeBytes": 112345678,
  "height": 1080,
  "title": "Big Buck Bunny",
  "channelTitle": "Blender",
  "playlistUrl": "/v1/videos/aqz-KE-bpKQ/hls/index.m3u8",
  "error": null,
  "createdAt": "2026-11-12T00:00:46.739Z",
  "lastAccessedAt": "2026-11-12T00:00:52.096Z"
}
```

| Field | Meaning |
|---|---|
| `state` | `queued` (waiting for a free slot) → `downloading` → `ready`, or `failed`. |
| `playable` | True once the playlist lists two segments (or the video is `ready`). Start the player now; do not wait for `ready`. |
| `progress` | `availableSeconds / durationSeconds`, capped at 0.99 until `ready` (then 1.0). |
| `availableSeconds` | Seconds of video the playlist currently covers. Seeking works within this range. |
| `durationSeconds`, `height`, `title`, `channelTitle` | Known once extraction has finished (a few seconds into `downloading`); `null` before. Videos cached by a server version without the title fields keep `null` there. |
| `playlistUrl` | Path relative to the base URL. |
| `error` | `null`, or `{ "code", "message" }` when `failed`. |

Poll `GET /v1/videos/{videoId}` about once a second while the state is `queued` or `downloading`.

### Playlist behaviour

While downloading, the playlist is an HLS EVENT playlist that only grows, served with
`#EXT-X-START:TIME-OFFSET=0` so players begin at the start rather than at the live edge. When the download
finishes it ends with `#EXT-X-ENDLIST` and is an ordinary VOD playlist. Video is H.264 up to `MAX_HEIGHT`
(default 1080), audio is stereo AAC, both copied without transcoding into fMP4 segments.

## Errors

Non-2xx responses carry `{ "error": { "code": "...", "message": "..." } }`.

| HTTP | `code` | When |
|---|---|---|
| 400 | `invalid_video_id` | Malformed video ID. |
| 401 | `unauthorized` | Missing or wrong bearer token. |
| 404 | `not_found` | Unknown video, file, or route. |
| 409 | `not_playable` | Playlist requested before `playable`. |
| 409 | `not_ready` | Download requested before `ready`. |
| 500 | `internal` | Unexpected server error. |

Job failure codes (`job.error.code`):

| `code` | Meaning |
|---|---|
| `unavailable` | Private, deleted, region-blocked, or members-only. |
| `age_restricted` | Needs a signed-in account, which the server deliberately does not have. |
| `live_unsupported` | Live stream or upcoming premiere. |
| `bot_check` | YouTube demanded sign-in to prove it is not a bot. Usually fixed by `make upgrade-ytdlp`. |
| `no_compatible_format` | No H.264 + AAC streams within `MAX_HEIGHT`. |
| `extract_failed` | Any other yt-dlp extraction error. Try `make upgrade-ytdlp`. |
| `download_failed` | The download or remux stopped early. `POST prepare` again to retry. |
| `internal` | Server bug. |

## Server behaviour

- One job per video ID. At most `MAX_CONCURRENT_JOBS` (default 2) run at once; the rest wait in order.
- Finished videos stay in the cache. After each finished job and every 10 minutes, the least recently used
  videos are deleted until the cache is under `CACHE_MAX_BYTES` (default 20 GB). Videos accessed in the last
  10 minutes and running jobs are never evicted. Fetching the playlist or a segment counts as access.
- After a restart, finished videos are still available; downloads that were in progress are discarded.
