const $ = (id) => document.getElementById(id);
chrome.storage.local.get("token", ({ token }) => { if (token) $("token").value = token; });
$("save").onclick = async () => {
  const token = $("token").value.trim();
  await chrome.storage.local.set({ token });
  try {
    const r = await fetch("http://127.0.0.1:47615/ping", { headers: { "X-TV-Token": token } });
    $("status").textContent = r.ok ? "✓ Connected" : "✗ Wrong key";
  } catch (e) {
    $("status").textContent = "✗ TV Remote is not running";
  }
};
