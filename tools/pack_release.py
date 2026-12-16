#!/usr/bin/env python3
"""把 Windows 构建产物打成可直接发布的绿色版 zip。

用法：
    python tools/pack_release.py --version 0.2.0
    python tools/pack_release.py --version 0.2.0 --src <Release目录> --out <zip路径>

默认：
    源目录 = build/windows/x64/runner/Release
    输出   = ../交付物/release/Perzutv-v<version>-win64-绿色版.zip
            （perzutv/交付物，在仓库之外，不会被 git 追踪）
解压后是单个 Perzutv-v<version>-win64/ 顶层目录（不把一堆 dll 散在家目录）。
末尾打印 SHA256 和大小，方便填进 Release 说明。
"""
import argparse
import hashlib
import os
import sys
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--version', required=True, help='如 0.2.0')
    ap.add_argument('--src', default=str(ROOT / 'build/windows/x64/runner/Release'))
    ap.add_argument('--out', default='')
    ap.add_argument('--prefix', default='', help='zip 内顶层目录名，默认 Perzutv-v<version>-win64')
    ap.add_argument('--level', type=int, default=6)
    args = ap.parse_args()

    src = Path(args.src)
    if not (src / 'perzutv.exe').is_file():
        print(f'[ERR] 源目录里没有 perzutv.exe：{src}')
        return 1

    prefix = args.prefix or f'Perzutv-v{args.version}-win64'
    out = Path(args.out) if args.out else (ROOT.parent / '交付物' / 'release' / f'Perzutv-v{args.version}-win64-绿色版.zip')
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_suffix(out.suffix + '.tmp')
    if tmp.exists():
        tmp.unlink()

    files = []
    for dirpath, dirnames, filenames in os.walk(src):
        dirnames.sort()
        for name in sorted(filenames):
            full = Path(dirpath) / name
            rel = full.relative_to(src).as_posix()
            files.append((full, f'{prefix}/{rel}'))

    total = sum(f.stat().st_size for f, _ in files)
    print(f'[pack] {len(files)} 个文件，{total / 1024 / 1024:.1f} MB -> {out}', flush=True)

    t0 = time.time()
    written = 0
    with zipfile.ZipFile(tmp, 'w', zipfile.ZIP_DEFLATED, compresslevel=args.level) as zf:
        for i, (full, arc) in enumerate(files, 1):
            zf.write(full, arc)
            written += full.stat().st_size
            if i % 500 == 0 or i == len(files):
                print(f'  {i}/{len(files)}  {written / 1024 / 1024:.0f}/{total / 1024 / 1024:.0f} MB  {time.time() - t0:.0f}s', flush=True)

    tmp.replace(out)
    size = out.stat().st_size
    h = hashlib.sha256()
    with out.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            h.update(chunk)
    print(f'[ok] {out}')
    print(f'[ok] size={size} ({size / 1024 / 1024:.1f} MB)')
    print(f'[ok] sha256={h.hexdigest()}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
