// TV Remote — a native macOS remote for Roku TVs.
// Roku ECP (keys, apps, status) is sent straight from the app over keep-alive HTTP.
// YouTube (now playing, speed, seek, play/pause, queue) goes through one resident YouTube Lounge session:
// `roku yt watch` (cli/, bundled in the app), which caches its pairing token instead of re-pairing.
// UI text follows the system language (Chinese or English).
import SwiftUI
import AppKit
import Network

/// UI language: View > Language (UserDefaults "UILanguage" = zh / en), else Chinese when the system's
/// first language is Chinese, otherwise English. A change applies after reopening the app.
let zhUI: Bool = {
    switch UserDefaults.standard.string(forKey: "UILanguage") {
    case "zh": return true
    case "en": return false
    default: return Locale.preferredLanguages.first?.hasPrefix("zh") ?? false
    }
}()
func L(_ zh: String, _ en: String) -> String { zhUI ? zh : en }

/// The CLI bundled in the app (Contents/Resources/cli/roku); `defaults write <bundle id> CLIPath <path>` overrides it.
let tvScript = UserDefaults.standard.string(forKey: "CLIPath")
    ?? Bundle.main.resourceURL!.appendingPathComponent("cli/roku").path
/// Shared with the CLI: TV address cache, Python venv, Lounge token.
let cacheDir = ProcessInfo.processInfo.environment["ROKU_REMOTE_CACHE"]
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/roku-remote").path
let usageDir = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/TV Remote", isDirectory: true)

// MARK: - Colors

extension Color {
    /// Calm teal-blue accent, a little brighter in dark mode
    static let tvAccent = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(red: 0.20, green: 0.66, blue: 0.86, alpha: 1)
            : NSColor(red: 0.03, green: 0.50, blue: 0.74, alpha: 1)
    })
}

// MARK: - Running the CLI

func runTV(_ args: [String], timeout: Double = 25) async -> (ok: Bool, out: String) {
    await withCheckedContinuation { cont in
        DispatchQueue.global().async {
            guard FileManager.default.isExecutableFile(atPath: tvScript) else {
                cont.resume(returning: (false, L("找不到控制脚本 \(tvScript)", "Control script not found: \(tvScript)"))); return
            }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [tvScript] + args
            p.environment = tvEnv()
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            do { try p.run() } catch { cont.resume(returning: (false, L("无法运行 tv.sh", "can't run the control script"))); return }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit(); killer.cancel()
            cont.resume(returning: (p.terminationStatus == 0, String(data: data, encoding: .utf8) ?? ""))
        }
    }
}

func tvEnv() -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin"
    return env
}

// MARK: - Roku ECP: plain HTTP from the app (reused connections, no process per press)

/// Same rules as the CLI: use its cached address, and only when that stops answering run `roku ip` (SSDP).
/// If macOS Local Network privacy blocks URLSession, fall back to a curl subprocess (the CLI's path).
final class ECP: @unchecked Sendable {
    static let shared = ECP()
    private let lock = NSLock()
    private var _ip: String
    private var useCurl = false
    private var rediscovering: Task<String?, Never>?
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 2.5
        c.httpMaximumConnectionsPerHost = 4
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()
    var ip: String { lock.withLock { _ip } }

    init() {
        // ROKU_IP / the CLI's cache; empty means "discover on first use"
        let cached = try? String(contentsOfFile: cacheDir + "/ip", encoding: .utf8)
        _ip = ProcessInfo.processInfo.environment["ROKU_IP"]?.nonEmpty
            ?? cached?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? ""
    }

    /// Send one ECP request; on failure try curl, then rediscover the TV and retry once.
    func call(_ method: String, _ path: String) async -> (ok: Bool, body: String) {
        if let r = await once(method, path) { return (true, r) }
        if let newIP = await rediscover() {
            lock.withLock { _ip = newIP }
            if let r = await once(method, path) { return (true, r) }
        }
        return (false, L("连不上电视", "Can't reach the TV"))
    }

    private func once(_ method: String, _ path: String) async -> String? {
        guard !ip.isEmpty, let url = URL(string: "http://\(ip):8060\(path)") else { return nil }
        if !lock.withLock({ useCurl }) {
            var req = URLRequest(url: url); req.httpMethod = method
            if let (data, resp) = try? await session.data(for: req),
               let code = (resp as? HTTPURLResponse)?.statusCode, code < 300 {
                return String(data: data, encoding: .utf8) ?? ""
            }
        }
        // URLSession failed (maybe Local Network permission) → curl
        let r = await runProcess("/usr/bin/curl", ["-s", "-f", "-m", "3", "-X", method, url.absoluteString], timeout: 5)
        if r.ok {
            lock.withLock { useCurl = true }
            return r.out
        }
        return nil
    }

    private var lastRediscover = Date.distantPast
    private func rediscover() async -> String? {
        let t: Task<String?, Never>? = lock.withLock {
            if let t = rediscovering { return t }
            // SSDP takes seconds; while the TV is unreachable, try it at most every 20 s
            if Date().timeIntervalSince(lastRediscover) < 20 { return nil }
            lastRediscover = Date()
            let t = Task<String?, Never> {
                let r = await runTV(["ip"], timeout: 12)
                let ip = r.out.trimmingCharacters(in: .whitespacesAndNewlines)
                return r.ok && ip.range(of: #"^\d+\.\d+\.\d+\.\d+$"#, options: .regularExpression) != nil ? ip : nil
            }
            rediscovering = t
            return t
        }
        guard let t else { return nil }
        let ip = await t.value
        lock.withLock { rediscovering = nil }
        return ip
    }

    func key(_ k: String) async -> (Bool, String) { let r = await call("POST", "/keypress/\(k)"); return (r.ok, r.body) }
    func launch(_ app: String, contentId: String? = nil) async -> (Bool, String) {
        var p = "/launch/\(app)"
        if let c = contentId { p += "?contentId=\(c)&mediaType=movie" }
        let r = await call("POST", p); return (r.ok, r.body)
    }
}

extension String { var nonEmpty: String? { isEmpty ? nil : self } }

func firstMatch(_ pattern: String, in s: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern),
          let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
          let r = Range(m.range(at: 1), in: s) else { return nil }
    return String(s[r])
}

func runProcess(_ exe: String, _ args: [String], timeout: Double) async -> (ok: Bool, out: String) {
    await withCheckedContinuation { cont in
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { cont.resume(returning: (false, "")); return }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit(); killer.cancel()
            cont.resume(returning: (p.terminationStatus == 0, String(data: data, encoding: .utf8) ?? ""))
        }
    }
}

// MARK: - Local HTTP endpoint (for the Chrome extension's "Add to TV queue")

/// Listens on 127.0.0.1:47615 only. Requests need X-TV-Token (menu: Copy Browser Extension Key) so web pages can't call it.
///   POST /queue  {"url": "...", "where": "now" | "next" | "end", "t": seconds}   GET /ping
final class LocalServer {
    static let port: UInt16 = 47615
    static var token: String {
        if let t = UserDefaults.standard.string(forKey: "BrowserToken") { return t }
        let t = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        UserDefaults.standard.set(t, forKey: "BrowserToken")
        return t
    }
    private var listener: NWListener?
    /// (url, where: "now" | "next" | "end", start time in seconds) -> (HTTP status, message)
    private let onQueue: @MainActor (String, String, Double) -> (Int, String)
    private let onState: @MainActor () -> [String: Any]
    init(onQueue: @escaping @MainActor (String, String, Double) -> (Int, String),
         onState: @escaping @MainActor () -> [String: Any]) { self.onQueue = onQueue; self.onState = onState }

    func start() {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Bind to 127.0.0.1 only: other machines on the LAN cannot connect
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: LocalServer.port)!)
        guard let l = try? NWListener(using: params) else { return }
        l.newConnectionHandler = { [weak self] c in
            c.start(queue: .main)
            self?.read(c, Data())
        }
        l.start(queue: .main)
        listener = l
    }

    private func read(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
            var buf = acc
            if let data { buf.append(data) }
            guard let self else { c.cancel(); return }
            if let req = Self.parse(buf) { self.handle(c, req) }
            else if done || err != nil || buf.count > 65536 { c.cancel() }
            else { self.read(c, buf) }
        }
    }

    private struct Req { var method: String; var path: String; var headers: [String: String]; var body: Data }

    private static func parse(_ d: Data) -> Req? {
        guard let end = d.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: d[d.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var h: [String: String] = [:]
        for l in lines { if let i = l.firstIndex(of: ":") { h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
        let len = Int(h["content-length"] ?? "0") ?? 0
        let body = d[end.upperBound...]
        guard body.count >= len else { return nil }
        return Req(method: String(first[0]), path: String(first[1]), headers: h, body: Data(body.prefix(len)))
    }

    private func handle(_ c: NWConnection, _ r: Req) {
        func send(_ code: Int, _ msg: String, _ extra: [String: Any] = [:]) {
            var obj: [String: Any] = ["ok": code == 200, "message": msg]
            obj.merge(extra) { a, _ in a }
            let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
            var head = "HTTP/1.1 \(code) \(code == 200 ? "OK" : "Error")\r\n"
            head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
            head += "Access-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: Content-Type, X-TV-Token\r\n"
            head += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n\r\n"
            c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
        }
        if r.method == "OPTIONS" { send(200, ""); return }
        guard r.headers["x-tv-token"] == LocalServer.token else { send(403, "bad token: copy it from TV Remote's menu"); return }
        switch (r.method, r.path) {
        case ("GET", "/ping"): send(200, "TV Remote is running")
        case ("GET", "/state"): Task { @MainActor in send(200, "", self.onState()) }
        case ("GET", "/ext-version"):
            // the extension copy on disk (build.sh keeps it current); the extension reloads itself when it is newer
            let m = usageDir.appendingPathComponent("chrome-extension/manifest.json")
            let v = (try? JSONSerialization.jsonObject(with: Data(contentsOf: m)) as? [String: Any])?["version"] as? String
            send(200, "", ["version": v ?? ""])
        case ("POST", "/queue"):
            guard let j = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any],
                  let url = j["url"] as? String else { send(400, "need {url}"); return }
            let whereTo = j["where"] as? String ?? "end"
            let t = (j["t"] as? Double) ?? 0
            Task { @MainActor in let (code, msg) = self.onQueue(url, whereTo, t); send(code, msg) }
        default: send(404, "not found")
        }
    }
}

// MARK: - Local usage log (a file on this Mac; nothing is uploaded)

enum Trigger: String { case click, keyboard, menu, auto, browser }   // auto = the app itself (queue advance); browser = Chrome extension

enum Usage {
    static let file = usageDir.appendingPathComponent("usage.jsonl")
    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()
    static func log(_ action: String, _ trigger: Trigger, app: String, ok: Bool, ms: Int, error: String?,
                    extra: [String: Any] = [:]) {
        var row: [String: Any] = ["t": iso.string(from: Date()), "action": action, "via": trigger.rawValue,
                                  "app": app, "ok": ok, "ms": ms]
        row.merge(extra) { a, _ in a }
        if let error, !ok { row["error"] = error }
        guard var data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        try? FileManager.default.createDirectory(at: usageDir, withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: file) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: file)
        }
    }
}

// MARK: - Resident YouTube Lounge session (roku yt watch)

@MainActor
final class Lounge {
    var connected = false
    var onEvent: ([String: Any]) -> Void = { _ in }
    var onChange: () -> Void = {}
    private var proc: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var pending: [(id: Int, cont: CheckedContinuation<(Bool, String), Never>)] = []
    private var nextId = 0

    func start() {
        guard proc == nil, FileManager.default.isExecutableFile(atPath: tvScript) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = [tvScript, "yt", "watch"]
        p.environment = tvEnv()
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardInput = inp
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            Task { @MainActor in self?.feed(d) }
        }
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor in self?.stopped() }
        }
        do { try p.run() } catch { return }
        proc = p; input = inp.fileHandleForWriting
    }

    private var quickRestart = false
    /// Drop the session and start a fresh one now (Mac woke up, network changed, app came back with no session).
    func restart() {
        guard let p = proc else { start(); return }
        quickRestart = true
        p.terminate()
    }

    private func stopped() {
        proc = nil; input = nil; connected = false; onChange()
        for p in pending { p.cont.resume(returning: (false, L("YouTube 连接断开", "YouTube connection lost"))) }
        pending.removeAll()
        if quickRestart { quickRestart = false; start(); return }
        // Not paired yet (YouTube never opened on the TV) or a network problem: try again later
        Task { try? await Task.sleep(nanoseconds: 20_000_000_000); self.start() }
    }

    private func feed(_ d: Data) {
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let ev = obj["ev"] as? String else { continue }
            switch ev {
            case "connected": connected = true; onChange()
            case "disconnected": connected = false; onChange()
            case "ok", "err":
                if !pending.isEmpty {
                    let p = pending.removeFirst()
                    p.cont.resume(returning: (ev == "ok", obj["info"] as? String ?? ""))
                }
            default: onEvent(obj)
            }
        }
    }

    /// Send one command (speed 2 / seek-rel -5 / pause …) and wait for its ok/err.
    func send(_ cmd: String) async -> (Bool, String) {
        guard connected, let input else { return (false, L("YouTube 未连接", "YouTube not connected")) }
        nextId += 1
        let id = nextId
        return await withCheckedContinuation { c in
            pending.append((id, c))
            input.write((cmd + "\n").data(using: .utf8)!)
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if let i = self.pending.firstIndex(where: { $0.id == id }) {
                    self.pending.remove(at: i).cont.resume(returning: (false, L("超时", "timed out")))
                }
            }
        }
    }
}

// MARK: - Title / channel (YouTube oEmbed, no API key)

@MainActor
enum OEmbed {
    private static var cache: [String: (title: String, channel: String)] = [:]
    static func info(_ id: String) async -> (title: String, channel: String)? {
        if let c = cache[id] { return c }
        let url = URL(string: "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(id)&format=json")!
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let v = (j["title"] as? String ?? "", j["author_name"] as? String ?? "")
        cache[id] = v
        return v
    }
}

// MARK: - Play queue (~/Library/Application Support/TV Remote/queue.json)

struct QueueItem: Codable, Identifiable, Equatable {
    var uid = UUID().uuidString
    var video: String
    var title = ""
    var channel = ""
    var id: String { uid }
}

/// Last known position (last_video.json), to get back if the video is closed or replaced by accident
struct Spot: Codable, Equatable {
    var video: String
    var time: Double
    var speed: Double
    var dur: Double
    var title: String
    var at: Date
}

func speedArg(_ x: Double) -> String { x == x.rounded() ? String(Int(x)) : String(x) }

/// All YouTube video ids in pasted text (several links at once are fine)
func youtubeIds(in text: String) -> [String] {
    let pattern = #"(?:v=|youtu\.be/|shorts/|embed/|live/)([A-Za-z0-9_-]{11})|(?:^|\s)([A-Za-z0-9_-]{11})(?=\s|$)"#
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
        for g in 1...2 where m.range(at: g).location != NSNotFound { return ns.substring(with: m.range(at: g)) }
        return nil
    }
}

// MARK: - TV state and actions

@MainActor
final class TV: ObservableObject {
    // Roku ECP
    @Published var checked = false
    @Published var online = false
    @Published var powerOn = true
    @Published var app = ""
    @Published var appId = ""
    @Published var state = ""            // play / pause / buffer / close …
    @Published var ecpPos = 0            // seconds
    // YouTube Lounge
    @Published var ytConnected = false
    @Published var ytVideo: String?
    @Published var ytTime: Double?
    @Published var ytDur: Double = 0
    @Published var ytState = ""          // Playing / Paused / Buffering / Starting …
    @Published var ytSpeed: Double = 1
    @Published var ytCC: String?            // YouTube captions: nil unknown, "" off, else the language
    private var ccAutoOffDone: Set<String> = []
    /// Menu TV > Captions Off for New Videos (on by default)
    static var autoCaptionsOff: Bool { UserDefaults.standard.object(forKey: "AutoCaptionsOff") as? Bool ?? true }
    @Published var title = ""
    @Published var channel = ""
    // UI
    @Published var message = ""
    @Published var link = ""
    @Published var queue: [QueueItem] = [] { didSet { saveQueue() } }
    private var ytAt = Date()
    private var lastAdvance = Date.distantPast
    private var lastAction = Date.distantPast
    private let launchedAt = Date()
    private var startedVideo: String?        // the video we just started (not YouTube's autoplay)
    static let queueFile = usageDir.appendingPathComponent("queue.json")
    static let spotFile = usageDir.appendingPathComponent("last_video.json")
    @Published var resumeOffer: Spot?       // "Back to previous video" button
    @Published var toast: String?           // toast at the bottom
    @Published var undoRemove: (item: QueueItem, index: Int)?
    private var toastToken = 0
    private var server: LocalServer?
    private var current: Spot?              // latest reliable position
    private var spotSavedAt = Date.distantPast
    private var polling = false
    private var titled: String?
    let lounge = Lounge()

    var isYouTube: Bool { online && appId == "837" }

    /// `open -a "TV Remote" --args -DemoMode YES`: sample state for screenshots, no TV, nothing saved.
    static let demo = UserDefaults.standard.bool(forKey: "DemoMode")

    init() {
        if TV.demo {
            checked = true; online = true; app = "YouTube"; appId = "837"; state = "play"
            ytConnected = true; ytVideo = "jNQXAC9IVRw"; ytTime = 11; ytDur = 19; ytState = "Paused"; ytSpeed = 1.5
            title = "Me at the zoo"; channel = "jawed"
            queue = [QueueItem(video: "dQw4w9WgXcQ", title: "Rick Astley - Never Gonna Give You Up (Official Video)", channel: "Rick Astley"),
                     QueueItem(video: "9bZkp7q19f0", title: "PSY - GANGNAM STYLE (강남스타일) M/V", channel: "officialpsy")]
            return
        }
        lounge.onEvent = { [weak self] e in self?.loungeEvent(e) }
        lounge.onChange = { [weak self] in self?.ytConnected = self?.lounge.connected ?? false }
        lounge.start()
        // Mac woke up → the old session is likely dead: reconnect right away; app activated without a session → same
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.lounge.restart(); await self?.poll() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if !self.lounge.connected { self.lounge.restart() }
                await self.poll()
            }
        }
        server = LocalServer { [weak self] url, whereTo, t in
            guard let self else { return (500, "app not ready") }
            return whereTo == "now" ? self.playNowFromBrowser(url: url, at: t) : self.addFromBrowser(url: url, next: whereTo == "next")
        } onState: { [weak self] in self?.browserState() ?? [:] }
        server?.start()
        if let d = try? Data(contentsOf: TV.queueFile),
           let q = try? JSONDecoder().decode([QueueItem].self, from: d) { queue = q }
        for item in queue where item.title.isEmpty { fillTitle(item.uid) }
        if let d = try? Data(contentsOf: TV.spotFile),
           let sp = try? JSONDecoder().decode(Spot.self, from: d), Date().timeIntervalSince(sp.at) < 2 * 3600 {
            current = sp
            // At launch: if the TV no longer shows the last video (e.g. it was closed by accident), offer to go back
            Task {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if self.ytVideo != sp.video, self.worthResuming(sp) { self.resumeOffer = sp }
            }
        }
    }

    private func worthResuming(_ sp: Spot) -> Bool {
        sp.time > 10 && (sp.dur <= 0 || sp.time < sp.dur - 30)      // not worth it at the very start or end
    }
    private func saveSpot(force: Bool = false) {
        guard let current, force || Date().timeIntervalSince(spotSavedAt) > 5 else { return }
        spotSavedAt = Date()
        try? FileManager.default.createDirectory(at: usageDir, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(current) { try? d.write(to: TV.spotFile, options: .atomic) }
    }

    private func saveQueue() {
        if TV.demo { return }
        try? FileManager.default.createDirectory(at: usageDir, withIntermediateDirectories: true)
        if let d = try? JSONEncoder().encode(queue) { try? d.write(to: TV.queueFile, options: .atomic) }
    }
    private func fillTitle(_ uid: String) {
        guard let vid = queue.first(where: { $0.uid == uid })?.video else { return }
        Task {
            guard let info = await OEmbed.info(vid), let i = queue.firstIndex(where: { $0.uid == uid }) else { return }
            queue[i].title = info.title; queue[i].channel = info.channel
        }
    }

    // ---- State ----

    private var pollCount = 0
    /// Read the TV's state (ECP, tens of ms). Every 3 s while the window is visible, which also keeps Wi-Fi awake;
    /// every 25 s as a keep-alive while it is hidden.
    func poll() async {
        if TV.demo { return }
        if polling { return }
        polling = true; defer { polling = false }
        pollCount += 1
        async let mp = ECP.shared.call("GET", "/query/media-player")
        async let aa = ECP.shared.call("GET", "/query/active-app")
        let needPower = pollCount % 5 == 1 || !powerOn || !online
        let di = needPower ? await ECP.shared.call("GET", "/query/device-info") : (true, "")
        let (m, a) = await (mp, aa)
        checked = true
        guard m.ok || a.ok else { online = false; return }
        online = true
        if needPower, di.0, let pm = firstMatch(#"<power-mode>([^<]*)"#, in: di.1) { powerOn = pm == "PowerOn" }
        let wasYouTube = appId == "837"
        appId = firstMatch(#"<app id="([^"]*)""#, in: a.body) ?? ""
        if wasYouTube, appId != "837", let c = current, worthResuming(c), resumeOffer == nil {
            resumeOffer = c                                    // left YouTube → offer to go back
        }
        app = firstMatch(#"<app[^>]*>([^<]*)</app>"#, in: a.body) ?? ""
        state = firstMatch(#"state="([a-z]+)""#, in: m.body) ?? ""
        ecpPos = (Int(firstMatch(#"<position>(\d+)"#, in: m.body) ?? "") ?? 0) / 1000
    }

    private func loungeEvent(_ e: [String: Any]) {
        switch e["ev"] as? String {
        case "now", "state":
            let prevVideo = ytVideo, prevState = ytState, prevDur = ytDur
            let prevPos = position(at: Date())
            if let v = e["video"] as? String, !v.isEmpty, v != ytVideo {
                ytVideo = v; ytDur = 0; title = ""; channel = ""; ytCC = nil; fetchTitle(v)
                autoCaptionsOff(v)
            }
            if let t = e["time"] as? Double { ytTime = t; ytAt = Date() }
            if let d = e["dur"] as? Double, d > 0 { ytDur = d }
            if let s = e["state"] as? String {
                ytState = s
                stateEvents.append((Date(), s, ytVideo))
                if stateEvents.count > 50 { stateEvents.removeFirst(stateEvents.count - 50) }
            }
            // video replaced (not by us, and the old one wasn't ending) → offer the saved position
            if let prev = current, let v = ytVideo, v != prev.video, v != startedVideo,
               worthResuming(prev), !(prevDur > 0 && prevPos > prevDur - 20) {
                resumeOffer = prev
            }
            if ytState == "Stopped", let c = current, worthResuming(c), resumeOffer == nil { resumeOffer = c }
            if let v = ytVideo, let t = ytTime, t > 0, ["Playing", "Paused"].contains(ytState) {
                current = Spot(video: v, time: t, speed: ytSpeed, dur: ytDur, title: title, at: Date())
                if resumeOffer?.video == v { resumeOffer = nil }
                saveSpot()
            }
            // Video finished → next in the queue.
            // "Finished" = Lounge state 0 (pyytlounge calls it Buffering; YouTube means ended),
            // or YouTube jumped to a recommendation (the old one was ending and we didn't start the new one).
            let ended = ytState == "Buffering" && prevState != "Buffering" && prevState != ""
            let autoplayed = prevVideo != nil && ytVideo != prevVideo && ytVideo != startedVideo
                && prevDur > 0 && prevPos > prevDur - 20
            if ended || autoplayed { advanceQueue() }
        case "cc":
            if let v = e["video"] as? String, v != ytVideo, !v.isEmpty { break }
            ytCC = e["lang"] as? String ?? ""
        case "speed":
            if let s = e["speed"] as? Double { ytSpeed = s; current?.speed = s }
        default: break
        }
    }

    private func fetchTitle(_ id: String) {
        guard titled != id else { return }
        titled = id
        Task {
            guard let info = await OEmbed.info(id), self.ytVideo == id else { return }
            self.title = info.title; self.channel = info.channel
            if self.current?.video == id { self.current?.title = info.title }
        }
    }

    /// Trustworthy YouTube info (Lounge connected and YouTube is the active app)
    var hasNowPlaying: Bool { isYouTube && ytConnected && ytVideo != nil }

    /// Current position (s). YouTube: Lounge time advanced by speed; other apps: ECP.
    func position(at now: Date) -> Double {
        if hasNowPlaying, let t = ytTime {
            let moving = ytState == "Playing"
            let p = t + (moving ? now.timeIntervalSince(ytAt) * ytSpeed : 0)
            return ytDur > 0 ? min(p, ytDur) : p
        }
        return Double(ecpPos)
    }
    var playing: Bool { hasNowPlaying ? ytState == "Playing" : state == "play" }
    var paused: Bool { hasNowPlaying ? ytState == "Paused" : state == "pause" }

    // ---- Actions (each one adds a usage-log line) ----

    private func perform(_ action: String, _ via: Trigger, note: String = "", extra: [String: Any] = [:],
                         confirm: (() async -> [String: Any])? = nil,
                         _ work: @escaping () async -> (Bool, String)) {
        if TV.demo { message = note; return }
        let appAtPress = app.isEmpty ? (online ? "home" : "offline") : app
        let start = Date()
        var extra = extra
        if lastAction != .distantPast {
            extra["idle_s"] = Int(start.timeIntervalSince(lastAction))   // since the previous action (how slow is the first press after idling)
        }
        extra["up_s"] = Int(start.timeIntervalSince(launchedAt))         // how long the app has been open
        lastAction = start
        message = L("已发送…", "Sent…")                                                // feedback first, don't wait for the TV
        Task {
            let (ok, out) = await work()
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            var err: String?
            if ok {
                message = note
                if !note.isEmpty {   // the note fades after 4 s
                    Task { try? await Task.sleep(nanoseconds: 4_000_000_000); if self.message == note { self.message = "" } }
                }
            }
            else {
                let last = out.split(separator: "\n").last.map(String.init) ?? ""
                err = last.isEmpty ? L("无响应", "no response") : last
                if last.contains("not found") { online = false; message = L("连不上电视", "Can't reach the TV") }
                else { message = L("没成功：", "Didn't work: ") + err! }
            }
            if ok, let confirm { extra.merge(await confirm()) { _, b in b } }
            Usage.log(action, via, app: appAtPress, ok: ok, ms: ms, error: err, extra: extra)
            try? await Task.sleep(nanoseconds: 500_000_000)
            await poll()
        }
    }
    private func ecpKey(_ k: String) -> () async -> (Bool, String) { { await ECP.shared.key(k) } }
    /// YouTube command: through the resident Lounge session; if it is down, a one-shot `roku yt` (same cached token)
    private func yt(_ cmd: String) -> () async -> (Bool, String) {
        { [lounge] in
            if lounge.connected { return await lounge.send(cmd) }
            let r = await runTV(["yt"] + cmd.split(separator: " ").map(String.init), timeout: 30)
            return (r.ok, r.out)
        }
    }

    func key(_ k: String, _ action: String, _ via: Trigger, note: String = "") {
        perform(action, via, note: note, ecpKey(k))
    }

    /// Which way play/pause goes in YouTube: "ecp" (Roku Play key, straight over the LAN — default) or "lounge"
    /// (through YouTube's servers). `defaults write <bundle id> PlayPauseRoute lounge` to compare.
    static var playRoute: String { UserDefaults.standard.string(forKey: "PlayPauseRoute") ?? "ecp" }

    func togglePlay(_ via: Trigger) {
        let route = isYouTube ? TV.playRoute : "ecp"
        let loungeKnown = isYouTube && ytConnected && ytVideo != nil && ["Playing", "Paused", "Buffering", "Starting"].contains(ytState)
        let t0 = Date()
        if !loungeKnown && !["play", "pause", "buffer"].contains(state) || (isYouTube && !loungeKnown) {
            // State unknown (e.g. right after launch, Lounge not connected yet): read ECP first, never send Back here.
            // (Bug once seen: an empty state right after launch was taken as paused → play + Back → the video closed.)
            perform("play_pause", via, note: "", extra: ["route": route]) { [weak self] in
                guard let self else { return (false, "") }
                await self.poll()
                if route == "lounge" && self.isYouTube {
                    switch self.state {
                    case "play", "buffer": return await self.yt("pause")()
                    case "pause": return await self.yt("play")()
                    default: break
                    }
                }
                return await ECP.shared.key("Play")
            }
            return
        }
        let isPlaying = loungeKnown ? ytState != "Paused" : state != "pause"
        let want = isPlaying ? "pause" : "play"
        let video = ytVideo
        let snapshot = current
        let send: () async -> (Bool, String) = route == "lounge" ? yt(want) : ecpKey("Play")
        if ytTime != nil { ytTime = position(at: Date()); ytAt = Date() }
        perform("play_pause", via, note: isPlaying ? L("已暂停", "Paused") : L("继续播放", "Playing"),
                extra: ["route": route, "to": want],
                confirm: { [weak self] in
                    guard let self else { return [:] }
                    // Real end-to-end latency: until the TV itself reports the new state
                    let c = await self.confirmState(want, since: t0)
                    // Resume in YouTube: the control bar stays up; one Back ~1 s later hides it — but only
                    // when the TV confirmed it is playing (without the bar, Back would leave the video).
                    if want == "play", self.isYouTube, c.confirmed { self.hideBarAfterResume(video: video, snapshot: snapshot) }
                    return c.fields
                }, send)
        ytState = isPlaying ? "Paused" : "Playing"; state = want      // optimistic UI only; never used as confirmation
    }

    /// Real playback-state changes from Lounge (not the optimistic UI state), for latency and safety checks.
    private var stateEvents: [(at: Date, state: String, video: String?)] = []

    /// Wait (≤ 8 s) until the TV reports `want` ("play" / "pause") — via a Lounge event or ECP's player state.
    private func confirmState(_ want: String, since t0: Date) async -> (confirmed: Bool, fields: [String: Any]) {
        let loungeWant = want == "play" ? "Playing" : "Paused"
        var tLounge: Int?, tEcp: Int?
        while Date().timeIntervalSince(t0) < 8, tLounge == nil || tEcp == nil {
            if tLounge == nil, let ev = stateEvents.last(where: { $0.at > t0 && $0.state == loungeWant }) {
                tLounge = Int(ev.at.timeIntervalSince(t0) * 1000)
            }
            if tEcp == nil {
                let r = await ECP.shared.call("GET", "/query/media-player")
                if r.ok, firstMatch(#"state="([a-z]+)""#, in: r.body) == want { tEcp = Int(Date().timeIntervalSince(t0) * 1000) }
            }
            if tLounge != nil && (tEcp != nil || !isYouTube) { break }
            if tEcp != nil && !(isYouTube && lounge.connected) { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        var f: [String: Any] = [:]
        if let tLounge { f["tv_ms_lounge"] = tLounge }
        if let tEcp { f["tv_ms_ecp"] = tEcp }
        let first = [tLounge, tEcp].compactMap { $0 }.min()
        if let first { f["tv_ms"] = first; f["tv_by"] = first == tLounge ? "lounge_event" : "ecp_state" }
        else { f["tv_ms"] = NSNull(); f["tv_by"] = "timeout" }
        return (first != nil, f)
    }

    private func hideBarAfterResume(video: String?, snapshot: Spot?) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await self.poll()
            // still the same video, still playing according to the TV itself
            let lastLounge = self.stateEvents.last
            guard self.appId == "837", self.ytVideo == video, self.state == "play" || lastLounge?.state == "Playing",
                  lastLounge?.state != "Paused" else { return }
            _ = await ECP.shared.key("Back")
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            await self.poll()
            let exited = self.appId != "837" || self.ytState == "Stopped" || self.ytVideo != video
                || ["close", "stop", "none"].contains(self.state)
            if exited, let sp = snapshot ?? self.current {
                Usage.log("back_exited_video", .auto, app: self.app, ok: false, ms: 0,
                          error: L("Back 退出了视频，自动恢复", "Back closed the video; restored it"))
                self.restore(sp, .auto)
            }
        }
    }

    /// Go back to the saved video and position (and its speed)
    func restore(_ sp: Spot, _ via: Trigger) {
        resumeOffer = nil
        startedVideo = sp.video
        let t = Int(sp.time)
        perform(via == .auto ? "auto_restore" : "restore_video", via, note: L("已回到刚才的视频", "Back to the previous video")) { [weak self] in
            guard let self else { return (false, "") }
            if self.isYouTube && self.lounge.connected {
                let r = await self.lounge.send("play-video \(sp.video) \(t)")
                guard r.0 else { return r }
            } else {
                let r = await ECP.shared.launch("837", contentId: sp.video)
                guard r.0 else { return r }
                for _ in 0..<40 {                       // YouTube cold start + Lounge reconnect: wait up to 20 s
                    if self.lounge.connected && self.ytVideo == sp.video { break }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                guard self.lounge.connected else { return (false, L("YouTube 打开了，但还没连上，没能跳到 \(TV.clock(sp.time))", "YouTube opened but isn't connected yet; couldn't jump to \(TV.clock(sp.time))")) }
                _ = await self.lounge.send("seek \(t)")
            }
            if sp.speed != 1 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                _ = await self.lounge.send("speed \(speedArg(sp.speed))")
            }
            return (true, "")
        }
    }

    /// New video → turn YouTube's captions off (once per video), unless the setting is off.
    private func autoCaptionsOff(_ v: String) {
        guard TV.autoCaptionsOff, !ccAutoOffDone.contains(v) else { return }
        ccAutoOffDone.insert(v)
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)      // let the player load the track first
            guard self.ytVideo == v, self.lounge.connected else { return }
            if self.ytCC == "" { return }                          // already off
            let start = Date()
            let (ok, info) = await self.lounge.send("cc off")
            Usage.log("cc_auto_off", .auto, app: self.app, ok: ok, ms: Int(Date().timeIntervalSince(start) * 1000),
                      error: ok ? nil : info)
        }
    }
    func toggleCC(_ via: Trigger) {
        guard isYouTube else { message = L("字幕开关只在 YouTube 打开时可用", "Captions work only in YouTube"); return }
        let on = !(ytCC ?? "").isEmpty
        ytCC = on ? "" : (ytCC ?? "…")
        perform("cc_toggle", via, note: on ? L("字幕已关", "Captions off") : L("字幕已开", "Captions on"),
                extra: ["to": on ? "off" : "on"], yt(on ? "cc off" : "cc on"))
    }

    /// Seek bar: jump to a time
    func seekTo(_ t: Double, _ via: Trigger) {
        guard isYouTube else { return }
        ytTime = t; ytAt = Date()
        perform("seek_bar", via, note: L("跳到 \(TV.clock(t))", "Jumped to \(TV.clock(t))"), yt("seek \(Int(t))"))
    }
    func setSpeed(_ x: Double, _ via: Trigger) {
        let name = x == 1.5 ? "1.5" : String(Int(x))
        guard isYouTube else { message = L("倍速只在 YouTube 打开时可用", "Speed works only in YouTube"); return }
        ytSpeed = x
        perform("speed_\(name)x", via, note: L("倍速 \(name)x", "Speed \(name)x"), yt("speed \(name)"))
    }
    func seek(_ d: Int, _ via: Trigger) {
        guard isYouTube else { message = L("快进/回退只在 YouTube 打开时可用", "Seeking works only in YouTube"); return }
        if ytTime != nil {   // move the UI now; the TV's event corrects it
            ytTime = max(0, position(at: Date()) + Double(d)); ytAt = Date()
        }
        let action = d < 0 ? "seek_back_\(-d)" : "seek_fwd_\(d)"
        perform(action, via, note: d < 0 ? L("已回退 \(-d) 秒", "Back \(-d) s") : L("已快进 \(d) 秒", "Forward \(d) s"), yt("seek-rel \(d)"))
    }
    func openYouTube(_ via: Trigger) { perform("open_youtube", via, note: L("已打开 YouTube", "YouTube opened")) { await ECP.shared.launch("837") } }
    func playLink(_ via: Trigger) {
        let ids = youtubeIds(in: link)
        guard let first = ids.first else {
            message = L("请粘贴 YouTube 链接（youtube.com/watch?v=… 或 youtu.be/…）", "Paste a YouTube link (youtube.com/watch?v=… or youtu.be/…)"); return
        }
        if ids.count > 1 {   // several links: play the first, queue the rest
            let rest = ids.dropFirst().map { QueueItem(video: $0) }
            queue.append(contentsOf: rest); rest.forEach { fillTitle($0.uid) }
            Usage.log("queue_add", via, app: app, ok: true, ms: 0, error: nil, extra: ["n": rest.count, "where": "end"])
        }
        perform("play_url", via, note: L("已在电视上播放", "Playing on TV"), playVideo(first))
        link = ""
    }
    /// Play a video: via Lounge if YouTube is open (no app relaunch), else launch YouTube over ECP with a contentId
    private func playVideo(_ id: String) -> () async -> (Bool, String) {
        startedVideo = id
        let viaLounge = isYouTube && lounge.connected
        return { [lounge] in
            if viaLounge { return await lounge.send("play-video \(id)") }
            return await ECP.shared.launch("837", contentId: id)
        }
    }
    func addToQueue(next: Bool, _ via: Trigger) {
        let ids = youtubeIds(in: link)
        guard !ids.isEmpty else { message = L("没找到 YouTube 链接", "No YouTube link found"); return }
        let items = ids.map { QueueItem(video: $0) }
        if next { queue.insert(contentsOf: items, at: 0) } else { queue.append(contentsOf: items) }
        items.forEach { fillTitle($0.uid) }
        link = ""
        message = next ? L("已插到下一个", "Queued next") : L("已加到队列最后", "Added to end of queue")
        Usage.log("queue_add", via, app: app, ok: true, ms: 0, error: nil,
                  extra: ["n": items.count, "where": next ? "next" : "end"])
    }
    func playFromQueue(_ item: QueueItem, _ via: Trigger) {
        queue.removeAll { $0.uid == item.uid }
        perform("queue_play", via, note: L("正在播放", "Playing"), playVideo(item.video))
    }
    func removeFromQueue(_ item: QueueItem, _ via: Trigger) {
        guard let i = queue.firstIndex(where: { $0.uid == item.uid }) else { return }
        queue.remove(at: i)
        undoRemove = (item, i)
        showToast(L("已移出：\(item.title.isEmpty ? item.video : item.title)", "Removed: \(item.title.isEmpty ? item.video : item.title)"), seconds: 6)
        Usage.log("queue_remove", via, app: app, ok: true, ms: 0, error: nil)
    }
    func undoLastRemove() {
        guard let u = undoRemove else { return }
        queue.insert(u.item, at: min(u.index, queue.count))
        undoRemove = nil; toast = nil
        Usage.log("queue_undo_remove", .click, app: app, ok: true, ms: 0, error: nil)
    }
    func moveQueue(from: IndexSet, to: Int, _ via: Trigger = .click, how: String = "drag") {
        queue.move(fromOffsets: from, toOffset: to)
        Usage.log("queue_move", via, app: app, ok: true, ms: 0, error: nil, extra: ["how": how])
    }
    func moveItem(_ item: QueueItem, by d: Int) {
        guard let i = queue.firstIndex(where: { $0.uid == item.uid }) else { return }
        let j = i + d
        guard j >= 0, j < queue.count else { return }
        moveQueue(from: IndexSet(integer: i), to: d > 0 ? j + 1 : j, .click, how: d > 0 ? "down" : "up")
    }
    func showToast(_ text: String, seconds: Double = 2.5) {
        toastToken += 1
        let mine = toastToken
        toast = text
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            if self.toastToken == mine { self.toast = nil; self.undoRemove = nil }
        }
    }

    /// What the extension's popup shows: the TV's state, now playing and the first queue items.
    func browserState() -> [String: Any] {
        var now: [String: Any] = ["online": online, "app": app, "state": playing ? "playing" : paused ? "paused" : state]
        if hasNowPlaying, let v = ytVideo {
            now["video"] = v; now["title"] = title; now["channel"] = channel
            now["time"] = position(at: Date()); now["duration"] = ytDur
        }
        let q = queue.prefix(5).map { ["video": $0.video, "title": $0.title, "channel": $0.channel] }
        return ["now": now, "queue": Array(q), "queueCount": queue.count]
    }

    /// "Play on TV now" from the Chrome extension: replaces what is playing (queue untouched),
    /// starting where the browser's player was.
    func playNowFromBrowser(url: String, at t: Double) -> (Int, String) {
        guard let id = youtubeIds(in: url).first else { return (400, "not a YouTube video link") }
        startedVideo = id
        let sec = Int(t)
        showToast(L("浏览器：正在电视上播", "Browser: playing on TV") + (sec > 3 ? " · \(TV.clock(t))" : ""))
        perform("play_now_from_browser", .browser, note: L("正在电视上播", "Playing on TV")) { [weak self] in
            guard let self else { return (false, "") }
            if self.isYouTube && self.lounge.connected {
                return await self.lounge.send(sec > 3 ? "play-video \(id) \(sec)" : "play-video \(id)")
            }
            let r = await ECP.shared.launch("837", contentId: id)
            guard r.0, sec > 3 else { return r }
            for _ in 0..<40 {                           // YouTube cold start + Lounge reconnect
                if self.lounge.connected && self.ytVideo == id { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if self.lounge.connected { _ = await self.lounge.send("seek \(sec)") }
            return (true, "")
        }
        Task { if let info = await OEmbed.info(id) { self.showToast(L("正在电视上播：", "Playing on TV: ") + info.title) } }
        return (200, "playing")
    }

    /// "Add to TV queue" from the Chrome extension (see LocalServer)
    func addFromBrowser(url: String, next: Bool) -> (Int, String) {
        guard let id = youtubeIds(in: url).first else { return (400, "not a YouTube video link") }
        let item = QueueItem(video: id)
        if next { queue.insert(item, at: 0) } else { queue.append(item) }
        fillTitle(item.uid)
        Usage.log("queue_add_from_browser", .browser, app: app, ok: true, ms: 0, error: nil,
                  extra: ["where": next ? "next" : "end"])
        showToast(next ? L("浏览器：已插到下一个", "Browser: queued next") : L("浏览器：已加入电视队列", "Browser: added to TV queue"))
        Task {
            if let info = await OEmbed.info(id) {
                self.showToast((next ? L("下一个播：", "Up next: ") : L("已加入队列：", "Queued: ")) + info.title)
            }
        }
        return (200, next ? "queued next" : "queued")
    }
    private func advanceQueue() {
        guard !queue.isEmpty, Date().timeIntervalSince(lastAdvance) > 15 else { return }
        lastAdvance = Date()
        let item = queue.removeFirst()
        perform("queue_play_next", .auto, note: L("接着播队列：\(item.title.isEmpty ? item.video : item.title)", "Next from queue: \(item.title.isEmpty ? item.video : item.title)"),
                playVideo(item.video))
    }

    /// Open the video's YouTube page in the default browser (optionally at a time)
    func openOnYouTube(_ id: String, at t: Double? = nil, _ via: Trigger) {
        var s = "https://www.youtube.com/watch?v=\(id)"
        if let t, t >= 1 { s += "&t=\(Int(t))s" }
        if let url = URL(string: s) { NSWorkspace.shared.open(url) }
        Usage.log("open_on_youtube", via, app: app, ok: true, ms: 0, error: nil)
    }

    func powerOn(_ via: Trigger) { key("PowerOn", "power_on", via, note: L("已发送开机", "Turn-on sent")) }
    func powerOff(_ via: Trigger) { key("PowerOff", "power_off", via, note: L("已发送关机", "Turn-off sent")) }

    static func clock(_ s: Double) -> String {
        let s = Int(s.rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                         : String(format: "%d:%02d", s / 60, s % 60)
    }
}

// MARK: - Visual components

/// Window background: vibrancy, with extra white in light mode
struct WindowBackground: View {
    @Environment(\.colorScheme) var scheme
    var body: some View {
        ZStack {
            VisualEffect()
            if scheme == .light { Color.white.opacity(0.55) }
        }.ignoresSafeArea()
    }
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .underWindowBackground; v.blendingMode = .behindWindow; v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Raised surface: white + soft shadow in light mode, translucent white + hairline in dark mode
struct Raised<S: Shape>: ViewModifier {
    let shape: S
    var fill: Color? = nil
    @Environment(\.colorScheme) var scheme
    func body(content: Content) -> some View {
        let dark = scheme == .dark
        content.background(
            shape.fill(fill ?? (dark ? Color.white.opacity(0.08) : Color.white.opacity(0.92)))
                .overlay(shape.stroke(dark ? Color.white.opacity(0.09) : Color.black.opacity(0.05), lineWidth: 0.5))
                .shadow(color: .black.opacity(dark ? 0.35 : 0.09), radius: dark ? 6 : 10, y: dark ? 2 : 4)
        )
    }
}
extension View {
    func raised<S: Shape>(_ s: S, fill: Color? = nil) -> some View { modifier(Raised(shape: s, fill: fill)) }
}

/// Slight shrink + darken while pressed
struct PressStyle: ButtonStyle {
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration c: Configuration) -> some View {
        c.label
            .scaleEffect(c.isPressed ? 0.92 : 1)
            .brightness(c.isPressed ? -0.06 : 0)
            .opacity(enabled ? 1 : 0.32)
            .animation(.spring(response: 0.18, dampingFraction: 0.6), value: c.isPressed)
            .contentShape(Rectangle())
    }
}

/// Round icon button with an optional caption
struct RoundButton: View {
    let icon: String
    var label: String? = nil
    var size: CGFloat = 46
    var iconSize: CGFloat = 17
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: iconSize, weight: .semibold))
                    .frame(width: size, height: size)
                    .raised(Circle())
                if let label { Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary) }
            }
        }.buttonStyle(PressStyle())
    }
}

/// One segment of a capsule group
struct Segment<L: View>: View {
    var selected = false
    let action: () -> Void
    @ViewBuilder let label: () -> L
    var body: some View {
        Button(action: action) {
            label()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(Capsule().fill(selected ? Color.tvAccent : .clear).padding(3))
        }.buttonStyle(PressStyle())
    }
}

struct CapsuleGroup<C: View>: View {
    @ViewBuilder let content: () -> C
    var body: some View {
        HStack(spacing: 0) { content() }
            .frame(height: 42)
            .raised(Capsule())
    }
}

// MARK: - D-pad

struct DPad: View {
    @ObservedObject var tv: TV
    let d: CGFloat = 216
    var body: some View {
        ZStack {
            Circle().frame(width: d, height: d).foregroundStyle(.clear).raised(Circle())
            Circle().stroke(Color.primary.opacity(0.05), lineWidth: 1).frame(width: d - 34, height: d - 34)
            arrow("chevron.up", "Up", "dpad_up").offset(y: -d * 0.36)
            arrow("chevron.down", "Down", "dpad_down").offset(y: d * 0.36)
            arrow("chevron.left", "Left", "dpad_left").offset(x: -d * 0.36)
            arrow("chevron.right", "Right", "dpad_right").offset(x: d * 0.36)
            Button { tv.key("Select", "ok", .click) } label: {
                Text("OK").font(.system(size: 17, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.white)
                    .frame(width: 84, height: 84)
                    .background(Circle().fill(Color.tvAccent))
                    .shadow(color: Color.tvAccent.opacity(0.35), radius: 8, y: 3)
            }.buttonStyle(PressStyle())
        }
        .frame(width: d, height: d)
    }
    func arrow(_ icon: String, _ key: String, _ action: String) -> some View {
        Button { tv.key(key, action, .click) } label: {
            Image(systemName: icon).font(.system(size: 19, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 60, height: 60)
                .contentShape(Circle())
        }.buttonStyle(ArrowStyle())
    }
}

struct ArrowStyle: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View {
        c.label
            .background(Circle().fill(Color.tvAccent.opacity(c.isPressed ? 0.18 : 0)))
            .scaleEffect(c.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.18, dampingFraction: 0.6), value: c.isPressed)
    }
}

// MARK: - Draggable seek bar (shows the target while dragging, seeks on release)

struct SeekBar: View {
    let frac: Double
    @Binding var drag: Double?
    let onSeek: (Double) -> Void
    @State var hover = false
    @Environment(\.isEnabled) var enabled
    var body: some View {
        GeometryReader { g in
            let f = drag ?? frac
            let active = enabled && (hover || drag != nil)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.1)).frame(height: active ? 6 : 4)
                Capsule().fill(Color.tvAccent).frame(width: max(4, g.size.width * f), height: active ? 6 : 4)
                if active {
                    Circle().fill(Color.tvAccent).frame(width: 13, height: 13)
                        .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
                        .offset(x: g.size.width * f - 6.5)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { v in if enabled { drag = min(1, max(0, v.location.x / g.size.width)) } }
                .onEnded { v in
                    guard enabled else { return }
                    let f = min(1, max(0, v.location.x / g.size.width))
                    drag = nil
                    onSeek(f)
                })
            .onHover { hover = $0 }
            .animation(.easeOut(duration: 0.12), value: active)
        }
        .frame(height: 14)
        .help(L("点或拖动跳到这里", "Click or drag to seek"))
    }
}

// MARK: - Now playing card

struct NowPlaying: View {
    @ObservedObject var tv: TV
    @State var hover = false
    @State var drag: Double? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                content(now: ctx.date)
            }
            if let sp = tv.resumeOffer { resumeBanner(sp) }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 112, alignment: .leading)
        .raised(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder func content(now: Date) -> some View {
        if !tv.checked {
            row(icon: "antenna.radiowaves.left.and.right", tint: .secondary, title: L("正在连接电视…", "Connecting to the TV…"), sub: nil)
        } else if !tv.online {
            row(icon: "wifi.exclamationmark", tint: .red, title: L("连不上电视", "Can't reach the TV"),
                sub: L("请确认电视开着，Mac 和电视在同一个网络。每 3 秒自动重试。", "Check that the TV is on and on the same network as this Mac. Retrying every 3 s."))
        } else if !tv.powerOn {
            row(icon: "moon.zzz.fill", tint: .orange, title: L("电视待机中", "TV is in standby"), sub: L("点右上角电源键开机", "Use the power button (top right) to turn it on"))
        } else if tv.hasNowPlaying {
            youtube(now: now)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                row(icon: tv.isYouTube ? "play.rectangle.fill" : "tv", tint: Color.tvAccent,
                    title: tv.app.isEmpty ? L("主页", "Home") : tv.app, sub: stateText)
                if tv.ecpPos > 0 {
                    Text(TV.clock(tv.position(at: now))).font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    func resumeBanner(_ sp: Spot) -> some View {
        HStack(spacing: 8) {
            Button { tv.restore(sp, .click) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.uturn.backward.circle.fill").font(.system(size: 14))
                    Text(L("回到刚才的视频（\(TV.clock(sp.time))）", "Back to previous video (\(TV.clock(sp.time)))")).font(.system(size: 12, weight: .semibold))
                    if !sp.title.isEmpty {
                        Text(sp.title).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .foregroundStyle(Color.tvAccent)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Capsule().fill(Color.tvAccent.opacity(0.12)))
            }.buttonStyle(PressStyle())
            Spacer(minLength: 0)
            Button { tv.resumeOffer = nil } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.tertiary)
            }.buttonStyle(.plain).help(L("不用了", "Dismiss"))
        }
    }

    var stateText: String? {
        if !tv.message.isEmpty { return tv.message }
        switch tv.state {
        case "play": return L("播放中", "Playing")
        case "pause": return L("已暂停", "Paused")
        case "buffer", "startup": return L("缓冲中", "Buffering")
        default: return nil
        }
    }

    func row(icon: String, tint: Color, title: String, sub: String?) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon).font(.system(size: 22, weight: .semibold)).foregroundStyle(tint)
                .frame(width: 52, height: 52)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(tint.opacity(0.12)))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 20, weight: .semibold))
                if let sub { Text(sub).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 0)
        }
    }

    func youtube(now: Date) -> some View {
        let pos = tv.position(at: now)
        let frac = tv.ytDur > 0 ? min(1, pos / tv.ytDur) : 0
        return VStack(alignment: .leading, spacing: 11) {
            Button { if let v = tv.ytVideo { tv.openOnYouTube(v, at: pos, .click) } } label: {
            HStack(alignment: .top, spacing: 12) {
                AsyncImage(url: URL(string: "https://i.ytimg.com/vi/\(tv.ytVideo ?? "")/mqdefault.jpg")) { img in
                    img.resizable().aspectRatio(contentMode: .fill)
                } placeholder: { Color.primary.opacity(0.08) }
                .frame(width: 112, height: 63)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(tv.title.isEmpty ? "YouTube" : tv.title)
                        .font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        .underline(hover)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(tv.channel.isEmpty ? "YouTube" : tv.channel)
                        .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.primary)
            .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { h in hover = h; if h { NSCursor.pointingHand.push() } else { NSCursor.pop() } }
            .help(L("在浏览器里打开这一集（从当前进度）", "Open this video in the browser (at the current time)"))
            VStack(spacing: 3) {
                SeekBar(frac: frac, drag: $drag) { f in if tv.ytDur > 0 { tv.seekTo(f * tv.ytDur, .click) } }
                    .disabled(tv.ytDur <= 0)
                HStack(spacing: 6) {
                    Text(TV.clock(drag.map { $0 * tv.ytDur } ?? pos))
                        .foregroundStyle(drag == nil ? Color.secondary : Color.tvAccent)
                    Image(systemName: tv.playing ? "play.fill" : tv.paused ? "pause.fill" : "hourglass")
                        .font(.system(size: 8)).foregroundStyle(.tertiary)
                    if tv.ytSpeed != 1 {
                        Text(tv.ytSpeed == 1.5 ? "1.5x" : "\(Int(tv.ytSpeed))x")
                            .font(.system(size: 10, weight: .bold)).foregroundStyle(Color.tvAccent)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.tvAccent.opacity(0.14)))
                    }
                    Spacer()
                    if !tv.message.isEmpty { Text(tv.message).lineLimit(1) }
                    Spacer()
                    Text(tv.ytDur > 0 ? "−" + TV.clock(max(0, tv.ytDur - pos)) : "")
                }
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Main view

struct ContentView: View {
    @ObservedObject var tv: TV
    @State var confirmOff = false
    @State var lastPoll = Date()
    @FocusState var linkFocused: Bool
    let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 14) {
            header
            HStack(alignment: .top, spacing: 26) {
                // Left: now playing + transport
                VStack(spacing: 18) {
                    NowPlaying(tv: tv)
                    transport
                    HStack(spacing: 12) {
                        CapsuleGroup {
                            Segment(action: { tv.key("VolumeDown", "vol_down", .click) }) {
                                Image(systemName: "speaker.minus.fill").font(.system(size: 14, weight: .semibold))
                            }
                            Divider().frame(height: 18)
                            Segment(action: { tv.key("VolumeUp", "vol_up", .click) }) {
                                Image(systemName: "speaker.plus.fill").font(.system(size: 14, weight: .semibold))
                            }
                        }
                        .frame(width: 128)
                        .disabled(!tv.online).help(L("音量（键盘 − / +；静音在右键菜单或「电视」菜单，键盘 M）", "Volume (keys − / +; mute: right-click, the TV menu, or M)"))
                        .contextMenu { Button(L("静音 / 取消静音", "Mute / Unmute")) { tv.key("VolumeMute", "mute", .menu, note: L("已切换静音", "Mute toggled")) } }
                        CapsuleGroup {
                            ForEach([1.0, 1.5, 2.0], id: \.self) { x in
                                Segment(selected: tv.isYouTube && tv.ytSpeed == x, action: { tv.setSpeed(x, .click) }) {
                                    Text(x == 1.5 ? "1.5×" : "\(Int(x))×").font(.system(size: 13, weight: .semibold, design: .rounded))
                                }
                            }
                        }.disabled(!tv.isYouTube).help(tv.isYouTube ? L("YouTube 倍速", "YouTube speed") : L("倍速只在 YouTube 打开时可用", "Speed works only in YouTube"))
                        let ccOn = !(tv.ytCC ?? "").isEmpty
                        Button { tv.toggleCC(.click) } label: {
                            Image(systemName: ccOn ? "captions.bubble.fill" : "captions.bubble")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(ccOn ? Color.white : Color.primary)
                                .frame(width: 42, height: 42)
                                .background(Circle().fill(ccOn ? Color.tvAccent : .clear))
                                .raised(Circle())
                        }
                        .buttonStyle(PressStyle()).disabled(!tv.isYouTube)
                        .help(ccOn ? L("字幕：开（点一下关，键盘 C）", "Captions on (click to turn off, key C)")
                                   : L("字幕：关（点一下开，键盘 C）", "Captions off (click to turn on, key C)"))
                    }
                    linkField
                }
                .frame(width: 388)
                // Middle: D-pad + Back / Home / YouTube
                VStack(spacing: 22) {
                    DPad(tv: tv).disabled(!tv.online)
                    HStack(spacing: 0) {
                        RoundButton(icon: "arrow.uturn.backward", label: L("返回", "Back")) { tv.key("Back", "back", .click) }.frame(maxWidth: .infinity)
                        RoundButton(icon: "house.fill", label: L("主页", "Home")) { tv.key("Home", "home", .click) }.frame(maxWidth: .infinity)
                        RoundButton(icon: "play.rectangle.fill", label: "YouTube") { tv.openYouTube(.click) }.frame(maxWidth: .infinity)
                    }.disabled(!tv.online)
                }
                .frame(width: 236)
                .padding(.top, 2)
                // Right: play queue
                QueuePanel(tv: tv).frame(width: 272, height: 333)
            }
            Text(L("空格 播放/暂停　方向键 移动　⏎ OK　⇧← / ⇧→ ±5 秒　− / + 音量　M 静音　C 字幕　⌫ 返回　·　队列：拖动排序，右键更多", "Space play/pause   Arrows move   ⏎ OK   ⇧← / ⇧→ ±5 s   − / + volume   M mute   C captions   ⌫ back   ·   Queue: drag to reorder, right-click for more"))
                .font(.system(size: 10.5)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 24).padding(.bottom, 18).padding(.top, 3)
        .fixedSize()
        .padding(.top, -28)        // hidden title bar: put the header on the traffic-light row
        .overlay(alignment: .bottom) {
            if let t = tv.toast {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.tvAccent)
                    Text(t).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    if tv.undoRemove != nil {
                        Button(L("撤销", "Undo")) { tv.undoLastRemove() }
                            .buttonStyle(.plain).font(.system(size: 12, weight: .bold)).foregroundStyle(Color.tvAccent)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .frame(maxWidth: 460)
                .raised(Capsule())
                .padding(.bottom, 26)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: tv.toast)
        .background(WindowBackground())
        .background(KeyCatcher(tv: tv))
        .contentShape(Rectangle())
        .onTapGesture { linkFocused = false }
        .confirmationDialog(L("确定把电视关机吗？", "Turn the TV off?"), isPresented: $confirmOff) {
            Button(L("关机", "Turn Off"), role: .destructive) { tv.powerOff(.click) }
            Button(L("取消", "Cancel"), role: .cancel) {}
        }
        .task {
            // don't let the text field take focus at launch: space / arrows control the TV
            try? await Task.sleep(nanoseconds: 150_000_000)
            linkFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
            await tv.poll()
        }
        .onReceive(timer) { _ in
            // visible: refresh every 3 s; hidden: a light keep-alive query every 25 s
            let visible = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
            if visible || Date().timeIntervalSince(lastPoll) > 25 { lastPoll = Date(); Task { await tv.poll() } }
        }
    }

    var header: some View {
        HStack {
            Spacer().frame(width: 64)   // room for the traffic lights
            Spacer()
            Text(L("电视", "TV")).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            Spacer()
            Menu {
                Button(L("开机", "Turn On")) { tv.powerOn(.menu) }
                Button(L("关机…", "Turn Off…")) { confirmOff = true }
            } label: {
                Image(systemName: "power").font(.system(size: 13, weight: .bold))
                    .foregroundStyle(tv.online && tv.powerOn ? Color.tvAccent : .secondary)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden)
            .frame(width: 30, height: 30).raised(Circle())
            .help(L("开机 / 关机", "Power on / off"))
            .frame(width: 64, alignment: .trailing)
        }.frame(height: 30).padding(.bottom, 2)
    }

    var transport: some View {
        HStack(spacing: 0) {
            RoundButton(icon: "gobackward.30", size: 42, iconSize: 16) { tv.seek(-30, .click) }
                .disabled(!tv.isYouTube).help(L("回退 30 秒", "Back 30 s")).frame(maxWidth: .infinity)
            RoundButton(icon: "gobackward.5", size: 46, iconSize: 18) { tv.seek(-5, .click) }
                .disabled(!tv.isYouTube).help(L("回退 5 秒（⇧←）", "Back 5 s (⇧←)")).frame(maxWidth: .infinity)
            Button { tv.togglePlay(.click) } label: {
                Image(systemName: tv.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 26, weight: .bold))
                    .foregroundStyle(Color.white)
                    .offset(x: tv.playing ? 0 : 2)
                    .frame(width: 70, height: 70)
                    .background(Circle().fill(Color.tvAccent))
                    .shadow(color: Color.tvAccent.opacity(0.4), radius: 10, y: 4)
            }.buttonStyle(PressStyle()).disabled(!tv.online).help(L("播放 / 暂停（空格）", "Play / Pause (space)"))
            RoundButton(icon: "goforward.5", size: 46, iconSize: 18) { tv.seek(5, .click) }
                .disabled(!tv.isYouTube).help(L("快进 5 秒（⇧→）", "Forward 5 s (⇧→)")).frame(maxWidth: .infinity)
            RoundButton(icon: "goforward.30", size: 42, iconSize: 16) { tv.seek(30, .click) }
                .disabled(!tv.isYouTube).help(L("快进 30 秒", "Forward 30 s")).frame(maxWidth: .infinity)
        }
    }

    var linkField: some View {
        let empty = tv.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: 6) {
            Image(systemName: "link").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            TextField(L("粘贴 YouTube 链接（可一次粘多条）", "Paste YouTube links"), text: $tv.link)
                .textFieldStyle(.plain).font(.system(size: 13))
                .focused($linkFocused)
                .onSubmit { tv.playLink(.keyboard); linkFocused = false }
                .onExitCommand { linkFocused = false }
            linkAction("text.line.first.and.arrowtriangle.forward", L("插到下一个", "Play next"), prominent: false) {
                tv.addToQueue(next: true, .click)
            }
            linkAction("text.append", L("加到队列最后", "Add to end of queue"), prominent: false) { tv.addToQueue(next: false, .click) }
            linkAction("play.fill", L("立刻在电视上播（回车）", "Play on TV now (Return)"), prominent: true) { tv.playLink(.click) }
                .disabled(!tv.online || empty)
        }
        .padding(.leading, 16).padding(.trailing, 6)
        .frame(height: 42)
        .raised(Capsule())
    }

    func linkAction(_ icon: String, _ help: String, prominent: Bool, _ action: @escaping () -> Void) -> some View {
        Button { action(); linkFocused = false } label: {
            Image(systemName: icon).font(.system(size: 12, weight: .bold))
                .foregroundStyle(prominent ? Color.white : Color.primary.opacity(0.75))
                .frame(width: 30, height: 30)
                .background(Circle().fill(prominent ? Color.tvAccent : Color.primary.opacity(0.07)))
        }
        .buttonStyle(PressStyle())
        .disabled(tv.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .help(help)
    }
}

// MARK: - Queue panel

struct QueuePanel: View {
    @ObservedObject var tv: TV
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L("接下来", "Up Next")).font(.system(size: 14, weight: .semibold))
                if !tv.queue.isEmpty {
                    Text("\(tv.queue.count)").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.top, 13).padding(.bottom, 6)
            if tv.queue.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "list.bullet.rectangle").font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary)
                    Text(L("队列是空的", "Queue is empty")).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                    (zhUI
                        ? Text("在左下角粘贴链接，点 \(Image(systemName: "text.line.first.and.arrowtriangle.forward")) 插到下一个，或 \(Image(systemName: "text.append")) 加到最后。当前视频播完会自动接着播。")
                        : Text("Paste links at the bottom left, then \(Image(systemName: "text.line.first.and.arrowtriangle.forward")) play next or \(Image(systemName: "text.append")) add to the end. The next one starts when the current video ends."))
                        .font(.system(size: 11)).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                }
                .padding(.horizontal, 22)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(tv.queue) { item in
                        QueueRow(tv: tv, item: item)
                            .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6))
                            .listRowSeparator(.hidden)
                    }
                    .onMove { tv.moveQueue(from: $0, to: $1, .click, how: "drag") }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .raised(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

struct QueueRow: View {
    @ObservedObject var tv: TV
    let item: QueueItem
    @State var hover = false
    func rowButton(_ icon: String, _ help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 10, weight: .bold))
                .frame(width: 18, height: 18)
                .background(Circle().fill(Color.primary.opacity(0.06)))
        }
        .buttonStyle(PressStyle()).foregroundStyle(.secondary).help(help)
    }
    var body: some View {
        HStack(spacing: 9) {
            AsyncImage(url: URL(string: "https://i.ytimg.com/vi/\(item.video)/mqdefault.jpg")) { img in
                img.resizable().aspectRatio(contentMode: .fill)
            } placeholder: { Color.primary.opacity(0.08) }
            .frame(width: 68, height: 38)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title.isEmpty ? item.video : item.title)
                    .font(.system(size: 12, weight: .medium)).lineLimit(2)
                if !item.channel.isEmpty {
                    Text(item.channel).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            let i = tv.queue.firstIndex(of: item) ?? 0
            Grid(horizontalSpacing: 6, verticalSpacing: 5) {
                GridRow {
                    rowButton("chevron.up", L("上移", "Move Up")) { tv.moveItem(item, by: -1) }.disabled(i == 0)
                    rowButton("arrow.up.right.square", L("在浏览器里打开", "Open in Browser")) { tv.openOnYouTube(item.video, .click) }
                }
                GridRow {
                    rowButton("chevron.down", L("下移", "Move Down")) { tv.moveItem(item, by: 1) }.disabled(i == tv.queue.count - 1)
                    rowButton("xmark", L("移出队列（可撤销）", "Remove (undo in the toast)")) { tv.removeFromQueue(item, .click) }
                }
            }
            .opacity(hover ? 1 : 0.4)
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(hover ? 0.06 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { tv.playFromQueue(item, .click) }
        .help(L("点一下：马上在电视上播", "Click: play on TV now"))
        .contextMenu {
            Button(L("马上在电视上播", "Play on TV Now")) { tv.playFromQueue(item, .menu) }
            Button(L("在浏览器里打开", "Open in Browser")) { tv.openOnYouTube(item.video, .menu) }
            Button(L("移到最前", "Move to Top")) {
                if let i = tv.queue.firstIndex(of: item) { tv.moveQueue(from: IndexSet(integer: i), to: 0, .menu, how: "top") }
            }
            Button(L("上移", "Move Up")) { tv.moveItem(item, by: -1) }
            Button(L("下移", "Move Down")) { tv.moveItem(item, by: 1) }
            Divider()
            Button(L("移出队列", "Remove from Queue")) { tv.removeFromQueue(item, .menu) }
        }
    }
}

// MARK: - Keyboard shortcuts (not while typing in the link field)

struct KeyCatcher: NSViewRepresentable {
    let tv: TV
    func makeNSView(context: Context) -> NSView {
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if NSApp.keyWindow?.firstResponder is NSText { return e }           // typing a link
            if !e.modifierFlags.intersection([.command, .control, .option]).isEmpty { return e }
            if NSApp.keyWindow?.attachedSheet != nil { return e }               // power-off confirmation
            let shift = e.modifierFlags.contains(.shift)
            var action: (() -> Void)?
            switch e.keyCode {
            case 49: action = { tv.togglePlay(.keyboard) }                     // space
            case 123 where shift: action = { tv.seek(-5, .keyboard) }          // ⇧←
            case 124 where shift: action = { tv.seek(5, .keyboard) }           // ⇧→
            case 126: action = { tv.key("Up", "dpad_up", .keyboard) }
            case 125: action = { tv.key("Down", "dpad_down", .keyboard) }
            case 123: action = { tv.key("Left", "dpad_left", .keyboard) }
            case 124: action = { tv.key("Right", "dpad_right", .keyboard) }
            case 36, 76: action = { tv.key("Select", "ok", .keyboard) }         // return
            case 51: action = { tv.key("Back", "back", .keyboard) }             // ⌫
            case 24, 69: action = { tv.key("VolumeUp", "vol_up", .keyboard) }   // = + / keypad +
            case 27, 78: action = { tv.key("VolumeDown", "vol_down", .keyboard) } // - / keypad -
            case 8: action = { tv.toggleCC(.keyboard) }                         // C
            case 46: action = { tv.key("VolumeMute", "mute", .keyboard, note: L("已切换静音", "Mute toggled")) } // M
            default: break
            }
            guard let action else { return e }
            Task { @MainActor in action() }
            return nil
        }
        return NSView()
    }
    func updateNSView(_ v: NSView, context: Context) {}
    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var monitor: Any?; deinit { if let m = monitor { NSEvent.removeMonitor(m) } } }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    // Light by default (not following the system); View > Dark Mode switches.
    // For screenshots: `open -a "TV Remote" --args -TVAppearance dark`
    func applicationWillFinishLaunching(_ n: Notification) { applyAppearance() }
}

func applyAppearance() {
    let dark = UserDefaults.standard.string(forKey: "TVAppearance") == "dark"
    NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
}

extension AppDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

@main
struct TVRemoteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var tv = TV()
    @AppStorage("TVAppearance") private var appearance = "light"
    var body: some Scene {
        Window(L("电视", "TV"), id: "main") { ContentView(tv: tv) }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
            .commands {
                CommandGroup(after: .appInfo) {
                    Button(L("打开使用记录文件夹", "Open Usage Log Folder")) {
                        try? FileManager.default.createDirectory(at: usageDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(usageDir)
                    }
                    Button(L("复制浏览器扩展密钥", "Copy Browser Extension Key")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(LocalServer.token, forType: .string)
                        tv.showToast(L("已复制密钥：粘贴到 Chrome 扩展的设置页", "Key copied: paste it into the Chrome extension's options"))
                    }
                }
                CommandGroup(after: .toolbar) {
                    Picker(L("界面语言", "Language"), selection: Binding(
                        get: { UserDefaults.standard.string(forKey: "UILanguage") ?? "auto" },
                        set: { UserDefaults.standard.set($0, forKey: "UILanguage")
                               tv.showToast(L("重开 app 后生效", "Reopen the app to apply")) })) {
                        Text(L("跟随系统", "System")).tag("auto")
                        Text("中文").tag("zh")
                        Text("English").tag("en")
                    }
                    Toggle(L("深色模式", "Dark Mode"), isOn: Binding(get: { appearance == "dark" },
                                                 set: { appearance = $0 ? "dark" : "light"; applyAppearance() }))
                }
                CommandMenu(L("电视", "TV")) {
                    Button(L("播放 / 暂停", "Play / Pause")) { tv.togglePlay(.menu) }
                    Button(L("静音 / 取消静音", "Mute / Unmute")) { tv.key("VolumeMute", "mute", .menu, note: L("已切换静音", "Mute toggled")) }
                    Button(L("打开 YouTube", "Open YouTube")) { tv.openYouTube(.menu) }
                    Button(L("字幕 开 / 关", "Captions On / Off")) { tv.toggleCC(.menu) }
                    Toggle(L("新视频默认关闭字幕", "Captions Off for New Videos"), isOn: Binding(
                        get: { TV.autoCaptionsOff }, set: { UserDefaults.standard.set($0, forKey: "AutoCaptionsOff") }))
                    Divider()
                    Button(L("开机", "Turn On")) { tv.powerOn(.menu) }
                }
            }
    }
}
