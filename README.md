# iPipe — personal YouTube client

A single-user YouTube client for iPhone, in two parts:

- **`server/`** runs at home on a residential IP. Given a video ID it downloads the video with yt-dlp and serves
  it as HLS, playable a few seconds after the request while the download continues. It holds no YouTube account.
- **`ios/`** is a sideloaded SwiftUI app. It talks to the YouTube Data API itself (OAuth on the phone) for
  subscriptions, the feed, details, likes, comments and search, and plays video from the home server over Tailscale.

```
iPhone app ── OAuth + Data API v3 ──────────────▶ Google
     │
     └─ Tailscale (HTTPS) ─▶ home server ─ yt-dlp + PO-token provider ─▶ YouTube
                              ffmpeg remux → HLS cache
```

The server API is specified in [docs/api.md](docs/api.md).

## 1. Home server

Needs Docker with Compose, and Tailscale on the host.

```sh
cp .env.example .env
# set API_TOKEN to a long random string, e.g. `openssl rand -hex 24`
make up        # builds and starts the server and the PO-token provider
make smoke     # prepares a short video end to end and checks playlist + segments
```

The server listens on `127.0.0.1:8080` only (change `PORT` in `.env` if that is taken). Publish it to your
tailnet over HTTPS:

```sh
tailscale serve --bg 8080
tailscale serve status        # shows https://<host>.<tailnet>.ts.net
```

HTTPS certificates and MagicDNS must be enabled for the tailnet (Tailscale admin console → DNS). Using the
`https://…ts.net` address matters: iOS refuses plain HTTP without an App Transport Security exception.

### LAN mode (no Tailscale)

If you only watch at home, the phone can reach the server directly over Wi-Fi. Set `BIND_ADDR=0.0.0.0` in `.env`,
run `make up`, and enter `http://<hostname>.local:<PORT>` (or the server's LAN IP) in the app's Settings. The app
allows plain HTTP for local addresses only, and iOS asks once for permission to use the local network.

In this mode anyone on the same network can reach the port, and the token travels unencrypted, so use it only on
a network you control. Both modes can be used side by side; the address in Settings decides.

Settings in `.env`:

| Variable | Default | Meaning |
|---|---|---|
| `API_TOKEN` | none, required | Bearer token the app sends. |
| `CACHE_DIR` | `./data/cache` | Where videos are kept on the host. |
| `CACHE_MAX_BYTES` | 20 GB | Least recently watched videos are deleted above this. |
| `MAX_HEIGHT` | `1080` | Highest resolution fetched. Only H.264 is used, which YouTube offers up to 1080p. |
| `MAX_CONCURRENT_JOBS` | `2` | Parallel downloads; further requests queue. |
| `BGUTIL_TAG` | pinned | PO-token provider image version; managed by `make upgrade-ytdlp`. |
| `PORT` | `8080` | Host port. |
| `BIND_ADDR` | `127.0.0.1` | Address the port is bound to; `0.0.0.0` for LAN mode. |

### Keeping yt-dlp working

YouTube changes often, and an outdated yt-dlp is the usual reason videos stop loading (`bot_check` or
`extract_failed` in the app).

```sh
make upgrade-ytdlp     # newest yt-dlp + matching PO-token provider, rebuild, restart, smoke test
make rollback-ytdlp    # back to the last committed versions
make versions
```

Versions are pinned in `server/ytdlp/requirements.txt` (yt-dlp and the bgutil plugin) and `BGUTIL_TAG` (provider
container, always the same version as the plugin). Commit those after a successful upgrade so the next rollback
has somewhere to go. Deno, the JavaScript runtime yt-dlp needs, is pinned by `DENO_VERSION` in `server/Dockerfile`.

## 2. Google Cloud project

1. Create a project at <https://console.cloud.google.com> and enable **YouTube Data API v3**.
2. Configure the OAuth consent screen: user type External, add the scope `…/auth/youtube.force-ssl`.
3. Set the publishing status to **In production**. No verification is needed for personal use (Google shows an
   "unverified app" warning once at sign-in). Left in "Testing", the sign-in expires every 7 days.
4. Create an OAuth client ID of type **iOS** with the bundle ID you will use for the app. Note the client ID.

## 3. iOS app

Needs a Mac with Xcode 16 or newer and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
cp ios/Config/Secrets.example.xcconfig ios/Config/Secrets.xcconfig
# fill in GOOGLE_CLIENT_ID, APP_BUNDLE_ID (same as in step 2) and DEVELOPMENT_TEAM
make ios-project
open ios/iPipe.xcodeproj
```

Select your iPhone and run. With a free Apple ID the app has to be re-installed from Xcode every 7 days; a paid
developer account makes that one year.

In the app: sign in with Google, then open **Settings**, enter the `https://…ts.net` address and the
`API_TOKEN`, and tap **Save and test**.

### API quota

The Data API allows 10,000 units a day. The app is built to stay far below that:

| Action | Cost | How the app limits it |
|---|---|---|
| Subscriptions feed | about 1 unit per refresh | Built from each channel's public RSS feed (free); the API is only asked for metadata of videos not seen before, 50 per unit. At most one refresh per 15 minutes unless you pull to refresh. |
| Subscription list | 1 per 50 channels | Cached for 24 hours. |
| Video details, your rating, a page of comments | 1 each | Cached for 6 hours, 10 minutes and 10 minutes. |
| Like / dislike, posting a comment or reply | 50 | Only on tap. |
| Search | 100 (+1) | Only when you submit, never while typing. Results cached 24 hours, so picking one of the recent searches kept on the main screen is usually free. Refused when fewer than 600 units remain. |

Settings shows the units used today, as counted by the app.

### Player

Swipe the video down (or use the button under it) to collapse the player into a bar above the tabs, where the
video keeps running; tap the bar or swipe it up to bring it back. The ✕ in the corner stops playback. The
full-screen button turns a landscape video sideways without the phone being turned.

### History

The **History** tab lists what was played in the app, with how far each video was watched. It is kept on the
phone only: the Data API gives no access to the account's YouTube watch history, in either direction.

### Downloads

**Download** under a video saves it into the app's storage as one MP4 file; Settings → **Downloads** lists what
is saved. A downloaded video plays from the phone and needs no server. The server first has to have the whole video,
then the file is transferred in the background, so the app can be left once the transfer has started.

### Shorts

Shorts are left out of the feed and channel pages (Settings → Hide Shorts). They are recognised from the channel
RSS feeds, which link them as `/shorts/<id>`; a channel whose RSS feed is failing is not filtered.

## Development

```sh
make test        # server unit tests (JDK 21)
make test-ios    # app logic tests; plain `swift test`, no Xcode or simulator needed
make spike       # the bare yt-dlp → FIFO → ffmpeg → HLS pipeline as a shell script
```

Layout:

```
server/                     Kotlin + Ktor
  src/main/kotlin/ytserver/
    api/                    routes, auth, health
    jobs/                   job state and scheduling (JobManager)
    media/                  yt-dlp + ffmpeg pipeline, playlist parsing
    cache/                  on-disk cache, LRU eviction
  ytdlp/requirements.txt    pinned yt-dlp toolchain
ios/
  App/                      app entry point
  YTKit/                    Swift package with everything else
    Sources/YTCore/         OAuth, Data API client, quota ledger, RSS, SQLite cache, media server client
    Sources/YTUI/           SwiftUI screens, the player, downloads
  project.yml               XcodeGen spec
scripts/                    smoke test, yt-dlp upgrade, pipeline spike
docs/api.md                 server API contract
```

How streaming during the download works: the server extracts once with `yt-dlp -J`, then runs two yt-dlp
downloads (H.264 video, AAC audio) into named pipes that a single `ffmpeg -c copy` reads and writes out as
fMP4 HLS segments. Nothing is transcoded, so it runs at download speed. The playlist grows as segments are
finished and is closed with `#EXT-X-ENDLIST` at the end.

## Limits

- No live streams, no age-restricted or members-only videos (those need an account on the server, which is
  excluded by design).
- 1080p maximum. Higher resolutions are VP9/AV1 only and would need transcoding or a different player path.
- Seeking ahead only works within what the server has downloaded so far; the server downloads much faster than
  real time, so this matters for the first seconds of long videos only.
