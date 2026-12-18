// Right-click menu on YouTube links / pages / videos → POST to the TV Remote Mac app on 127.0.0.1:47615.
const API = "http://127.0.0.1:47615";
const VIDEO_LINKS = ["*://*.youtube.com/watch*", "*://youtu.be/*", "*://*.youtube.com/shorts/*", "*://*.youtube.com/live/*"];
const YT_PAGES = ["*://*.youtube.com/watch*", "*://*.youtube.com/shorts/*", "*://*.youtube.com/live/*"];
const ITEMS = [["now", "playNow"], ["next", "playNext"], ["end", "addToQueue"]];   // menu order

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.removeAll(() => {
    for (const [id, msg] of ITEMS) {
      const title = chrome.i18n.getMessage(msg);
      // a link to a video (anywhere, also on YouTube's home page)
      chrome.contextMenus.create({ id: `link-${id}`, title, contexts: ["link"], targetUrlPatterns: VIDEO_LINKS });
      // the video page itself / the player
      chrome.contextMenus.create({ id: `page-${id}`, title, contexts: ["page", "video"], documentUrlPatterns: YT_PAGES });
    }
  });
  chrome.storage.local.get("token", ({ token }) => { if (!token) chrome.runtime.openOptionsPage(); });
});

// On the video's own page: read the player's current time and pause it (the TV takes over from there).
async function takeOverFromPage(tabId) {
  try {
    const [res] = await chrome.scripting.executeScript({
      target: { tabId },
      func: () => {
        const v = document.querySelector("video");
        if (!v) return 0;
        const t = v.currentTime || 0;
        v.pause();
        return t;
      },
    });
    return res?.result || 0;
  } catch (e) {
    return 0;
  }
}

chrome.contextMenus.onClicked.addListener(async (info, tab) => {
  const [kind, where] = info.menuItemId.split("-");
  const url = kind === "link" ? info.linkUrl : (info.pageUrl || tab?.url);
  const { token } = await chrome.storage.local.get("token");
  if (!token) { chrome.runtime.openOptionsPage(); return; }
  let t = 0;
  if (where === "now" && kind === "page" && tab?.id != null) t = await takeOverFromPage(tab.id);
  try {
    const r = await fetch(`${API}/queue`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-TV-Token": token },
      body: JSON.stringify({ url, where, t }),
    });
    const j = await r.json().catch(() => ({}));
    flash(r.ok ? "✓" : "!", r.ok ? "#0a84c6" : "#d93025", j.message || r.statusText);
  } catch (e) {
    flash("!", "#d93025", "TV Remote is not running on this Mac");
  }
});

function flash(text, color, title) {
  chrome.action.setBadgeBackgroundColor({ color });
  chrome.action.setBadgeText({ text });
  chrome.action.setTitle({ title: title || chrome.i18n.getMessage("name") });
  setTimeout(() => chrome.action.setBadgeText({ text: "" }), 2500);
}


// ---- Self-update: the app reports the version of the extension copy on disk; if it is newer than
// the running one, reload (an unpacked extension re-reads its files from disk). Checked at startup,
// when the popup opens (it sends "checkUpdate"), and every minute.
function newer(a, b) {
  const x = a.split(".").map(Number), y = b.split(".").map(Number);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    if ((x[i] || 0) !== (y[i] || 0)) return (x[i] || 0) > (y[i] || 0);
  }
  return false;
}
async function checkUpdate() {
  try {
    const { token } = await chrome.storage.local.get("token");
    const r = await fetch(`${API}/ext-version`, { headers: { "X-TV-Token": token || "" } });
    if (!r.ok) return false;
    const { version } = await r.json();
    const mine = chrome.runtime.getManifest().version;
    if (version && newer(version, mine)) {
      const { lastReloadFor } = await chrome.storage.local.get("lastReloadFor");
      if (lastReloadFor === version) {
        // already reloaded for this version and still old: Chrome wants a manual reload (e.g. new permissions)
        chrome.action.setBadgeBackgroundColor({ color: "#d93025" });
        chrome.action.setBadgeText({ text: "↻" });
        chrome.action.setTitle({ title: chrome.i18n.getMessage("reloadNeeded") });
        return true;
      }
      await chrome.storage.local.set({ lastReloadFor: version });
      chrome.runtime.reload();
      return true;
    }
  } catch (e) {}
  return false;
}
chrome.runtime.onStartup.addListener(checkUpdate);
chrome.runtime.onInstalled.addListener(() => { checkUpdate(); chrome.alarms.create("checkUpdate", { periodInMinutes: 1 }); });
chrome.alarms.onAlarm.addListener((a) => { if (a.name === "checkUpdate") checkUpdate(); });
chrome.runtime.onMessage.addListener((msg, _sender, reply) => {
  if (msg === "checkUpdate") { checkUpdate().then(reply); return true; }
});
checkUpdate();
