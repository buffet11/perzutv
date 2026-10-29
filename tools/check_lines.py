"""线路体检：一次测出「能不能连 / 能不能搜 / 画质多少 / 速度够不够」。

为什么不是只看存活：
  10-28 踩过 —— 360资源的《生化危机》是 1920x1080，画质全场最高，
  但那个 CDN 单连接只有 0.51 Mbps，而这条流需要 3.73 Mbps，
  于是「画质最好的源」同时是「必然卡顿的源」。画质和速度是两个正交维度，
  只看其中一个都会得出错误结论。

本脚本对每个源依次测四层，缺任一层结论都不成立：
  1. API 存活      ac=list（最轻的接口）
  2. 搜索          ac=videolist&wd=<关键词>
  3. 画质          m3u8 master 的 RESOLUTION / BANDWIDTH
  4. 实测速度      真下第一个分片，和上面的 BANDWIDTH 对比

用法：
    python tools/check_lines.py                      # 默认关键词「流浪地球」
    python tools/check_lines.py --keyword 生化危机
    python tools/check_lines.py --workers 2 --timeout 25
    python tools/check_lines.py --json out.json      # 机器可读

⚠️ 并发别开大：这些站大多在 Cloudflare 后面，并发一高就是自己把自己压到限流，
   然后误报「源已挂」。默认 2，最多别超 4。
"""

from __future__ import annotations

import argparse
import json
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import asdict, dataclass, field

CTX = ssl.create_default_context()
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE

UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)

# 与 lib/modules/movie/builtin_movie_sources.dart 保持一致。
# is_hq 只是为了分组建表，真实归属以代码为准。
SOURCES: list[tuple[str, str, bool]] = [
    ("电影天堂", "http://caiji.dyttzyapi.com", False),
    ("金鹰资源", "https://jyzyapi.com", False),
    ("量子资源", "https://cj.lziapi.com", False),
    ("虎牙资源", "https://www.huyaapi.com", False),
    ("百度资源", "https://api.apibdzy.com", False),
    ("速播资源", "https://subocaiji.com", False),
    ("豪华资源", "https://hhzyapi.com", False),
    ("光速资源", "https://api.guangsuapi.com", True),
    ("最大资源", "https://api.zuidapi.com", True),
    ("非凡资源", "http://cj.ffzyapi.com", True),
    ("360资源", "https://360zy.com", True),
]

RES_RE = re.compile(r"RESOLUTION=(\d+)x(\d+)")
BW_RE = re.compile(r"BANDWIDTH=(\d+)")

# 单码率 playlist 不会声明码率，只能按分辨率估。系数取自实测：
#   1080x608（约 66 万像素）实测 0.80 Mbps、1920x1080（207 万像素）实测 3.73 Mbps
# 像素数不成正比，所以按高度分段比按面积线性换算更接近真实。
_HEIGHT_TO_BITRATE = (
    (2000, 12.0),
    (1000, 4.0),
    (700, 2.5),
    (550, 1.0),
    (0, 0.6),
)


def estimate_bitrate(height: int) -> float:
    for floor, mbps in _HEIGHT_TO_BITRATE:
        if height >= floor:
            return mbps
    return 0.6


def find_ffprobe() -> str | None:
    import shutil
    return shutil.which("ffprobe")


def ffprobe_size(url: str, timeout: int) -> tuple[int, int]:
    """用 ffprobe 拿单码率流的真实分辨率。拿不到就返回 (0, 0)。"""
    import subprocess
    exe = find_ffprobe()
    if not exe:
        return (0, 0)
    try:
        proc = subprocess.run(
            [exe, "-v", "error", "-user_agent", UA,
             "-select_streams", "v:0",
             "-show_entries", "stream=width,height",
             "-of", "csv=p=0", url],
            capture_output=True, timeout=timeout,
            text=True, encoding="utf-8", errors="replace",
        )
        for line in (proc.stdout or "").splitlines():
            parts = [p for p in line.strip().split(",") if p]
            if len(parts) >= 2 and parts[0].isdigit() and parts[1].isdigit():
                return int(parts[0]), int(parts[1])
    except Exception:
        pass
    return (0, 0)


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------

def http_get(url: str, timeout: int, max_bytes: int | None = None,
             referer: str | None = None) -> tuple[bytes, int]:
    headers = {"User-Agent": UA}
    if referer:
        headers["Referer"] = referer
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout, context=CTX) as resp:
        data = resp.read(max_bytes) if max_bytes else resp.read()
        return data, resp.status


def api_base(base: str) -> str:
    b = base.rstrip("/")
    return b if b.endswith("provide/vod") else b + "/api.php/provide/vod"


def api_call(base: str, params: dict, timeout: int) -> dict:
    url = f"{api_base(base)}/?{urllib.parse.urlencode(params)}"
    raw, _ = http_get(url, timeout)
    return json.loads(raw.decode("utf-8", "replace"))


def api_call_retry(base: str, params: dict, timeout: int,
                   attempts: int = 3, delay: float = 2.0) -> tuple[dict, int, int]:
    """带重试的 API 调用，返回 (data, 成功于第几次, 总耗时ms)。

    为什么必须重试：这些采集站的可用性**逐次抖动**，同一秒内一次超时、
    下一次 500ms 就回来了。单次失败就判「源已挂」会大量误报 ——
    实测同一个源连续三轮分别得到「连不上 / OK 1.3s / URLError」。
    """
    t0 = time.time()
    last: Exception | None = None
    for i in range(attempts):
        try:
            data = api_call(base, params, timeout)
            return data, i + 1, int((time.time() - t0) * 1000)
        except Exception as e:
            last = e
            if i < attempts - 1:
                time.sleep(delay)
    assert last is not None
    raise last


# ---------------------------------------------------------------------------
# m3u8
# ---------------------------------------------------------------------------

def m3u8_variants(text: str) -> list[tuple[str, int, str]]:
    """返回 [(url, bandwidth, resolution)]，只取 master 里的子 playlist。

    ⚠️ 必须先确认这是 **master**（含 #EXT-X-STREAM-INF）才能把非 # 行当变体。
    最初漏了这一步，结果普通 media playlist 的分片行（plist0.ts / index0.jpeg）
    被当成变体，下一步拿它当 playlist 去解析，拼出非法 URL 报 InvalidURL ——
    把「源好好的」误判成「源有问题」。
    """
    if "#EXT-X-STREAM-INF" not in text:
        return []
    out: list[tuple[str, int, str]] = []
    pending_bw, pending_res = 0, ""
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("#EXT-X-STREAM-INF"):
            bw = BW_RE.search(line)
            res = RES_RE.search(line)
            pending_bw = int(bw.group(1)) if bw else 0
            pending_res = f"{res.group(1)}x{res.group(2)}" if res else ""
        elif line and not line.startswith("#"):
            out.append((line, pending_bw, pending_res))
            pending_bw, pending_res = 0, ""
    return out


def pick_play_url(vod: dict) -> str | None:
    """从 vod_play_from / vod_play_url 里挑一条最可能是直链的。"""
    froms = str(vod.get("vod_play_from") or "").split("$$$")
    groups = str(vod.get("vod_play_url") or "").split("$$$")
    best, best_score = None, 0
    for i, group in enumerate(groups):
        line = (froms[i] if i < len(froms) else "").lower()
        for seg in group.split("#"):
            if "$" not in seg:
                continue
            url = seg.split("$", 1)[1]
            if not url.startswith("http"):
                continue
            score = 2 if (".m3u8" in url or "m3u8" in line) else 1
            if score > best_score:
                best, best_score = url, score
        if best_score == 2:
            break
    return best


def measure_speed(url: str, timeout: int, budget_s: float = 6.0) -> tuple[float, int]:
    """下载最多 budget_s 秒，返回 (Mbps, 已下载字节数)。"""
    parsed = urllib.parse.urlparse(url)
    # 一部分 CDN 校验 Referer，缺了直接 403；用自身站点根做 Referer 最稳。
    req = urllib.request.Request(url, headers={
        "User-Agent": UA,
        "Referer": f"{parsed.scheme}://{parsed.netloc}/",
    })
    start = time.time()
    got = 0
    # 刻意不吞异常：上层要能区分「403 防盗链」「404 文件没了」和「单纯很慢」，
    # 这三种的处理方式完全不同。
    with urllib.request.urlopen(req, timeout=timeout, context=CTX) as resp:
        while True:
            chunk = resp.read(65536)
            if not chunk:
                break
            got += len(chunk)
            if time.time() - start > budget_s:
                break
    elapsed = max(time.time() - start, 0.01)
    return got * 8 / elapsed / 1e6, got


# ---------------------------------------------------------------------------
# 单源探测
# ---------------------------------------------------------------------------

@dataclass
class Result:
    name: str
    is_hq: bool
    api_ok: bool = False
    api_ms: int = 0
    list_attempts: int = 0
    found: str = ""
    play_url: str = ""
    resolution: str = ""
    bitrate_mbps: float = 0.0
    bitrate_estimated: bool = False
    speed_mbps: float = 0.0
    verdict: str = ""
    note: str = ""
    stages: dict = field(default_factory=dict)


def probe(entry: tuple[str, str, bool], keyword: str, timeout: int) -> Result:
    name, base, is_hq = entry
    r = Result(name=name, is_hq=is_hq)

    # 1. 存活（带重试，单次超时不足以判死）
    try:
        data, attempt, ms = api_call_retry(base, {"ac": "list"}, timeout)
        r.api_ms = ms
        r.api_ok = bool(data.get("class") or data.get("list"))
        r.list_attempts = attempt
        r.stages["list"] = f"OK {ms}ms" + (f"（第{attempt}次）" if attempt > 1 else "")
    except Exception as e:
        r.stages["list"] = f"{type(e).__name__} 重试3次仍失败"
        r.verdict = "连不上"
        r.note = "连续 3 次都无响应，基本可判定该源当前不可用"
        return r

    # 2. 搜索（同样重试，这些站的搜索接口比 list 更容易抖）
    vod = None
    try:
        found, attempt, _ = api_call_retry(
            base, {"ac": "videolist", "wd": keyword}, timeout, attempts=2)
        items = found.get("list") or []
        if items:
            vod = next(
                (x for x in items
                 if str(x.get("vod_name", "")).strip() == keyword),
                items[0],
            )
            r.found = str(vod.get("vod_name") or "")
            r.stages["search"] = f"{len(items)} 条"
        else:
            r.stages["search"] = "0 条"
    except Exception as e:
        r.stages["search"] = type(e).__name__

    if vod is None:
        r.verdict = "搜不到"
        r.note = "API 活着但搜不到内容"
        return r

    # 3. 详情 + 拿 m3u8
    try:
        detail = api_call(base, {"ac": "videolist", "ids": vod["vod_id"]}, timeout)
        full = (detail.get("list") or [vod])[0]
        r.play_url = pick_play_url(full) or ""
        r.stages["detail"] = "OK" if r.play_url else "无直链"
    except Exception as e:
        r.stages["detail"] = type(e).__name__
        r.verdict = "详情失败"
        return r

    if not r.play_url:
        r.verdict = "只有网页线路"
        r.note = "走 WebStreamScraper 解析，本脚本测不到画质/速度"
        return r

    # 4. 画质
    sub_url = r.play_url
    try:
        raw, _ = http_get(r.play_url, timeout, max_bytes=80000)
        text = raw.decode("utf-8", "replace")
        variants = m3u8_variants(text)
        if variants:
            variants.sort(key=lambda v: (int(v[2].split("x")[1]) if v[2] else 0, v[1]),
                          reverse=True)
            best_url, best_bw, best_res = variants[0]
            # 必须用 urljoin：子 playlist 可能是绝对路径（/x/y.m3u8）、
            # 相对路径（y.m3u8）或完整 URL，字符串拼接只会对最后一种正确。
            sub_url = urllib.parse.urljoin(r.play_url, best_url)
            r.resolution = best_res or "(master 未标注)"
            if best_bw:
                r.bitrate_mbps = best_bw / 1e6
            r.stages["quality"] = f"{r.resolution} / {r.bitrate_mbps:.2f} Mbps"
        else:
            # 单码率 playlist：m3u8 里没有任何画质信息，只能让 ffprobe 实际探一下。
            # 这一步会真的去连流、读一小段，慢但准确；拿不到就诚实地说拿不到。
            w, h = ffprobe_size(r.play_url, timeout)
            if w and h:
                r.resolution = f"{w}x{h}"
                r.bitrate_mbps = estimate_bitrate(h)
                r.bitrate_estimated = True
                r.stages["quality"] = (
                    f"{r.resolution} / ~{r.bitrate_mbps:.1f} Mbps（按分辨率估算）"
                )
            else:
                r.resolution = ""
                r.stages["quality"] = "单码率且 ffprobe 未探到"
    except Exception as e:
        r.stages["quality"] = type(e).__name__

    # 5. 实测速度（下第一个分片）
    try:
        raw, _ = http_get(sub_url, timeout, max_bytes=60000)
        segs = [l.strip() for l in raw.decode("utf-8", "replace").splitlines()
                if l.strip() and not l.startswith("#")]
        if segs:
            seg_url = urllib.parse.urljoin(sub_url, segs[0])
            speed, got = measure_speed(seg_url, timeout)
            r.speed_mbps = speed
            r.stages["speed"] = f"{speed:.2f} Mbps ({got // 1024} KB)"
        else:
            r.stages["speed"] = "playlist 里没有分片"
    except Exception as e:
        # 把状态码带出来：403 是防盗链，404 是文件没了，两者处理方式不同
        code = getattr(e, "code", None)
        r.stages["speed"] = f"{type(e).__name__} {code}" if code else type(e).__name__

    # 6. 判定
    if r.bitrate_mbps > 0 and r.speed_mbps > 0:
        ratio = r.speed_mbps / r.bitrate_mbps
        if ratio >= 1.5:
            r.verdict = "流畅"
        elif ratio >= 1.0:
            r.verdict = "勉强"
            r.note = f"速度只有码率的 {ratio:.1f}x，网络波动就卡"
        else:
            r.verdict = "会卡"
            r.note = f"速度仅码率的 {ratio:.1f}x，必然周期性卡顿"
    elif r.speed_mbps > 0:
        r.verdict = "未知码率"
        r.note = f"实测 {r.speed_mbps:.2f} Mbps，但没有声明码率可对比"
    else:
        r.verdict = "测速失败"

    return r


# ---------------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------------

def print_table(results: list[Result]) -> None:
    results.sort(key=lambda r: (not r.api_ok, r.verdict != "流畅", r.name))
    print()
    print("=" * 100)
    print(f"{'源':<10}{'组':<5}{'状态':<12}{'画质':<16}{'声明码率':<11}"
          f"{'实测速度':<11}{'判定':<10}说明")
    print("-" * 100)
    for r in results:
        group = "高画质" if r.is_hq else "普通"
        res = r.resolution or "-"
        # 带 ~ 前缀的是按分辨率估算的码率，不是 m3u8 声明的真值
        br = (f"~{r.bitrate_mbps:.2f}" if r.bitrate_estimated
              else f"{r.bitrate_mbps:.2f}") if r.bitrate_mbps else "-"
        sp = f"{r.speed_mbps:.2f}" if r.speed_mbps else "-"
        print(f"{r.name:<10}{group:<5}{r.stages.get('list','-'):<12}"
              f"{res:<16}{br:<11}{sp:<11}{r.verdict:<10}{r.note}")
    print("=" * 100)

    bad = [r for r in results if r.verdict in ("连不上", "会卡")]
    slow = [r for r in results if r.verdict == "勉强"]
    good = [r for r in results if r.verdict == "流畅"]

    print()
    if good:
        print("✅ 可以放心用：" + "、".join(r.name for r in good))
    if slow:
        print("⚠️ 速度余量小（网络一抖就卡）：" + "、".join(r.name for r in slow))
    if bad:
        print("❌ 建议停用：" + "、".join(f"{r.name}（{r.verdict}）" for r in bad))

    # 「画质最好但速度最差」这种组合值得单独点出来
    with_res = [r for r in results if r.resolution and "x" in r.resolution]
    if len(with_res) >= 2:
        by_height = max(with_res, key=lambda r: int(r.resolution.split("x")[1]))
        fastest = max(with_res, key=lambda r: r.speed_mbps)
        if by_height.name != fastest.name:
            print()
            print(f"提示：画质最高的是 {by_height.name}（{by_height.resolution}），"
                  f"但速度最快的是 {fastest.name}（{fastest.speed_mbps:.2f} Mbps）。"
                  f"这两个维度是正交的，选片时按当时的网络情况权衡。")


def main() -> int:
    ap = argparse.ArgumentParser(description="内置采集源线路体检")
    ap.add_argument("--keyword", default="流浪地球", help="用来搜索的片名")
    ap.add_argument("--timeout", type=int, default=25, help="单请求超时（秒）")
    ap.add_argument("--workers", type=int, default=2, help="并发数（别超 4）")
    ap.add_argument("--only", default="", help="只测这些源，逗号分隔（如：金鹰资源,光速资源）")
    ap.add_argument("--json", dest="json_path", help="额外输出 JSON 到该路径")
    args = ap.parse_args()

    sources = SOURCES
    if args.only:
        wanted = {s.strip() for s in args.only.split(",") if s.strip()}
        unknown = wanted - {s[0] for s in SOURCES}
        if unknown:
            print(f"[警告] 不认识这些源名：{'、'.join(unknown)}")
        sources = [s for s in SOURCES if s[0] in wanted]
        if not sources:
            print("没有匹配到任何源")
            return 1

    print(f"体检 {len(sources)} 个内置源，样本片名：{args.keyword}")
    print(f"并发 {args.workers}，单请求超时 {args.timeout}s —— 请耐心等，"
          f"串行的慢是必要的（并发高了会自己把自己压到限流）")

    results: list[Result] = []
    t0 = time.time()
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        futures = {pool.submit(probe, s, args.keyword, args.timeout): s for s in sources}
        for fut in as_completed(futures):
            name = futures[fut][0]
            try:
                r = fut.result()
            except Exception as e:  # 兜底，单源异常不能拖垮整轮
                r = Result(name=name, is_hq=futures[fut][2],
                           verdict=f"异常 {type(e).__name__}")
            results.append(r)
            print(f"  [{len(results)}/{len(sources)}] {name:<10} "
                  f"{r.verdict or '…':<12} {r.resolution or ''}")

    print_table(results)
    print(f"\n耗时 {time.time() - t0:.0f} 秒")

    if args.json_path:
        with open(args.json_path, "w", encoding="utf-8") as fh:
            json.dump([asdict(r) for r in results], fh, ensure_ascii=False, indent=2)
        print(f"JSON 已写入 {args.json_path}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
