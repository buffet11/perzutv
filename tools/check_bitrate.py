"""算真实码率：下载若干分片，用「总字节 / 总时长」反推。

为什么要这一步：
  多码率 m3u8 会声明 BANDWIDTH，那是真值；但单码率 playlist 没有任何码率信息，
  只能按分辨率估。而「1080p 就一定是 4 Mbps」是错的 —— 采集站同一分辨率下
  码率可以差一倍，估算值会直接决定「流畅 / 会卡」的结论，估错就误判。

  m3u8 里每个分片都带 #EXTINF 时长，所以：
      真实码率 = 下载字节数 × 8 / 这些分片的时长之和
  加密流（AES-128）不影响字节数，照样能算。
"""

from __future__ import annotations

import argparse
import ssl
import sys
import time
import urllib.parse
import urllib.request
import re

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36")

EXTINF_RE = re.compile(r"#EXTINF:([\d.]+)")


def get(url: str, timeout: int, limit: int | None = None,
        referer: str | None = None) -> bytes:
    headers = {"User-Agent": UA}
    if referer:
        headers["Referer"] = referer
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout, context=CTX) as r:
        return r.read(limit) if limit else r.read()


def api(base: str, params: dict, timeout: int) -> dict:
    import json
    b = base.rstrip("/")
    if not b.endswith("provide/vod"):
        b += "/api.php/provide/vod"
    url = f"{b}/?{urllib.parse.urlencode(params)}"
    return json.loads(get(url, timeout).decode("utf-8", "replace"))


def pick_m3u8(vod: dict) -> str | None:
    froms = str(vod.get("vod_play_from") or "").split("$$$")
    groups = str(vod.get("vod_play_url") or "").split("$$$")
    best, score = None, 0
    for i, g in enumerate(groups):
        line = (froms[i] if i < len(froms) else "").lower()
        for seg in g.split("#"):
            if "$" not in seg:
                continue
            u = seg.split("$", 1)[1]
            if not u.startswith("http"):
                continue
            s = 2 if (".m3u8" in u or "m3u8" in line) else 1
            if s > score:
                best, score = u, s
        if score == 2:
            break
    return best


def measure(m3u8: str, timeout: int, n_segments: int = 5) -> dict:
    """下 n 个分片，返回真实码率与速度。"""
    text = get(m3u8, timeout, 200000).decode("utf-8", "replace")
    lines = text.splitlines()

    # 找子 playlist（如果是 master 就跳进去）
    if "#EXT-X-STREAM-INF" in text:
        variants = []
        for i, l in enumerate(lines):
            if l.startswith("#EXT-X-STREAM-INF"):
                for nxt in lines[i + 1:]:
                    if nxt.strip() and not nxt.startswith("#"):
                        variants.append(nxt.strip())
                        break
        if variants:
            sub = urllib.parse.urljoin(m3u8, variants[-1])
            text = get(sub, timeout, 200000).decode("utf-8", "replace")
            lines = text.splitlines()
            m3u8 = sub

    # 成对解析 EXTINF 与分片 URL
    pairs: list[tuple[float, str]] = []
    dur = None
    for l in lines:
        l = l.strip()
        m = EXTINF_RE.match(l)
        if m:
            dur = float(m.group(1))
        elif l and not l.startswith("#") and dur is not None:
            pairs.append((dur, urllib.parse.urljoin(m3u8, l)))
            dur = None

    if not pairs:
        return {"error": "playlist 里没有分片"}

    # 从中间取，避开片头（片头可能很短且不代表正片码率）
    start = min(len(pairs) // 3, max(0, len(pairs) - n_segments))
    sample = pairs[start:start + n_segments]

    total_bytes = 0
    total_time = 0.0
    t0 = time.time()
    for d, u in sample:
        parsed = urllib.parse.urlparse(u)
        data = get(u, timeout, referer=f"{parsed.scheme}://{parsed.netloc}/")
        total_bytes += len(data)
        total_time += d
    wall = time.time() - t0

    real_bitrate = total_bytes * 8 / total_time / 1e6 if total_time else 0
    speed = total_bytes * 8 / wall / 1e6 if wall else 0
    return {
        "segments": len(sample),
        "bytes": total_bytes,
        "media_secs": total_time,
        "wall_secs": wall,
        "real_bitrate": real_bitrate,
        "speed": speed,
        "ratio": speed / real_bitrate if real_bitrate else 0,
    }


# 只放主力源：这是"深挖"工具，用来算真实码率，不需要跑满全部 11 个。
# 需要全部源时用 check_lines.py。
TARGETS = [
    ("360资源", "https://360zy.com"),
    ("金鹰资源", "https://jyzyapi.com"),
    ("虎牙资源", "https://www.huyaapi.com"),
    ("电影天堂", "http://caiji.dyttzyapi.com"),
    ("量子资源", "https://cj.lziapi.com"),
    ("非凡资源", "http://cj.ffzyapi.com"),
]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--keyword", default="生化危机")
    ap.add_argument("--timeout", type=int, default=25)
    ap.add_argument("--segments", type=int, default=5)
    ap.add_argument("--rounds", type=int, default=1, help="轮数；速度波动大，>=2 更可信")
    ap.add_argument("--only", default="")
    args = ap.parse_args()

    targets = TARGETS
    if args.only:
        want = {s.strip() for s in args.only.split(",") if s.strip()}
        targets = [t for t in TARGETS if t[0] in want]

    print(f"真实码率实测｜样本片：{args.keyword}｜每源取 {args.segments} 个分片"
          f"｜{args.rounds} 轮\n")

    rows = []
    for name, base in targets:
        m3u8 = None
        bitrates: list[float] = []
        speeds: list[float] = []
        err = ""
        for rnd in range(args.rounds):
            try:
                if m3u8 is None:
                    found = api(base, {"ac": "videolist", "wd": args.keyword}, args.timeout)
                    items = found.get("list") or []
                    if not items:
                        err = "搜不到"
                        break
                    vod = next((x for x in items
                                if str(x.get("vod_name", "")).strip() == args.keyword),
                               items[0])
                    detail = api(base, {"ac": "videolist", "ids": vod["vod_id"]},
                                 args.timeout)
                    full = (detail.get("list") or [vod])[0]
                    m3u8 = pick_m3u8(full)
                    if not m3u8:
                        err = "无直链"
                        break
                r = measure(m3u8, args.timeout, args.segments)
                if "error" in r:
                    err = r["error"]
                    break
                bitrates.append(r["real_bitrate"])
                speeds.append(r["speed"])
            except Exception as e:
                err = type(e).__name__
                # 单轮失败不推翻之前成功的轮次
                continue

        if not speeds:
            rows.append((name, None, None, err or "失败"))
        else:
            # 码率取中位数（同一部片应该稳定），速度取最差（用户感受由最差决定）
            bitrates.sort()
            br = bitrates[len(bitrates) // 2]
            worst = min(speeds)
            best = max(speeds)
            rows.append((name, br, (worst, best), f"{len(speeds)}/{args.rounds} 轮成功"))

    print(f"{'源':<10}{'真实码率':<14}{'速度(最差~最好)':<22}{'最差比值':<10}判定")
    print("-" * 76)
    for name, br, sp, note in rows:
        if br is None:
            print(f"{name:<10}{'':14}{'':22}{'':10}{note}")
            continue
        worst, best = sp
        ratio = worst / br if br else 0
        verdict = ("流畅" if ratio >= 1.5
                   else "勉强" if ratio >= 1.0 else "负载不足")
        print(f"{name:<10}{br:>6.2f} Mbps  {worst:>5.2f} ~ {best:>5.2f} Mbps      "
              f"{ratio:>5.2f}x   {verdict}  （{note}）")

    print()
    print("码率取中位数；速度取**最差**那一轮 —— 卡顿由最差时刻决定，不由平均决定。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
