#!/usr/bin/env python3
"""TV Remote 使用记录报告：最常用按钮、时段分布、常见连续操作、失败最多的操作、布局建议。

用法：python3 usage_report.py [usage.jsonl] [--days N]
默认读 ~/Library/Application Support/TV Remote/usage.jsonl（app 每次操作追加一行，只存本机）。
"""
import json, os, sys
from collections import Counter, defaultdict
from datetime import datetime, timedelta, timezone

NAMES = {
    "play_pause": "播放/暂停", "vol_up": "音量 +", "vol_down": "音量 −", "mute": "静音",
    "seek_back_5": "回退 5 秒", "seek_back_30": "回退 30 秒", "seek_fwd_5": "快进 5 秒", "seek_fwd_30": "快进 30 秒",
    "speed_1x": "1x", "speed_1.5x": "1.5x", "speed_2x": "2x",
    "dpad_up": "方向 上", "dpad_down": "方向 下", "dpad_left": "方向 左", "dpad_right": "方向 右", "ok": "OK",
    "back": "返回", "home": "主页", "open_youtube": "打开 YouTube", "play_url": "播链接",
    "power_on": "开机", "power_off": "关机", "captions": "字幕",
    "queue_add": "加入队列", "queue_play_next": "播队列下一个", "queue_remove": "移出队列", "queue_play": "点播队列",
    "next": "下一个", "prev": "上一个",
}
VIA = {"click": "鼠标", "keyboard": "键盘", "menu": "菜单", "auto": "自动", "browser": "浏览器", "cli": "命令行"}
REPEAT_GAP = 2.5    # 秒：同一个键间隔小于它算「连按」
SEQ_GAP = 10        # 秒：两个不同操作间隔小于它算「连续操作」


def name(a): return NAMES.get(a, a)


def load(path, days):
    rows = []
    since = datetime.now(timezone.utc) - timedelta(days=days) if days else None
    with open(path) as f:
        for line in f:
            try:
                r = json.loads(line)
                r["dt"] = datetime.fromisoformat(r["t"])
            except (ValueError, KeyError):
                continue
            if since and r["dt"] < since: continue
            rows.append(r)
    rows.sort(key=lambda r: r["dt"])
    return rows


def bar(n, top, width=24):
    return "█" * max(1, round(width * n / top)) if n else ""


def main():
    args = sys.argv[1:]
    days = None
    if "--days" in args:
        i = args.index("--days"); days = int(args[i + 1]); del args[i:i + 2]
    path = args[0] if args else os.path.expanduser("~/Library/Application Support/TV Remote/usage.jsonl")
    if not os.path.exists(path):
        sys.exit(f"还没有使用记录：{path}")
    rows = load(path, days)
    if not rows:
        sys.exit("记录是空的")

    total = len(rows)
    first, last = rows[0]["dt"], rows[-1]["dt"]
    print(f"# TV Remote 使用报告\n\n共 {total} 次操作，{first:%Y-%m-%d %H:%M} – {last:%Y-%m-%d %H:%M}"
          + (f"（最近 {days} 天）" if days else ""))

    # 1. 排行
    cnt = Counter(r["action"] for r in rows)
    via = defaultdict(Counter)
    for r in rows: via[r["action"]][r.get("via", "?")] += 1
    top = cnt.most_common(1)[0][1]
    print("\n## 最常用的按钮\n")
    for a, n in cnt.most_common():
        how = "、".join(f"{VIA.get(k, k)} {v}" for k, v in via[a].most_common())
        print(f"{name(a):<10}{n:>5}  {n / total:5.1%}  {bar(n, top)}  （{how}）")

    # 下一个：放的是队列里的，还是 YouTube 自己的下一个
    src = Counter(r.get("source", "?") for r in rows if r["action"] == "next")
    if src:
        print("\n下一个：" + "、".join(f"{ {'queue': '队列', 'youtube': 'YouTube 推荐'}.get(k, k)} {v}" for k, v in src.most_common()))

    # 2. 时段
    print("\n## 时段分布\n")
    hours = Counter(r["dt"].hour for r in rows)
    htop = max(hours.values())
    for h in range(24):
        if hours[h]: print(f"{h:02d}:00  {hours[h]:>4}  {bar(hours[h], htop)}")
    wd = Counter("一二三四五六日"[r["dt"].weekday()] for r in rows)
    print("\n星期：" + "  ".join(f"周{d} {wd[d]}" for d in "一二三四五六日" if wd[d]))

    # 3. 连按 & 连续操作
    runs = defaultdict(list)          # action -> 每次连按的长度
    pairs = Counter()
    i = 0
    while i < len(rows):
        j = i
        while j + 1 < len(rows) and rows[j + 1]["action"] == rows[i]["action"] \
                and (rows[j + 1]["dt"] - rows[j]["dt"]).total_seconds() < REPEAT_GAP:
            j += 1
        runs[rows[i]["action"]].append(j - i + 1)
        if j + 1 < len(rows) and (rows[j + 1]["dt"] - rows[j]["dt"]).total_seconds() < SEQ_GAP:
            pairs[(rows[i]["action"], rows[j + 1]["action"])] += 1
        i = j + 1
    print("\n## 连按（同一个键 %.1f 秒内连着按）\n" % REPEAT_GAP)
    shown = False
    for a, ls in sorted(runs.items(), key=lambda kv: -sum(1 for x in kv[1] if x > 1)):
        multi = [x for x in ls if x > 1]
        if multi:
            shown = True
            print(f"{name(a):<10} 连按 {len(multi)} 回，平均一回 {sum(multi) / len(multi):.1f} 下，最多 {max(multi)} 下")
    if not shown: print("（没有）")
    print("\n## 常见的连续操作（%d 秒内先后按）\n" % SEQ_GAP)
    seq = [(k, n) for k, n in pairs.most_common() if k[0] != k[1] and n >= 2][:10]
    for (a, b), n in seq: print(f"{name(a)} → {name(b)}  {n} 次")
    if not seq: print("（还不够多）")

    # 4. 失败
    fails = Counter(r["action"] for r in rows if not r.get("ok", True))
    reasons = defaultdict(Counter)
    for r in rows:
        if not r.get("ok", True): reasons[r["action"]][r.get("error", "?")] += 1
    print("\n## 失败最多的操作\n")
    if not fails: print("（没有失败）")
    for a, n in fails.most_common(8):
        why = reasons[a].most_common(1)[0][0]
        print(f"{name(a):<10} 失败 {n}/{cnt[a]}  常见原因：{why}")
    ms = defaultdict(list)
    for r in rows:
        if r.get("ok", True) and "ms" in r: ms[r["action"]].append(r["ms"])
    slow = sorted(((sorted(v)[len(v) // 2], a) for a, v in ms.items() if v), reverse=True)[:5]
    if slow:
        print("\n最慢（中位耗时）：" + "，".join(f"{name(a)} {m} ms" for m, a in slow))

    # 5. 响应速度：从点下去到电视回应的耗时
    print("\n## 响应速度（点下去 → 电视回应）\n")
    groups = {"刚打开（app 开了不到 1 分钟的第一下）": [], "闲置 10 分钟以上后的第一下": [],
              "连续操作（距上一下不到 10 秒）": [], "其他": []}
    for r in rows:
        if not r.get("ok", True) or not r.get("ms") or r.get("via") == "auto": continue
        idle, up = r.get("idle_s"), r.get("up_s")
        if idle is None and up is not None and up < 60: g = "刚打开（app 开了不到 1 分钟的第一下）"
        elif idle is not None and idle >= 600: g = "闲置 10 分钟以上后的第一下"
        elif idle is not None and idle < 10: g = "连续操作（距上一下不到 10 秒）"
        else: g = "其他"
        groups[g].append(r["ms"])
    if not any(groups.values()): print("（还没有带耗时的记录）")
    for g, v in groups.items():
        if not v: continue
        v = sorted(v)
        p50, p90 = v[len(v) // 2], v[min(len(v) - 1, int(len(v) * 0.9))]
        fast = sum(1 for x in v if x <= 300) / len(v)
        print(f"{g}：{len(v)} 次，中位 {p50} ms，90% 在 {p90} ms 内，≤300 ms 的占 {fast:.0%}")
    print("（「播放」从暂停恢复后约 1 秒补发的 Back 不计入耗时；记录里 idle_s/up_s 字段从新版 app 开始才有。）")

    # 5b. 真实端到端延迟（点下去 → 电视自己报告状态变了），按走法和闲置时长分
    real = [r for r in rows if r.get("action") == "play_pause" and "tv_by" in r]
    print("\n## 播放/暂停的真实延迟（点下去 → 电视报告状态真的变了）\n")
    if not real: print("（还没有：新版 app 才开始记 tv_ms）")
    def bucket(r):
        i = r.get("idle_s")
        if i is None: return "刚打开"
        return "闲置 ≥60 分钟" if i >= 3600 else "闲置 30–60 分钟" if i >= 1800 else "闲置 10–30 分钟" if i >= 600 \
            else "闲置 1–10 分钟" if i >= 60 else "连续操作 <1 分钟"
    table = defaultdict(list)
    for r in real: table[(r.get("route", "?"), bucket(r))].append(r)
    for (route, b), rs in sorted(table.items()):
        ok = sorted(x["tv_ms"] for x in rs if isinstance(x.get("tv_ms"), int))
        to = sum(1 for x in rs if x.get("tv_by") == "timeout")
        if ok:
            print(f"{'Roku ECP' if route == 'ecp' else 'Lounge':9} {b:14} {len(rs):>3} 次  中位 {ok[len(ok)//2]} ms  最慢 {ok[-1]} ms"
                  + (f"  8 秒内没变 {to} 次" if to else ""))
        else:
            print(f"{route:9} {b:14} {len(rs):>3} 次  全部 8 秒内没看到变化")

    # 6. 布局建议
    print("\n## 布局建议\n")
    tips = []
    tops = [a for a, _ in cnt.most_common(3)]
    tips.append("最常用的三个是 " + "、".join(name(a) for a in tops) + "：它们应该是最大、离窗口中心最近的按钮，并且都有键盘快捷键。")
    for a in tops:
        kb = via[a]["keyboard"] / cnt[a]
        if kb < 0.2 and cnt[a] >= 10:
            tips.append(f"「{name(a)}」几乎都是鼠标点的（键盘 {kb:.0%}），按钮要大、放在鼠标常停的地方。")
    for a, ls in runs.items():
        multi = [x for x in ls if x > 1]
        if len(multi) >= 3 and sum(multi) / len(multi) >= 3:
            tips.append(f"「{name(a)}」常常一口气按 {sum(multi) / len(multi):.0f} 下：考虑「按住连发」或一次多走几步。")
    for (a, b), n in pairs.most_common(5):
        if n >= 3 and a != b:
            tips.append(f"「{name(a)} → {name(b)}」出现 {n} 次：把这两个按钮放相邻，或做一个合并按钮。")
    rare = [a for a in NAMES if a in cnt and cnt[a] / total < 0.01 and total >= 100]
    if rare:
        tips.append("很少用（<1%）：" + "、".join(name(a) for a in rare) + "，可以缩小或收进菜单。")
    unused = [name(a) for a in ("seek_back_30", "seek_fwd_30", "speed_1.5x", "home", "open_youtube") if a not in cnt]
    if unused and total >= 100:
        tips.append("一次都没用过：" + "、".join(unused) + "。")
    for a, n in fails.most_common(2):
        if n / cnt[a] > 0.1:
            tips.append(f"「{name(a)}」失败率 {n / cnt[a]:.0%}，先查原因再谈布局。")
    if total < 50:
        tips.append(f"现在只有 {total} 条记录，结论不稳；攒到几百条再看更准。")
    for t in tips: print("- " + t)


if __name__ == "__main__":
    main()
