# Roku Remote

A native macOS remote for Roku TVs — plus a CLI and an agent skill. Controls Roku over ECP and YouTube over the Lounge API (speed, seek, captions, queue, now playing).

![TV Remote, light](docs/screenshot-light.png)

## What it does

- **Remote**: D-pad + OK, Back, Home, volume, mute, power on/off, open YouTube. Keyboard: space, arrows, return, ⇧←/⇧→ (±5 s), −/+, M, C, N (next), P (previous).
- **Now playing** (YouTube): thumbnail, title, channel, a seek bar you can click or drag, speed. Click the title to open the video in your browser at the current time.
- **Next / previous**: ⏭ plays the first video in *To watch*, or — when that is empty — YouTube's own next pick (hover shows which); ⏮ is YouTube's previous.
- **YouTube controls**: back/forward 5 and 30 s, 1× / 1.5× / 2×, captions on/off (and off by default for new videos), play/pause without the control bar lingering on screen.
- **To watch / Watched** (a local *watch later*): paste one or many links → *play next* / *add to end*; drag or ↑↓ to reorder; × with undo. When the current video ends, the next one starts. Videos that played move to *Watched* with when and how far — click to continue where you stopped (right-click: from the start, add back, delete). Nothing is cleared automatically.
- **YouTube Watch later sync** (through the Chrome extension, ⋯ menu): send everything in *To watch* to your YouTube *Watch later*, or import *Watch later* into *To watch* (in order, no duplicates).
- **Back to where you were**: if a long video (> 3 min) gets closed or replaced by accident, one click restores it at the same time and speed; the last three are kept (TV menu).
- **Chrome extension**: right-click any YouTube video, link or page → *Play on TV now* / *Play next on TV* / *Add to TV queue*; a toolbar popup shows what's on the TV and the queue.
- **CLI** (`cli/roku`) and an **agent skill** (`skill/SKILL.md`) so Claude or another agent can drive the TV.
- Chinese or English UI (follows the system, or View → Language). Light by default; dark in the View menu.

## How it talks to the TV

| | |
|---|---|
| **Roku ECP** (`http://<tv>:8060`, LAN) | keys, apps, starting a video (also Shorts), play/pause, power, status |
| **YouTube Lounge API** (what phones use to cast, via [pyytlounge](https://github.com/FabioGNR/pyytlounge)) | now playing, position, speed, seek, captions, next/previous, fallback for starting a video |
| **YouTube oEmbed** | titles and channels (no API key) |

The TV is found with SSDP; set `ROKU_IP` to skip discovery. The app keeps one Lounge session open (with a heartbeat, and it reconnects after sleep), caches the pairing token in `~/Library/Caches/roku-remote/`, and sends ECP from the app itself over keep-alive HTTP. Play/pause goes over ECP because it is the fastest path; each press logs how long the TV took to actually change state. A video is started with an ECP launch; if the TV doesn't report it playing within a few seconds, the app tries Lounge once, then skips to the next queued video, and sets your speed again afterwards. The queue advances only on an end the app saw itself (the same video going from playing to ended in the current session) — never on the first state after the app starts or reconnects.

## Install

Requirements: macOS 14+, Xcode Command Line Tools (`xcode-select --install`), Python 3 (the YouTube part installs `pyytlounge` into its own venv on first use).

```sh
git clone https://github.com/yizhouyu/roku-remote
cd roku-remote
./build.sh          # builds ~/Applications/TV Remote.app (shows up in Launchpad and Spotlight)
```

**First launch.** The app is ad-hoc signed, not notarized. If macOS says it can't verify the developer: in Finder open `~/Applications`, right-click **TV Remote → Open → Open** (or System Settings → Privacy & Security → *Open Anyway*). Once. If macOS asks to let TV Remote find devices on your local network, click **Allow**.

**On the TV.** Settings → System → Advanced system settings → **Control by mobile apps** → Network access: **Permissive** (or Default). Open YouTube on the TV once so the app can pair with it. Turning on **Fast TV Start** (Settings → System → Power) keeps the TV reachable in standby; a wired connection is steadier than Wi-Fi.

### Chrome extension

`build.sh` copies it to `~/Library/Application Support/TV Remote/chrome-extension`.

1. `chrome://extensions` → Developer mode → **Load unpacked** → pick that folder.
2. In TV Remote's app menu choose **Copy Browser Extension Key**, paste it into the extension's options page, press **Save & test**.
3. Right-click a YouTube video → *Play on TV now* / *Play next on TV* / *Add to TV queue*, or use the toolbar popup.

The app listens on `127.0.0.1:47615` only and rejects requests without the key. The extension updates itself when you rebuild (it reloads when the copy on disk is newer). The popup shows the TV, *To watch* and *Watched*, with a small ⏭.

**Watch later sync is unofficial.** YouTube's Data API can't read or write *Watch later* (since 2016), so the extension uses the YouTube website's own internal endpoints (`youtubei/v1/browse`, `browse/edit_playlist`) inside a youtube.com tab, signed in as whoever is signed in to YouTube in that Chrome. The app opens that tab in the background, the extension does the job and closes it. No cookie or credential is stored anywhere. A YouTube redesign may break it. Scripts can use the same path: `POST 127.0.0.1:47615/watch-later` with `{"kind": "read" | "add" | "remove", "videos": [id, …]}` and the `X-TV-Token` header.

## CLI

```sh
cli/roku status                 # power, active app, play state, position
cli/roku youtube <id|url>       # play a video
cli/roku key VolumeUp 3         # any ECP key: Home, Back, Select, Up/Down/Left/Right, PowerOff, …
cli/roku pause | play
cli/roku yt speed 2             # 0.25–2
cli/roku yt seek-rel -10        # also: seek <s>, now, cc on|off, play-video <id> [s], add-video <id>, watch
cli/roku yt next | prev         # YouTube's own next / previous video
cli/roku apps                   # installed apps and their ids (YouTube is 837)
```

`skill/SKILL.md` describes the same commands for an AI agent.

## Local data

Everything stays on your Mac, in `~/Library/Application Support/TV Remote/`: `queue.json` (to watch), `watched.json`, `last_video.json` (recent long videos), a `.backup.json` copy of each list made at launch, and `usage.jsonl` — one line per button press (action, mouse/keyboard/menu, latency; no titles or links), so you can see which buttons you use and rearrange the layout. `python3 usage_report.py` summarizes it (top buttons, hours, repeated presses, common sequences, failures, real latency by idle time; output is in Chinese for now).

## Known limits

- YouTube's speed tops out at **2×** on TVs.
- Roku can't take screenshots, and outside YouTube there is no title or position.
- Other apps' in-app menus (Netflix subtitles, quality, …) have no API.
- The queue advances only while the app is running.
- Burned-in subtitles can't be turned off; the captions button controls YouTube's caption tracks.

## License

MIT
