#!/usr/bin/env python3
"""多源质量比对：同一部片，哪条源最好。

解决的问题：搜索会同时命中好几个源的同名影片，但它们的**画质、码率、
实际速度、片长都不一样**，甚至有的源给的是被裁切/加过水印的版本。
靠猜是猜不出来的 —— 这个工具把可量化的部分全部量出来：

  · 分辨率      m3u8 master 的 RESOLUTION；单码率流用 ffprobe 实探
  · 声明码率    BANDWIDTH；单码率流按分辨率估
  · 实际片长    分片 EXTINF 累加（**版本差异就看这个**）
  · 实测速度    真下一个分片，算 Mbps
  · 余量        速度 / 码率。>=1.5 有余量，<1.0 必卡
  · 画面帧      在片长 25% / 60% / 85% 处各抽一帧，用于人工确认水印

水印这一步刻意不做自动判定：糊在图上的字（赌博站/网址/VPN 推广）
没有可靠的静态特征，与其用启发式瞎猜给出错结论，不如把帧抽出来让人看一眼。
脚本只负责把"该看哪几帧"摆到你面前。

用法：
    python tools/pick_source.py --keyword 生化危机
    python tools/pick_source.py --keyword 生化危机 --only 360资源,量子资源
    python tools/pick_source.py --keyword 生化危机 --at 0.3,0.7 --no-frames

注意：所有数字都是**此刻**的。采集站的速度波动很大（同一源实测过
0.51 Mbps 与 10.79 Mbps 两个极端），所以别把单次结果当成永久属性。
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.parse
from dataclasses import dataclass, field

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import check_lines as C  # noqa: E402

INF_RE = re.compile(r"#EXTINF:([\d.]+)")


# ---------------------------------------------------------------------------
# 数据
# ---------------------------------------------------------------------------

@dataclass
class SourceReport:
    name: str
    ok: bool = False
    note: str = ""

    title: str = ""
    year: str = ""
    remarks: str = ""

    # 候选相关度：'exact' 片名完全相同 / 'contains' 片名包含关键词 /
    # 'guess' 都不匹配、只好拿第一条（**这时很可能根本不是那部片**）
    relevance: str = "guess"
    candidates: int = 0

    resolution: str = ""
    height: int = 0
    bitrate: float = 0.0      # Mbps，声明值或按分辨率估
    bitrate_estimated: bool = False

    minutes: float = 0.0      # 分片 EXTINF 累加的真实片长
    segments: int = 0

    speed: float = 0.0        # Mbps，实测
    play_url: str = ""
    frames: list[tuple[int, str]] = field(default_factory=list)

    @property
    def margin(self) -> float:
        """速度 / 码率。0 表示缺数据。"""
        if self.bitrate <= 0 or self.speed <= 0:
            return 0.0
        return self.speed / self.bitrate

    @property
    def verdict(self) -> str:
        if not self.ok:
            return self.note or "不可用"
        m = self.margin
        if m <= 0:
            return "指标不全"
        if m >= 1.5:
            return "流畅"
        if m >= 1.0:
            return "勉强"
        return "会卡"


# ---------------------------------------------------------------------------
# 单源探测
# ---------------------------------------------------------------------------

def _fetch_text(url: str, timeout: int, max_bytes: int = 900_000) -> str:
    raw, _ = C.http_get(url, timeout, max_bytes)
    return raw.decode("utf-8", "replace")


def _pick_candidate(items: list[dict], keyword: str) -> tuple[dict, str]:
    """从搜索结果里挑出最可能是"那部片"的条目，并给出相关度。

    三档：
      exact    片名与关键词完全一致
      contains 片名包含关键词（"生化危机2""生化危机：恶化"这类衍生/续作）
      guess    没有一条对得上，只能取第一条 —— **很可能根本不是这部片**

    为什么必须返回相关度而不是默默取第一条：实测"豪华资源"搜《生化危机》
    返回的首条是另一部片（62 分钟、明亮住宅区画面），片名里连"生化危机"
    都没有。这种"搜到了但不相关"比"源挂了"隐蔽得多 —— 分辨率、速度、片长
    全都正常，只有看画面才发现不对。
    """
    kw = keyword.strip().lower()

    def name_of(x: dict) -> str:
        return str(x.get("vod_name") or "").strip()

    for item in items:
        if name_of(item).lower() == kw:
            return item, "exact"
    for item in items:
        if kw and kw in name_of(item).lower():
            return item, "contains"
    return items[0], "guess"


def probe_one(
    entry: tuple[str, str, bool],
    keyword: str,
    timeout: int,
    ratios: list[float],
    frame_dir: str,
    seq: int,
    want_frames: bool,
) -> SourceReport:
    name, base, _ = entry
    r = SourceReport(name=name)

    # ---------- 1. 搜索（带重试：这些站逐次抖动，一次超时不能算死） ----------
    try:
        found, _, _ = C.api_call_retry(
            base, {"ac": "videolist", "wd": keyword}, timeout, attempts=2)
    except Exception as e:
        r.note = f"搜索失败 {type(e).__name__}"
        return r

    items = found.get("list") or []
    if not items:
        r.note = "搜不到"
        return r

    r.candidates = len(items)

    # 挑候选：完全同名 > 名字包含关键词 > 第一条（并标记为"猜的"）
    vod, r.relevance = _pick_candidate(items, keyword)

    r.title = str(vod.get("vod_name") or "").strip()
    r.year = str(vod.get("vod_year") or "")
    r.remarks = str(vod.get("vod_remarks") or "")

    # ---------- 2. 详情 → 播放地址 ----------
    try:
        detail, _, _ = C.api_call_retry(
            base, {"ac": "videolist", "ids": vod["vod_id"]}, timeout, attempts=2)
    except Exception as e:
        r.note = f"详情失败 {type(e).__name__}"
        return r

    full = (detail.get("list") or [vod])[0]
    play = C.pick_play_url(full)
    if not play:
        r.note = "无直链"
        return r
    r.play_url = play

    # ---------- 3. master → 挑最高码率那一路 ----------
    try:
        master_text = _fetch_text(play, timeout)
    except Exception as e:
        r.note = f"playlist 失败 {type(e).__name__}"
        return r

    sub_url = play
    playlist_text = master_text

    variants = C.m3u8_variants(master_text)
    if variants:
        def vkey(v):
            res = v[2] or ""
            h = int(res.split("x")[1]) if "x" in res else 0
            return (h, v[1])

        variants.sort(key=vkey, reverse=True)
        best_url, best_bw, best_res = variants[0]
        sub_url = urllib.parse.urljoin(play, best_url)
        r.resolution = best_res or "(master 未标注)"
        r.height = int(best_res.split("x")[1]) if "x" in (best_res or "") else 0
        if best_bw:
            r.bitrate = best_bw / 1e6
        try:
            playlist_text = _fetch_text(sub_url, timeout)
        except Exception as e:
            r.note = f"子 playlist 失败 {type(e).__name__}"
            playlist_text = ""
    else:
        # 单码率流：只能 ffprobe 探
        w, h = C.ffprobe_size(sub_url, timeout)
        if h:
            r.height = h
            r.resolution = f"{w}x{h}"
            r.bitrate = C.estimate_bitrate(h)
            r.bitrate_estimated = True
        else:
            r.resolution = "(无多码率)"
            r.note = "分辨率未知"

    if not playlist_text:
        r.ok = True
        return r

    # ---------- 4. 真实片长（版本差异就看这个） ----------
    durs = [float(x) for x in INF_RE.findall(playlist_text)]
    r.segments = len(durs)
    r.minutes = sum(durs) / 60 if durs else 0.0

    if r.bitrate <= 0 and r.height:
        r.bitrate = C.estimate_bitrate(r.height)
        r.bitrate_estimated = True

    # ---------- 5. 实测速度（第一个分片，不追求精确，只求可比） ----------
    segs = [urllib.parse.urljoin(sub_url, l.strip())
            for l in playlist_text.splitlines()
            if l.strip() and not l.startswith("#")]
    if segs:
        try:
            r.speed, _ = C.measure_speed(segs[0], timeout)
        except Exception:
            pass

    r.ok = True

    # ---------- 6. 抽帧（水印只能人眼看） ----------
    if want_frames and r.minutes > 1 and ratios:
        r.frames = grab_frames(
            sub_url, r.minutes, ratios, frame_dir, seq, name, timeout)

    return r


def grab_frames(
    playlist_url: str,
    minutes: float,
    ratios: list[float],
    outdir: str,
    seq: int,
    name: str,
    timeout: int,
) -> list[tuple[int, str]]:
    """在片长的若干比例位置各抽一帧。

    文件名刻意用 ASCII（`03_1800s.png`）而不是源名：ffmpeg 作为子进程
    接收中文路径时，在 GBK 代码页下可能出现编码错乱，抽出来的文件找不到
    或文件名变乱码。序号 → 源名的对应关系由报告打印出来。
    """
    exe = shutil.which("ffmpeg")
    if not exe:
        probe = C.find_ffprobe()
        if probe:
            cand = os.path.join(os.path.dirname(probe), "ffmpeg.exe")
            if os.path.isfile(cand):
                exe = cand
    if not exe:
        return []

    out: list[tuple[int, str]] = []
    for ratio in ratios:
        at = int(minutes * 60 * ratio)
        path = os.path.join(outdir, f"{seq:02d}_{at}s.png")
        if os.path.exists(path):
            os.remove(path)

        # -ss 放在 -i 之前 = input seek，HLS 下会直接跳到对应分片，比解码快得多
        cmd = [
            exe, "-hide_banner", "-loglevel", "error", "-y",
            "-user_agent", C.UA,
            "-ss", str(at),
            "-i", playlist_url,
            "-frames:v", "1",
            "-vf", "scale=640:-2",
            path,
        ]
        try:
            subprocess.run(cmd, capture_output=True, timeout=120)
        except Exception:
            pass

        if os.path.isfile(path) and os.path.getsize(path) > 1024:
            out.append((at, path))
        else:
            # 有些 CDN 要求 Referer 才给分片，补一次
            host = urllib.parse.urlparse(playlist_url)
            cmd_referer = cmd[:]
            idx = cmd_referer.index("-user_agent") + 2
            cmd_referer[idx:idx] = [
                "-headers", f"Referer: {host.scheme}://{host.netloc}/\r\n"]
            try:
                subprocess.run(cmd_referer, capture_output=True, timeout=120)
            except Exception:
                pass
            if os.path.isfile(path) and os.path.getsize(path) > 1024:
                out.append((at, path))

    return out


# ---------------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------------

def print_report(results: list[SourceReport]) -> None:
    usable = [r for r in results if r.ok and r.margin > 0]
    usable.sort(key=lambda r: (r.height >= 1000, r.margin, r.height), reverse=True)

    print()
    print("=" * 108)
    print(f"{'源':<11}{'分辨率':<13}{'码率':<10}{'片长':<10}{'速度':<10}"
          f"{'余量':<8}{'判定':<8}{'帧':<4}")
    print("-" * 108)
    for r in results:
        if r.ok:
            # 名字带 ? = 搜索结果里没有片名匹配的条目，取的是第一条，
            # 很可能根本不是这部片 —— 这种源的其它指标再好都没意义
            label = f"{r.name}?" if r.relevance == "guess" else r.name
            br = f"{r.bitrate:.2f}" + ("*" if r.bitrate_estimated else "")
            dur = f"{r.minutes:.0f}分" if r.minutes else "-"
            sp = f"{r.speed:.2f}" if r.speed else "-"
            mg = f"{r.margin:.2f}x" if r.margin else "-"
            print(f"{label:<11}{r.resolution or '-':<13}{br:<10}{dur:<10}"
                  f"{sp:<10}{mg:<8}{r.verdict:<8}{len(r.frames)}")
        else:
            print(f"{r.name:<11}{'-':<13}{'-':<10}{'-':<10}{'-':<10}"
                  f"{'-':<8}{r.verdict:<8}-")
    print("=" * 108)
    print("码率带 * = 按分辨率估算（该源是单码率流，没有声明 BANDWIDTH）")
    print("余量 = 实测速度 / 码率。>=1.5x 有余量；1.0~1.5 网络一抖就卡；<1.0 必卡")

    # 相关度：这一项比画质重要 —— 搜错片的话，指标全是假的
    guessed = [r for r in results if r.ok and r.relevance == "guess"]
    if guessed:
        print()
        print("⚠️ 下面这些源的搜索结果里**没有一条片名包含关键词**，取的是第一条，"
              "很可能根本不是这部片：")
        for r in guessed:
            print(f"   {r.name}：返回《{r.title}》"
                  f"（{r.year or '年份未知'}，{r.minutes:.0f} 分）")
        print("   → 抽帧里画面内容对不上就是它。换更精确的片名、或去应用里手动确认。")

    # 版本差异：只在**确认是同一部片**的源之间比较片长。
    # 把"搜错片"的源算进来会得出荒唐结论 —— 实测出现过 62 分 vs 101 分，
    # 那根本不是删减差异，是两部不同的片。
    lens = [r.minutes for r in results
            if r.ok and r.minutes > 10 and r.relevance != "guess"]
    if len(lens) >= 2 and max(lens) - min(lens) >= 3:
        print()
        print(f"⚠️ 片长极差 {max(lens) - min(lens):.0f} 分钟"
              f"（{min(lens):.0f} ~ {max(lens):.0f} 分）—— **版本可能不同**。")
        print("   可能是删减差异，也可能是某条源把插播广告算进了时长。")
        print("   要区分只能看画面：抽帧里同一时间点的画面内容对不上 = 不同版本。")

    # 失败率过高时多半是自己把自己打到限流了，别据此判定源已死
    failed = [r for r in results if not r.ok]
    if len(results) >= 4 and len(failed) / len(results) >= 0.5:
        kinds = {}
        for r in failed:
            key = r.note.replace("搜索失败 ", "") or "未知"
            kinds[key] = kinds.get(key, 0) + 1
        detail = "、".join(f"{k}×{v}" for k, v in kinds.items())
        print()
        print(f"⚠️ {len(failed)}/{len(results)} 个源没跑通（{detail}）。")
        print("   如果这是刚连着跑了好几轮之后出现的，多半是**被采集站的 Cloudflare 限流了**")
        print("   （实测并发 3 就够触发）。隔几分钟单独复测那几条即可，别据此判定源已死。")

    confident = [r for r in usable if r.relevance != "guess"]
    if confident:
        top = confident[0]
        print()
        print(f"→ 技术指标最优：{top.name}"
              f"（{top.resolution}，余量 {top.margin:.2f}x）")
        if any(r.frames for r in usable):
            print("  ⚠️ 这只是「分辨率 + 速度」的最优。水印要自己看帧 —— "
                  "画面上有赌博站/网址/VPN 推广的那些，画质再好也别用。")
    elif usable:
        print()
        print("→ 没有可确认的源：所有跑通的源都搜到了别的片，先换个更精确的片名。")

    print()
    print("各源抽帧（按序号对应上面的源，按顺序排列）：")
    for i, r in enumerate(results, 1):
        if not r.frames:
            continue
        print(f"  [{i:02d}] {r.name}")
        for at, path in r.frames:
            print(f"       {at:>6}s  {path}")


def main() -> int:
    ap = argparse.ArgumentParser(
        description="多源质量比对：同一部片哪条源最好")
    ap.add_argument("--keyword", required=True, help="片名")
    ap.add_argument("--only", default="", help="只测这些源，逗号分隔")
    ap.add_argument("--timeout", type=int, default=20, help="单请求超时秒数")
    ap.add_argument("--at", default="0.25,0.6,0.85",
                    help="抽帧位置，按片长比例，逗号分隔")
    ap.add_argument("--no-frames", action="store_true", help="不抽帧，只测指标")
    ap.add_argument("--out", default="", help="抽帧输出目录（默认临时目录）")
    ap.add_argument("--json", dest="json_path", default="", help="另存 JSON")
    args = ap.parse_args()

    targets = C.SOURCES
    if args.only:
        want = {s.strip() for s in args.only.split(",") if s.strip()}
        targets = [t for t in C.SOURCES if t[0] in want]
    if not targets:
        print("没有匹配的源")
        return 1

    ratios = []
    if not args.no_frames:
        for piece in args.at.split(","):
            piece = piece.strip()
            if not piece:
                continue
            try:
                ratios.append(float(piece))
            except ValueError:
                print(f"忽略非法比例：{piece}")

    frame_dir = args.out or os.path.join(tempfile.gettempdir(), "pick_source_frames")
    os.makedirs(frame_dir, exist_ok=True)

    print(f"比对《{args.keyword}》—— {len(targets)} 个源")
    print(f"抽帧位置 {'/'.join(f'{r:.0%}' for r in ratios) if ratios else '不抽帧'}"
          f" → {frame_dir}")
    print("每个源要跑 4~5 个请求，慢源会拖时间，请耐心等\n")

    results: list[SourceReport] = []
    for i, entry in enumerate(targets, 1):
        t0 = time.time()
        r = probe_one(entry, args.keyword, args.timeout, ratios,
                      frame_dir, i, not args.no_frames)
        results.append(r)
        el = time.time() - t0
        tag = r.verdict if not r.ok else f"{r.resolution} {r.margin:.2f}x"
        print(f"  [{i}/{len(targets)}] {entry[0]:<10} {tag:<22} {el:.0f}s",
              flush=True)

    print_report(results)

    if args.json_path:
        with open(args.json_path, "w", encoding="utf-8") as fh:
            json.dump(
                [
                    {
                        "name": r.name, "ok": r.ok, "note": r.note,
                        "title": r.title, "year": r.year, "remarks": r.remarks,
                        "relevance": r.relevance, "candidates": r.candidates,
                        "resolution": r.resolution, "height": r.height,
                        "bitrate_mbps": round(r.bitrate, 3),
                        "bitrate_estimated": r.bitrate_estimated,
                        "minutes": round(r.minutes, 1), "segments": r.segments,
                        "speed_mbps": round(r.speed, 3),
                        "margin": round(r.margin, 2),
                        "verdict": r.verdict,
                        "frames": [{"at_s": a, "path": p} for a, p in r.frames],
                    }
                    for r in results
                ],
                fh, ensure_ascii=False, indent=2,
            )
        print(f"JSON 已写入 {args.json_path}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
