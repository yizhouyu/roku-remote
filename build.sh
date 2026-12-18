#!/bin/sh
# Build TVRemote.swift into ~/Applications/TV Remote.app (ad-hoc signed; no developer account needed).
# Usage: ./build.sh
set -e
cd "$(dirname "$0")"
APP="$HOME/Applications/TV Remote.app"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

swiftc -O -parse-as-library app/TVRemote.swift -o "$TMP/TVRemote"

# icon
swift app/make_icon.swift "$TMP/icon.png"
mkdir "$TMP/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  d=$((s * 2)); sips -z $d $d "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$TMP/AppIcon.iconset" -o "$TMP/AppIcon.icns"

pkill -x TVRemote 2>/dev/null || true
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$TMP/TVRemote" "$APP/Contents/MacOS/TVRemote"
cp "$TMP/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# the command-line tool the app runs for discovery and the YouTube Lounge session
mkdir -p "$APP/Contents/Resources/cli"
cp cli/roku cli/yt_lounge.py "$APP/Contents/Resources/cli/"
cat > "$APP/Contents/Info.plist" <<'PL'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>TV Remote</string>
<key>CFBundleDisplayName</key><string>TV Remote</string>
<key>CFBundleIdentifier</key><string>io.github.roku-remote</string>
<key>CFBundleExecutable</key><string>TVRemote</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.1</string>
<key>CFBundleVersion</key><string>2</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Finds and controls your Roku TV on the local network.</string>
</dict></plist>
PL
codesign --force --sign - "$APP"

# Copy the Chrome extension to a fixed place to load it from (after changes, press reload in chrome://extensions)
# bump the extension's patch version whenever its files changed, so the installed extension reloads itself
python3 - <<'PY'
import hashlib, json, os
d = "chrome-extension"; m = json.load(open(f"{d}/manifest.json"))
h = hashlib.sha1()
for root, _, files in sorted(os.walk(d)):
    for f in sorted(x for x in files if x != ".content-hash"):
        p = os.path.join(root, f)
        data = open(p, "rb").read()
        if f == "manifest.json":
            x = json.loads(data); x.pop("version", None); data = json.dumps(x, sort_keys=True).encode()
        h.update(p.encode() + data)
digest = h.hexdigest()
stamp = f"{d}/.content-hash"
if (open(stamp).read().strip() if os.path.exists(stamp) else "") != digest:
    v = [int(x) for x in m["version"].split(".")] + [0, 0]
    m["version"] = f"{v[0]}.{v[1]}.{v[2] + 1}"
    json.dump(m, open(f"{d}/manifest.json", "w"), indent=2, ensure_ascii=False)
    open(stamp, "w").write(digest + "\n")
    print("chrome extension version", m["version"])
PY
EXT="$HOME/Library/Application Support/TV Remote/chrome-extension"
mkdir -p "$EXT"
rsync -a --delete --exclude .content-hash chrome-extension/ "$EXT/"
touch "$APP"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" >/dev/null 2>&1 || true
echo "Installed: $APP"
