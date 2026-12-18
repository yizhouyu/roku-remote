// Toolbar popup: send the current tab's YouTube video to the TV, and show what the TV is doing.
const API = "http://127.0.0.1:47615";
const $ = (id) => document.getElementById(id);
const M = (k) => chrome.i18n.getMessage(k);
const ID_RE = /(?:v=|youtu\.be\/|shorts\/|embed\/|live\/)([A-Za-z0-9_-]{11})/;
let token = "", tab = null, videoUrl = "";

const clock = (s) => { s = Math.floor(s || 0); const h = Math.floor(s / 3600), m = Math.floor(s / 60) % 60, x = String(s % 60).padStart(2, "0");
  return h ? `${h}:${String(m).padStart(2, "0")}:${x}` : `${m}:${x}`; };
const thumb = (id) => `https://i.ytimg.com/vi/${id}/mqdefault.jpg`;

async function api(path, body) {
  const r = await fetch(API + path, body ? { method: "POST", headers: { "Content-Type": "application/json", "X-TV-Token": token }, body: JSON.stringify(body) }
                                         : { headers: { "X-TV-Token": token } });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw Object.assign(new Error(j.message || r.statusText), { status: r.status });
  return j;
}

function setup(msg) {
  $("setup").hidden = false; $("main").hidden = true;
  $("setupMsg").textContent = msg; $("toSettings").textContent = M("openSettings");
}

async function oembed(id) {
  try { const r = await fetch(`https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=${id}&format=json`); return await r.json(); }
  catch (e) { return {}; }
}

function setVideo(id) {
  const ok = !!id;
  for (const b of ["now", "next", "end"]) $(b).disabled = !ok;
  if (!ok) { $("video").hidden = true; return; }
  $("video").hidden = false; $("thumb").src = thumb(id); $("title").textContent = ""; $("channel").textContent = "";
  oembed(id).then((o) => { $("title").textContent = o.title || id; $("channel").textContent = o.author_name || ""; });
}

function row(v, sub) {
  const d = document.createElement("div"); d.className = "mini";
  const i = document.createElement("img"); i.src = thumb(v.video);
  const t = document.createElement("div"); t.style.minWidth = "0";
  const a = document.createElement("div"); a.className = "t"; a.textContent = v.title || v.video;
  const b = document.createElement("div"); b.className = "s"; b.textContent = sub || v.channel || "";
  t.append(a, b); d.append(i, t); return d;
}

function render(state) {
  const n = state.now || {};
  $("tv").replaceChildren(n.video ? row(n, `${n.state === "playing" ? "▶" : "❚❚"} ${clock(n.time)}${n.duration ? " / " + clock(n.duration) : ""}`)
                                  : Object.assign(document.createElement("div"), { className: "empty", textContent: n.app ? `${n.app}` : M("nothing") }));
  const q = state.queue || [];
  $("queue").replaceChildren(...(q.length ? q.map((v) => row(v)) : [Object.assign(document.createElement("div"), { className: "empty", textContent: M("queueEmpty") })]));
  // 看过: queued videos that have played (kept), with how far he got
  const w = state.watched || [];
  $("hWatched").hidden = !w.length;
  $("watched").replaceChildren(...w.map((v) => row(v, v.duration ? `${clock(v.time)} / ${clock(v.duration)}` : "")));
  if (state.watchedCount > w.length) $("watched").append(Object.assign(document.createElement("div"), { className: "empty", textContent: `+${state.watchedCount - w.length}` }));
  // ⏭: the queue's first video, else YouTube's own next
  const nx = state.next || {};
  $("skip").hidden = !nx.enabled;
  $("skip").title = M("nextPrefix") + " " + (nx.source === "queue" ? (nx.title || (q[0] && q[0].video) || "") : M("youtubeNext"));
  if (state.queueCount > q.length) $("queue").append(Object.assign(document.createElement("div"), { className: "empty", textContent: `+${state.queueCount - q.length}` }));
}

async function send(where) {
  const url = videoUrl || $("link").value.trim();
  if (!url) return;
  let t = 0;
  // "Play on TV now" from the video's own page: continue where the page was, and pause the page
  if (where === "now" && tab && ID_RE.test(tab.url || "") && url === tab.url) {
    try {
      const [res] = await chrome.scripting.executeScript({ target: { tabId: tab.id }, func: () => {
        const v = document.querySelector("video"); if (!v) return 0; const t = v.currentTime || 0; v.pause(); return t; } });
      t = res?.result || 0;
    } catch (e) {}
  }
  try {
    await api("/queue", { url, where, t });
    $("feedback").className = ""; $("feedback").textContent = M("sent");
    setTimeout(() => refresh(), 600);
  } catch (e) {
    $("feedback").className = "err"; $("feedback").textContent = `${M("failed")}: ${e.message}`;
  }
}

async function skip() {
  $("skip").disabled = true;
  try {
    const r = await api("/next", { via: "browser" });
    $("feedback").className = ""; $("feedback").textContent = M("sent");
    setTimeout(() => refresh(), 1500);
  } catch (e) {
    $("feedback").className = "err"; $("feedback").textContent = `${M("failed")}: ${e.message}`;
  }
  setTimeout(() => { $("skip").disabled = false; }, 1500);
}

async function refresh() {
  try { render(await api("/state")); } catch (e) {}
}

async function main() {
  chrome.runtime.sendMessage("checkUpdate").catch(() => {});   // reloads the extension if a newer copy is on disk
  for (const [id, k] of [["now", "playNowShort"], ["next", "playNextShort"], ["end", "addShort"], ["hNow", "nowOnTV"], ["hNext", "upNext"], ["hWatched", "watched"], ["settingsLink", "settings"]])
    $(id).textContent = M(k);
  $("link").placeholder = M("pasteLink");
  for (const a of [$("toSettings"), $("settingsLink")]) a.onclick = (e) => { e.preventDefault(); chrome.runtime.openOptionsPage(); };
  for (const w of ["now", "next", "end"]) $(w).onclick = () => send(w);
  $("skip").onclick = skip;

  ({ token = "" } = await chrome.storage.local.get("token"));
  if (!token) return setup(M("notPaired"));
  let state;
  try { state = await api("/state"); }
  catch (e) { return setup(e.status === 403 ? M("notPaired") : M("notConnected")); }

  $("main").hidden = false;
  [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const m = (tab?.url || "").match(ID_RE);
  if (m && /youtube\.com|youtu\.be/.test(tab.url)) { videoUrl = tab.url; setVideo(m[1]); }
  else {
    // not a video page: paste a link instead
    $("link").hidden = false; setVideo(null);
    const hint = Object.assign(document.createElement("div"), { className: "hint", textContent: M("openVideo") });
    $("video").before(hint);
    $("link").oninput = () => { const x = $("link").value.match(ID_RE) || $("link").value.trim().match(/^([A-Za-z0-9_-]{11})$/); setVideo(x ? x[1] : null); };
    $("link").focus();
  }
  render(state);
  setInterval(refresh, 2000);
  // still old after a self-reload (e.g. Chrome wants new permissions approved): tell him
  try {
    const { version } = await api("/ext-version");
    const { lastReloadFor } = await chrome.storage.local.get("lastReloadFor");
    if (version && version !== chrome.runtime.getManifest().version && lastReloadFor === version) {
      $("feedback").className = "err"; $("feedback").textContent = M("reloadNeeded");
    }
  } catch (e) {}
}
main();
