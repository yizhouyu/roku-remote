// YouTube "Watch later" (playlist WL) read / add, run inside a youtube.com tab (MAIN world) with the page's own
// sign-in. Unofficial: these are the web player's internal youtubei endpoints (the Data API can't touch WL since 2016),
// so a YouTube redesign may break them. No cookie or credential is stored anywhere; the request is built in the page.
//   task = { kind: "wl_read" [, list] }             → { ok, videos: [{ video, title, channel }] }  (WL order)
//   task = { kind: "wl_add", videos: [id, …] }      → { ok, added: [id…], skipped: [id…] (already in WL), failed: [id…] }
async function tvRemoteWatchLater(task) {
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  for (let i = 0; i < 40 && !(window.ytcfg && window.ytcfg.get && window.ytcfg.get("INNERTUBE_API_KEY")); i++) await wait(250);
  const cfg = window.ytcfg;
  if (!cfg || !cfg.get("INNERTUBE_API_KEY")) return { ok: false, error: "YouTube page did not load" };
  if (!cfg.get("LOGGED_IN")) return { ok: false, error: "not signed in to YouTube in this browser" };
  const key = cfg.get("INNERTUBE_API_KEY");
  const context = cfg.get("INNERTUBE_CONTEXT");
  const cookie = (name) => (document.cookie.match(new RegExp("(?:^|; )" + name + "=([^;]+)")) || [])[1];
  const sapisid = cookie("SAPISID") || cookie("__Secure-3PAPISID");
  async function auth() {
    const ts = Math.floor(Date.now() / 1000);
    const buf = await crypto.subtle.digest("SHA-1", new TextEncoder().encode(`${ts} ${sapisid} ${location.origin}`));
    return `SAPISIDHASH ${ts}_${[...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("")}`;
  }
  async function call(endpoint, body) {
    const r = await fetch(`/youtubei/v1/${endpoint}?key=${key}&prettyPrint=false`, {
      method: "POST", credentials: "include",
      headers: {
        "Content-Type": "application/json", "Authorization": await auth(), "X-Origin": location.origin,
        "X-Goog-AuthUser": String(cfg.get("SESSION_INDEX") ?? 0),
        "X-Youtube-Client-Name": String(cfg.get("INNERTUBE_CONTEXT_CLIENT_NAME") ?? 1),
        "X-Youtube-Client-Version": String(cfg.get("INNERTUBE_CLIENT_VERSION") ?? ""),
      },
      body: JSON.stringify({ context, ...body }),
    });
    if (!r.ok) throw new Error(`${endpoint}: HTTP ${r.status}`);
    return r.json();
  }
  const text = (t) => t ? (t.simpleText ?? (t.runs || []).map((x) => x.text).join("")) : "";
  // walk a response: playlist rows and the continuation token for the next page. Two layouts are seen:
  // the newer lockupViewModel (2026) and the older playlistVideoRenderer.
  function scan(node, out, conts) {
    if (!node || typeof node !== "object") return;
    if (Array.isArray(node)) { for (const x of node) scan(x, out, conts); return; }
    const p = node.playlistVideoRenderer;
    if (p && p.videoId) { out.push({ video: p.videoId, title: text(p.title), channel: text(p.shortBylineText) }); return; }
    const l = node.lockupViewModel;
    if (l && l.contentId && /VIDEO|SHORT/.test(l.contentType || "")) {
      const m = l.metadata?.lockupMetadataViewModel;
      const rows = m?.metadata?.contentMetadataViewModel?.metadataRows || [];
      out.push({ video: l.contentId, title: m?.title?.content || "", channel: rows[0]?.metadataParts?.[0]?.text?.content || "" });
      return;
    }
    const c = node.continuationItemRenderer?.continuationEndpoint?.continuationCommand?.token
      || node.continuationItemViewModel?.continuationCommand?.innertubeCommand?.continuationCommand?.token;
    if (c) conts.push(c);
    for (const k in node) scan(node[k], out, conts);
  }
  async function readWL() {
    const videos = [], seen = new Set();
    let j = await call("browse", { browseId: "VL" + (task.list || "WL") });   // list: another playlist, for read-only tests
    for (let page = 0; page < 60; page++) {
      const out = [], conts = [];
      scan(j, out, conts);
      for (const v of out) if (!seen.has(v.video)) { seen.add(v.video); videos.push(v); }
      if (!conts.length) break;
      j = await call("browse", { continuation: conts[0] });
    }
    return videos;
  }
  try {
    if (task.kind === "wl_read") return { ok: true, videos: await readWL() };
    if (task.kind === "wl_add") {
      const have = new Set((await readWL()).map((v) => v.video));
      const todo = [...new Set(task.videos || [])];
      const skipped = todo.filter((v) => have.has(v)), add = todo.filter((v) => !have.has(v));
      const added = [], failed = [];
      for (let i = 0; i < add.length; i += 25) {           // a few per request
        const part = add.slice(i, i + 25);
        const r = await call("browse/edit_playlist", {
          playlistId: "WL", actions: part.map((v) => ({ action: "ACTION_ADD_VIDEO", addedVideoId: v })),
        });
        (r.status === "STATUS_SUCCEEDED" ? added : failed).push(...part);
      }
      return { ok: failed.length === 0, added, skipped, failed, error: failed.length ? "YouTube refused some videos" : "" };
    }
    if (task.kind === "wl_remove") {                         // only used to clean up a test video
      const r = await call("browse/edit_playlist", {
        playlistId: "WL", actions: (task.videos || []).map((v) => ({ action: "ACTION_REMOVE_VIDEO_BY_VIDEO_ID", removedVideoId: v })),
      });
      return { ok: r.status === "STATUS_SUCCEEDED", removed: task.videos || [] };
    }
    return { ok: false, error: "unknown task " + task.kind };
  } catch (e) {
    return { ok: false, error: String(e.message || e) };
  }
}
