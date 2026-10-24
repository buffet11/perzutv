"""检查 perzutv **当前内置**影视源的可用性。

设计要点（每一条都是踩过的坑）：

1. **先测最轻的 `?ac=list` 判存活，再测搜索判可用。**
   搜索接口 `?ac=videolist&wd=` 要查库，是最重的；`?ac=list` 只列分类，轻得多。
   2026-10-14 那次只用搜索接口测，11 个源里 5 个超时被误报「已挂」；
   换 list 接口一测，其中 4 个当场 HTTP 200 正常返回 —— 是**搜索接口被限流**，
   不是源死了。

2. **并发开大会自己把自己压到限流。**
   那次用 `--workers 8` 打 11 个源，5 个超时；同样的源串行/低并发就通。
   所以默认并发降到 4。

3. **单轮不下结论。**
   `builtin_movie_sources.dart` 的注释里记着「本机经代理访问采集站抖动严重，
   同一源不同轮次时通时断」。所以搜索接口默认测 2 轮，只在「每轮都失败」时才报死。

用法：
    python tools/check_sources.py
    python tools/check_sources.py --workers 3 --timeout 40
    python tools/check_sources.py --only 电影天堂,非凡资源
    python tools/check_sources.py --keyword 流浪地球
"""

import argparse
import json
import os
import ssl
import sys
import time
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

try:
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
except Exception:
    pass

ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE

UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)

# 与 lib/modules/movie/builtin_movie_sources.dart 保持同步。
# (key, 显示名, 接口根, 是否高画质源)
BUILTIN_SOURCES = [
    ("builtin_dytt", "电影天堂", "http://caiji.dyttzyapi.com", False),
    ("builtin_360", "360资源", "https://360zy.com", False),
    ("builtin_jinying", "金鹰资源", "https://jyzyapi.com", False),
    ("builtin_lzi", "量子资源", "https://cj.lziapi.com", False),
    ("builtin_huya", "虎牙资源", "https://www.huyaapi.com", False),
    ("builtin_baidu", "百度资源", "https://api.apibdzy.com", False),
    ("builtin_subo", "速播资源", "https://subocaiji.com", False),
    ("builtin_haohua", "豪华资源", "https://hhzyapi.com", False),
    ("builtin_hq_gs", "光速资源", "https://api.guangsuapi.com", True),
    ("builtin_hq_zuid", "最大资源", "https://api.zuidapi.com", True),
    ("builtin_hq_ffzy", "非凡资源", "http://cj.ffzyapi.com", True),
]


def rule(char="=", width=80):
    print(char * width)


def banner(text=""):
    print(text)


def build_api_base(base):
    base = base.rstrip("/")
    if base.endswith("provide/vod"):
        return base
    return base + "/api.php/provide/vod"


def _get_json(api_base, params, timeout):
    """返回 (成功, 条目数, 耗时, 说明)。"""
    url = f"{build_api_base(api_base)}/?{urllib.parse.urlencode(params)}"
    started = time.time()
    try:
        req = urllib.request.Request(url, headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=timeout, context=ctx) as resp:
            raw = resp.read(400000)
        elapsed = time.time() - started
        if resp.status != 200:
            return False, 0, elapsed, f"HTTP {resp.status}"
        data = json.loads(raw.decode("utf-8", "replace"))
        if data.get("code") != 1:
            return False, 0, elapsed, f"code={data.get('code')}"
        items = data.get("list") or data.get("class") or []
        if not items:
            return False, 0, elapsed, "code=1 但列表为空"
        return True, len(items), elapsed, "OK"
    except Exception as e:
        return False, 0, time.time() - started, type(e).__name__


def probe_alive(api_base, timeout):
    """最轻的存活判定：只看分类列表。"""
    return _get_json(api_base, {"ac": "list"}, timeout)


def probe_search(api_base, keyword, timeout):
    return _get_json(api_base, {"ac": "videolist", "wd": keyword, "pg": 1}, timeout)


def probe_source(entry, keyword, rounds, timeout, gap):
    key, name, api, is_hq = entry
    alive = probe_alive(api, timeout)
    searches = []
    for i in range(rounds):
        if i > 0:
            time.sleep(gap)
        searches.append(probe_search(api, keyword, timeout))
    return key, name, api, is_hq, alive, searches


def main():
    parser = argparse.ArgumentParser(description="检查 perzutv 内置影视源可用性")
    parser.add_argument("--keyword", default="斗罗大陆", help="搜索关键词（默认 斗罗大陆）")
    parser.add_argument("--rounds", type=int, default=2, help="搜索接口每源轮次（默认 2）")
    parser.add_argument("--timeout", type=float, default=20.0, help="单次请求超时秒（默认 20）")
    parser.add_argument("--gap", type=float, default=1.0, help="轮次间隔秒（默认 1）")
    parser.add_argument("--workers", type=int, default=4, help="并发线程（默认 4，别调太高）")
    parser.add_argument("--only", default="", help="只测逗号分隔的源名")
    parser.add_argument("--out", default="", help="报告输出路径")
    args = parser.parse_args()

    sources = list(BUILTIN_SOURCES)
    if args.only:
        wanted = {s.strip() for s in args.only.split(",") if s.strip()}
        sources = [s for s in sources if s[1] in wanted]
        if not sources:
            banner(f"[错误] --only 没匹配上任何源：{args.only}")
            return 2

    rule()
    banner(f"  perzutv 内置源健康检查 —— {len(sources)} 个源")
    banner(
        f"  关键词「{args.keyword}」  搜索 {args.rounds} 轮  "
        f"超时 {args.timeout:.0f}s  并发 {args.workers}"
    )
    banner("  判定顺序：先 list 接口判存活，再看搜索是否可用")
    rule()
    banner()

    started = time.time()
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        rows = list(
            pool.map(
                lambda s: probe_source(
                    s, args.keyword, args.rounds, args.timeout, args.gap
                ),
                sources,
            )
        )
    total_elapsed = time.time() - started

    banner(f"{'源名':<10} {'类型':<6} {'存活(list)':<18} {'搜索':<26} 判定")
    rule("-", 80)

    usable, alive_only, dead = [], [], []
    lines = []
    for key, name, api, is_hq, alive, searches in rows:
        ok_alive, n_alive, t_alive, note_alive = alive
        alive_cell = (
            f"✓ {n_alive}类/{t_alive:.1f}s" if ok_alive else f"✗ {note_alive[:10]}"
        )

        ok_count = sum(1 for r in searches if r[0])
        search_cell = " ".join(
            f"{r[1]}条/{r[2]:.1f}s" if r[0] else f"✗{r[3][:8]}" for r in searches
        )

        if ok_alive and ok_count == len(searches):
            verdict = "可用 ✓"
            usable.append(name)
        elif ok_alive and ok_count > 0:
            verdict = f"源活·搜索抖 {ok_count}/{len(searches)} ⚠️"
            alive_only.append(name)
        elif ok_alive:
            verdict = "源活·搜索不通 ⚠️"
            alive_only.append(name)
        elif ok_count > 0:
            verdict = "可用 ✓(list 异常)"
            usable.append(name)
        else:
            verdict = "疑似挂了 ✗"
            dead.append(name)

        kind = "高画质" if is_hq else "普通"
        line = f"{name:<10} {kind:<6} {alive_cell:<18} {search_cell:<26} {verdict}"
        banner(line)
        lines.append(
            f"{name}\t{kind}\t{key}\t{api}\t{alive_cell}\t{search_cell}\t{verdict}"
        )

    banner()
    rule()
    banner(f"  结论（{len(sources)} 个源，总耗时 {total_elapsed:.1f}s）")
    rule()
    banner(f"  可直接用：{len(usable)} 个" + (f" —— {'、'.join(usable)}" if usable else ""))
    if alive_only:
        banner(f"  源活着但搜索不畅：{len(alive_only)} 个 —— {'、'.join(alive_only)}")
        banner("     （接口能通说明源没死；搜索慢通常是限流或本机网络抖动。")
        banner("       多试几轮、换个时间再测，别急着停用。）")
    if dead:
        banner(f"  疑似挂了：{len(dead)} 个 —— {'、'.join(dead)}")
        banner("     （list 和搜索都拿不到东西，建议在「设置 → 影视源」里停用）")
    banner()
    if not dead and not alive_only:
        banner("  → 全部正常，可以放心用。")
    elif not dead:
        banner("  → 没有死源。搜索抖动不影响整体：搜索是逐源并行的，单源失败只少几条结果。")
    else:
        banner("  → 有源疑似不可用，但**不影响播放**：单源失败不会拖垮整体搜索。")
    banner()

    out_path = args.out or os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "内置源健康检查.txt"
    )
    try:
        with open(out_path, "w", encoding="utf-8") as fh:
            fh.write(f"perzutv 内置源健康检查  {time.strftime('%Y-%m-%d %H:%M:%S')}\n")
            fh.write(
                f"关键词={args.keyword}  搜索轮次={args.rounds}  超时={args.timeout}s\n"
            )
            fh.write("源名\t类型\tkey\t接口\t存活(list)\t搜索\t判定\n")
            fh.write("\n".join(lines) + "\n")
        banner(f"  报告已写入：{out_path}")
    except Exception as e:
        banner(f"  [警告] 报告写入失败：{e}")
    rule()
    return 0 if not dead else 1


if __name__ == "__main__":
    sys.exit(main())
