---
name: roku-tv
description: Control a Roku TV on the local network — play a YouTube video, pause/resume, volume, seek, speed, captions, open apps, power, and see what is playing. Use when the user asks to put something on the TV, pause it, change volume or speed, or asks what the TV is playing.
---

# Roku TV

Uses `cli/roku` from https://github.com/yizhouyu/roku-remote (set `R=<path>/cli/roku`). It talks to the TV with Roku's External Control Protocol (plain HTTP to port 8060 on the LAN) and to the YouTube app on it with the YouTube Lounge API. Works only from a machine on the same network as the TV. The TV is found by SSDP and cached; `ROKU_IP=<address>` skips discovery.

On the TV, Settings → System → Advanced system settings → Control by mobile apps → Network access must not be Disabled (Permissive allows everything below).

```sh
$R status                  # power, active app, play state, position
$R youtube <id|url>        # play a YouTube video
$R pause | play            # acts only when needed; in YouTube via Lounge (+ one Back after resume to hide the control bar)
$R key VolumeUp 3          # VolumeDown, VolumeMute, Home, Back, Up/Down/Left/Right, Select, PowerOff, PowerOn, InputHDMI1 …
$R yt speed 2              # YouTube speed 0.25–2
$R yt seek-rel -10         # back/forward from the real current time; yt seek <s> jumps to a time
$R yt now                  # video id, state, position, duration
$R yt cc off | cc on [lang]  # YouTube captions
$R yt play-video <id> [s]  # switch video without relaunching YouTube (optionally at a time)
$R yt next | yt prev       # YouTube's own next / previous video (interrupts what is playing: only when asked)
$R launch <appId>          # $R apps lists ids; YouTube is 837
```

## Recipes
- **A video by name**: search YouTube, pick the official upload whose title matches, `$R youtube <id>`, wait ~8 s, `$R status` should say `state="play"`.
- **Title of what's playing**: `$R yt now` gives the id; the title is at `https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=<id>&format=json`.
- **Seek**: use `yt seek-rel`, not arithmetic on `status`: after a seek, ECP's position stays stale for seconds.
- **Volume**: one step per keypress; say how many steps you moved.

## Limits (say so instead of guessing)
- No screenshots of the TV; outside YouTube only app, play state and position are known.
- YouTube speed tops out at 2×. Other apps' menus (subtitles, quality) have no API; blind key presses can land on the wrong thing.
- The first `yt` command needs YouTube to have been opened on the TV once (pairing); the token is cached in `~/Library/Caches/roku-remote/` and reused. Don't loop pairing: YouTube rate-limits it.

## Manners
- Check `$R status` before pressing Play: the same key pauses and resumes.
- It is a shared TV: don't power it on/off, change inputs or launch things unless asked.
