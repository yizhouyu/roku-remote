"""YouTube app remote over the Lounge API (what the phone's "cast to TV" uses).

Usage: yt_lounge.py <screenId|-> <command>
  speed <0.25-2.0> | pause | play | seek <seconds> | seek-rel <+-seconds> | volume <0-100> | now
  play-video <id> [start-seconds] | add-video <id> | next | prev | cc off | cc on [language]
  next / prev: YouTube's own next video (its up-next / autoplay pick) and previous video
  watch    long-running: prints one JSON event per line (now / state / speed / connected / disconnected /
           ok / err) and reads commands from stdin, one per line, same words as above. The TV Remote app uses it.

The screenId comes from the TV's DIAL endpoint (roku fetches it; "-" when YouTube is not running).
Pairing (get_lounge_token_batch) is rate-limited by YouTube, so the lounge token is cached in
<cache dir>/lounge_auth.json and reused; it is refreshed only when YouTube rejects it.
seek-rel / now read the time from Lounge events (Roku ECP's position is stale for seconds after a seek).
"""
import asyncio, json, os, sys, time, uuid
from pyytlounge import YtLoungeApi, EventListener

CACHE = os.path.join(os.environ.get("ROKU_REMOTE_CACHE") or os.path.expanduser("~/Library/Caches/roku-remote"), "lounge_auth.json")
NAME = "roku-remote"
MIN_REFRESH_GAP = 60  # seconds between token refreshes, to stay under YouTube's rate limit


def load_cache():
    try:
        with open(CACHE) as f: return json.load(f)
    except (OSError, ValueError):
        return {}


def save_cache(api, refreshed=False):
    data = load_cache()
    auth = api.store_auth_state()
    if data.get("auth", {}).get("deviceId"): auth["deviceId"] = data["auth"]["deviceId"]
    data["auth"] = auth
    if refreshed: data["refreshedAt"] = time.time()
    os.makedirs(os.path.dirname(CACHE), exist_ok=True)
    tmp = CACHE + ".tmp"
    with open(tmp, "w") as f: json.dump(data, f)
    os.replace(tmp, CACHE)


async def refresh(api, screen_id):
    """Get a new lounge token (this is the rate-limited call)."""
    last = load_cache().get("refreshedAt", 0)
    if time.time() - last < MIN_REFRESH_GAP:
        await asyncio.sleep(MIN_REFRESH_GAP - (time.time() - last))
    ok = await api.pair_with_screen_id(screen_id, "TV")
    if ok: save_cache(api, refreshed=True)
    return ok


async def link_and_connect(api, sid, watcher=False):
    cache = load_cache()
    if cache.get("auth"):
        api.load_auth_state(cache["auth"])
    if watcher:
        # The app's long-lived session needs its own device id: two live sessions with the same id
        # steal each other's commands (a one-shot `roku yt pause` was ignored while the app was open).
        if not cache.get("watchDeviceId"):
            cache["watchDeviceId"] = str(uuid.uuid4())
            os.makedirs(os.path.dirname(CACHE), exist_ok=True)
            with open(CACHE + ".tmp", "w") as f: json.dump(cache, f)
            os.replace(CACHE + ".tmp", CACHE)
        api.auth.device_id = cache["watchDeviceId"]
    screen = api.auth.screen_id
    if sid and sid != "-" and sid != screen:      # TV got a new screen id: pair again
        screen = sid
        api.auth.lounge_id_token = None
    if not screen:
        raise SystemExit("not paired yet: open YouTube on the TV once (roku launch 837)")
    if not api.linked() and not await refresh(api, screen):
        raise SystemExit("pair failed")
    if await api.connect():
        return
    # token rejected (expired): refresh once and retry
    if not await refresh(api, screen) or not await api.connect():
        raise SystemExit("connect failed")


class Now(EventListener):
    """Remembers the last playback state; optionally prints events as JSON lines."""
    def __init__(self, emit=None):
        super().__init__()
        self.emit = emit
        self.time = self.dur = self.video = self.state = None
        self.speed = 1.0
        self.cc = None          # current caption language ("" = off), from onSubtitlesTrackChanged
        self.cc_last_on = {}    # video id -> last caption language seen on, to turn the same one back on
        self.at = 0.0
        self.got = asyncio.Event()

    def _take(self, e, kind):
        if getattr(e, "current_time", None) is not None:
            self.time, self.dur, self.state, self.at = e.current_time, e.duration, e.state, time.time()
            self.got.set()
        vid = getattr(e, "video_id", None)
        if vid: self.video = vid
        if self.emit:
            self.emit(ev=kind, video=self.video, time=self.time, dur=self.dur,
                      state=self.state.name if self.state else None)

    def position(self):
        """Current time, moved forward by the time since the last event while playing."""
        if self.time is None: return None
        t = self.time
        if self.state is not None and self.state.name == "Playing":
            t += (time.time() - self.at) * self.speed
        return t

    async def playback_state_changed(self, e): self._take(e, "state")
    async def now_playing_changed(self, e): self._take(e, "now")
    async def playback_speed_changed(self, e):
        self.speed = e.playback_speed
        if self.emit: self.emit(ev="speed", speed=self.speed)
    async def subtitles_track_changed(self, e):
        # the TV reports an uploaded track as vss_id ".en" + sourceLanguageCode, often without languageCode
        self.cc = e.language_code or e.source_language_code or (e.vss_id or "").lstrip(".a") or ""
        if e.video_id: self.video = self.video or e.video_id
        if self.cc and e.video_id: self.cc_last_on[e.video_id] = self.cc
        if self.emit: self.emit(ev="cc", video=e.video_id, lang=self.cc)
    async def disconnected(self, e):
        if self.emit: self.emit(ev="disconnected", reason=e.reason)


def caption_languages(video):
    """Caption tracks the video offers (uploaded first, auto-generated last), read from its public watch page."""
    import re, urllib.request
    try:
        req = urllib.request.Request(f"https://www.youtube.com/watch?v={video}",
                                     headers={"Accept-Language": "en", "User-Agent": "Mozilla/5.0"})
        html = urllib.request.urlopen(req, timeout=6).read().decode("utf-8", "ignore")
    except Exception:
        return []
    m = re.search(r'"captionTracks":(\[.*?\])', html)
    if not m: return []
    tracks = re.findall(r'"languageCode":"([^"]+)"(?:[^{}]*?"kind":"(asr)")?', m.group(1))
    return [l for l, k in tracks if not k] + [l for l, k in tracks if k]


async def run_command(api, now, words):
    cmd, arg = words[0], (words[1] if len(words) > 1 else None)
    if cmd == "speed": return await api.set_playback_speed(float(arg)), ""
    if cmd == "pause": return await api.pause(), ""
    if cmd == "play": return await api.play(), ""
    if cmd == "seek": return await api.seek_to(float(arg)), ""
    if cmd == "volume": return await api.set_volume(int(arg)), ""
    if cmd == "now": return await api.get_now_playing(), ""
    if cmd == "play-video":                                                 # replaces what is playing
        if len(words) > 2:   # optional start time: setPlaylist with currentTime starts it there
            return await api._command("setPlaylist", {"videoId": arg, "currentTime": words[2], "currentIndex": "-1"}), ""
        return await api.play_video(arg), "" 
    if cmd == "next": return await api.next(), ""                         # YouTube's own up-next
    if cmd == "prev": return await api.previous(), ""
    if cmd == "add-video": return await api._command("addVideo", {"videoId": arg}), ""  # TV's own up-next queue
    if cmd == "cc":
        if not now.video: return False, "no video"
        if arg == "off": return await api.set_closed_captions(None, now.video), "off"
        # on: the language given, else the one this video had before, else try common ones
        tries = [words[2]] if len(words) > 2 else \
            [l for l in (now.cc_last_on.get(now.video), *caption_languages(now.video), "en") if l]
        tries = list(dict.fromkeys(tries))[:3]
        for lang in tries:
            ok = await api.set_closed_captions(lang, now.video)
            if not ok: return False, lang
            for _ in range(8):                      # wait for the TV to confirm the track
                await asyncio.sleep(0.25)
                if now.cc: return True, now.cc
        return True, "sent (no track confirmed: " + ",".join(tries) + ")"
    if cmd == "seek-rel":
        t = now.position()
        if t is None: return False, "position unknown"
        target = max(0.0, t + float(arg))
        if now.dur and now.dur > 1: target = min(target, now.dur - 1)
        ok = await api.seek_to(target)
        if ok:  # optimistic, until the TV's own event arrives
            now.time, now.at = target, time.time()
        return ok, f"from {t:.0f}s to {target:.0f}s"
    return False, "unknown command " + cmd


async def wait_position(api, now, wait=6):
    if now.time is None:
        listen = asyncio.create_task(api.subscribe())
        await api.get_now_playing()
        try:
            await asyncio.wait_for(now.got.wait(), wait)
        except asyncio.TimeoutError:
            pass
        listen.cancel()


async def once(sid, words):
    now = Now()
    async with YtLoungeApi(NAME, now) as api:
        await link_and_connect(api, sid)
        await asyncio.sleep(1)  # a command sent the instant the session opens is sometimes ignored (seen with play)
        if words[0] in ("seek-rel", "now", "cc"):
            await wait_position(api, now)
            if now.time is None: sys.exit("could not read the current position")
        if words[0] == "now":
            print(f"video: {now.video or ''}\nstate: {now.state.name if now.state else ''}\n"
                  f"position: {now.position():.0f} s\nduration: {now.dur or 0:.0f} s")
            return
        ok, info = await run_command(api, now, words)
        print(words[0], "ok" if ok else "failed", info)
        if not ok: sys.exit(1)


async def watch(sid):
    def emit(**kw):
        print(json.dumps(kw), flush=True)

    now = Now(emit)
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin)
    delay = 5
    async with YtLoungeApi("TV Remote", now) as api:

        async def commands():
            while True:
                line = await reader.readline()
                if not line: os._exit(0)                 # app quit
                words = line.decode().split()
                if not words: continue
                try:
                    if not api.connected(): raise RuntimeError("not connected")
                    ok, info = await run_command(api, now, words)
                    emit(ev="ok" if ok else "err", cmd=words[0], info=info)
                except Exception as e:
                    emit(ev="err", cmd=words[0], info=str(e) or type(e).__name__)

        # Watchdog: YouTube sends something (at least a noop) every ~30 s on a live subscription.
        # If nothing arrives for 90 s (Mac slept, Wi-Fi dropped), drop the session and reconnect.
        last_event = [time.time()]
        orig = api._process_events
        async def tracked(events):
            last_event[0] = time.time()
            await orig(events)
        api._process_events = tracked
        sub = [None]

        async def watchdog():
            beat = time.time()
            while True:
                await asyncio.sleep(15)
                # heartbeat: ask for now-playing every 45 s so both ends of the session stay warm
                if api.connected() and time.time() - beat > 45:
                    beat = time.time()
                    try: await api.get_now_playing()
                    except Exception: pass
                if sub[0] and not sub[0].done() and time.time() - last_event[0] > 90:
                    emit(ev="disconnected", reason="no events for 90 s, reconnecting")
                    api._connection_lost()
                    sub[0].cancel()

        asyncio.create_task(commands())
        asyncio.create_task(watchdog())
        while True:
            try:
                if not api.connected():
                    await link_and_connect(api, sid, watcher=True)
                    emit(ev="connected")
                    delay = 5
                    last_event[0] = time.time()
                    await api.get_now_playing()
                sub[0] = asyncio.create_task(api.subscribe())   # long poll; returns when YouTube ends it
                try:
                    await sub[0]
                except asyncio.CancelledError:
                    if not api.connected(): continue          # cancelled by the watchdog: reconnect now
                    raise
            except (SystemExit, Exception) as e:
                emit(ev="disconnected", reason=str(e) or type(e).__name__)
                await asyncio.sleep(delay)
                delay = min(delay * 2, 120)


def main():
    if len(sys.argv) < 3: sys.exit(__doc__)
    sid, words = sys.argv[1], sys.argv[2:]
    if words[0] == "watch": asyncio.run(watch(sid))
    else: asyncio.run(once(sid, words))


main()
