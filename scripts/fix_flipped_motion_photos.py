#!/usr/bin/env python3
"""
离线修复带镜像/翻转显示矩阵（det < 0）的 Google MicroVideo / 小米实况照片。

特点：
1. 绝不覆盖原文件：修复后的文件输出到独立目录（默认 <输入目录>/fixed_motion_photos/）。
2. 不预设方向、不误伤正常样本：解析内嵌 MP4 视频轨的 tkhd 3x3 显示矩阵，
   仅修复含镜像/翻转（det = a*d - b*c < 0）或非 90° 整数倍矩阵的视频；
   正常的 0°/90°/180°/270° 纯旋转样本自动跳过。
3. 静态照片零重编码：原字节保留静态 JPG、唯一 EXIF（拍摄时间/GPS/机型/0x8897）与 ICC，
   并精准更新 XMP 的 MicroVideoOffset 及其 APP1 段长度。
4. 保留原文件修改时间（mtime）与原音轨（-c:a copy）。

依赖：系统 PATH 中包含 ffmpeg（支持 --ffmpeg 指定路径）。
用法：
  # 仅扫描预览，不写任何文件
  python fix_flipped_motion_photos.py "D:\备份\照片备份\周末闲逛-长期更新" --dry-run

  # 修复并输出到默认子目录 fixed_motion_photos/
  python fix_flipped_motion_photos.py "D:\备份\照片备份\周末闲逛-长期更新"

  # 指定输出目录（同时可加 --copy-normal 把未受影响的正常文件也一并复制过去）
  python fix_flipped_motion_photos.py "D:\输入目录" --out-dir "D:\输出目录"
"""

import argparse
import math
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Optional, Tuple


XMP_PREFIX = b"http://ns.adobe.com/xap/1.0/\x00"
OFFSET_RE = re.compile(
    rb'((?:GCamera|Camera):MicroVideoOffset\s*(?:=\s*"|>))(\d+)("|</(?:GCamera|Camera):MicroVideoOffset>)'
)


def find_xmp_and_offset(jpeg_data: bytes) -> Optional[Tuple[int, int, int]]:
    """定位 JPEG 的 XMP APP1 段位置 (seg_start, seg_end, micro_video_offset)。"""
    if len(jpeg_data) < 4 or jpeg_data[0] != 0xFF or jpeg_data[1] != 0xD8:
        return None

    i = 2
    n = len(jpeg_data)
    while i + 3 < n and jpeg_data[i] == 0xFF:
        marker = jpeg_data[i + 1]
        if marker in (0xDA, 0xD9):
            break
        if marker == 0x01 or (0xD0 <= marker <= 0xD7):
            i += 2
            continue

        seg_len = (jpeg_data[i + 2] << 8) | jpeg_data[i + 3]
        seg_end = i + 2 + seg_len
        if seg_len < 2 or seg_end > n:
            break

        if marker == 0xE1:
            payload = jpeg_data[i + 4 : seg_end]
            if payload.startswith(XMP_PREFIX):
                m = OFFSET_RE.search(payload)
                if m:
                    return (i, seg_end, int(m.group(2)))
        i = seg_end

    return None


def parse_video_tkhd_matrix(mp4_data: bytes) -> Optional[Tuple[float, float, float, float, float, float]]:
    """解析 MP4 中视频轨（带非零宽高）的 tkhd 显示矩阵 (a, b, c, d, tx, ty)。"""
    pos = 0
    n = len(mp4_data)
    fallback = None

    while True:
        idx = mp4_data.find(b"tkhd", pos)
        if idx == -1 or idx < 4:
            break
        box_start = idx - 4
        box_size = struct.unpack(">I", mp4_data[box_start:idx])[0]
        if box_size < 84 or box_start + box_size > n:
            pos = idx + 4
            continue

        ver = mp4_data[idx + 4]
        mat_off = idx + 4 + (52 if ver == 1 else 40)
        wh_off = mat_off + 36
        if wh_off + 8 <= box_start + box_size:
            a, b, _u, c, d, _v, tx, ty, _w = struct.unpack(">9i", mp4_data[mat_off : mat_off + 36])
            width_fp, height_fp = struct.unpack(">2I", mp4_data[wh_off : wh_off + 8])
            mat = (a / 65536.0, b / 65536.0, c / 65536.0, d / 65536.0, tx / 65536.0, ty / 65536.0)
            if width_fp > 0 and height_fp > 0:
                return mat
            if fallback is None:
                fallback = mat
        pos = idx + 4

    return fallback


def needs_transform_baking(mat: Tuple[float, float, float, float, float, float]) -> Tuple[bool, str]:
    """判断是否需要烘焙显示矩阵：仅对 det < 0（镜像/翻转）或非 90° 整数倍矩阵返回 True。"""
    a, b, c, d, _tx, _ty = mat
    det = a * d - b * c
    if det < -0.01:
        return True, f"reflected/flipped matrix det={det:.2f} (a={a:.2f}, b={b:.2f}, c={c:.2f}, d={d:.2f})"

    eps = 0.02
    is_id = abs(a - 1) < eps and abs(b) < eps and abs(c) < eps and abs(d - 1) < eps
    is_90 = abs(a) < eps and abs(b - 1) < eps and abs(c + 1) < eps and abs(d) < eps
    is_180 = abs(a + 1) < eps and abs(b) < eps and abs(c) < eps and abs(d + 1) < eps
    is_270 = abs(a) < eps and abs(b + 1) < eps and abs(c - 1) < eps and abs(d) < eps
    if is_id or is_90 or is_180 or is_270:
        angle = round(math.degrees(math.atan2(b, a)))
        return False, f"standard pure rotation {angle} deg (det={det:.2f})"

    return True, f"non-orthogonal matrix det={det:.2f} (a={a:.2f}, b={b:.2f}, c={c:.2f}, d={d:.2f})"


def patch_xmp_offset(jpeg_head: bytes, seg_start: int, seg_end: int, new_offset: int) -> bytes:
    """精确替换 XMP 中的 MicroVideoOffset，并同步更新 APP1 段 2 字节大端长度。"""
    old_payload = jpeg_head[seg_start + 4 : seg_end]

    def _repl(match: re.Match) -> bytes:
        return match.group(1) + str(new_offset).encode("ascii") + match.group(3)

    new_payload, count = OFFSET_RE.subn(_repl, old_payload, count=1)
    if count != 1:
        raise RuntimeError("Failed to replace MicroVideoOffset in XMP segment")

    new_seg_len = len(new_payload) + 2
    if new_seg_len > 0xFFFF:
        raise RuntimeError("Updated XMP APP1 segment exceeds 64KB limit")

    header = bytes([0xFF, 0xE1, (new_seg_len >> 8) & 0xFF, new_seg_len & 0xFF])
    return jpeg_head[:seg_start] + header + new_payload + jpeg_head[seg_end:]


def bake_mp4_with_ffmpeg(mp4_bytes: bytes, ffmpeg_bin: str, crf: int) -> bytes:
    """用 ffmpeg 将 MP4 的 displaymatrix（含镜像/翻转）烘焙进 H.264 像素，输出单位矩阵 MP4。"""
    with tempfile.TemporaryDirectory(prefix="molive_fix_") as tmp:
        in_mp4 = Path(tmp) / "in.mp4"
        out_mp4 = Path(tmp) / "out.mp4"
        in_mp4.write_bytes(mp4_bytes)

        cmd = [
            ffmpeg_bin,
            "-y",
            "-v",
            "error",
            "-i",
            str(in_mp4),
            "-map",
            "0:v:0",
            "-map",
            "0:a?",
            "-c:v",
            "libx264",
            "-crf",
            str(crf),
            "-preset",
            "medium",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "copy",
            "-movflags",
            "+faststart",
            str(out_mp4),
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0 or not out_mp4.exists():
            raise RuntimeError(f"ffmpeg failed: {proc.stderr.strip()}")
        return out_mp4.read_bytes()


def process_file(
    src: Path,
    out_dir: Path,
    ffmpeg_bin: str,
    crf: int,
    dry_run: bool,
    copy_normal: bool,
) -> str:
    raw = src.read_bytes()
    found = find_xmp_and_offset(raw)
    if not found:
        return "NOT_MOTION"

    seg_start, seg_end, old_offset = found
    if old_offset <= 0 or old_offset >= len(raw):
        return "INVALID_OFFSET"

    jpg_head = raw[:-old_offset]
    mp4_bytes = raw[-old_offset:]

    mat = parse_video_tkhd_matrix(mp4_bytes)
    if mat is None:
        return "NO_TKHD"

    need_fix, reason = needs_transform_baking(mat)
    if not need_fix:
        print(f"[SKIP] {src.name}: {reason}")
        if copy_normal and not dry_run:
            dst = out_dir / src.name
            out_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, dst)
        return "SKIPPED"

    print(f"[FIX ] {src.name}: {reason}")
    if dry_run:
        return "WOULD_FIX"

    baked_mp4 = bake_mp4_with_ffmpeg(mp4_bytes, ffmpeg_bin=ffmpeg_bin, crf=crf)
    baked_mat = parse_video_tkhd_matrix(baked_mp4)
    if baked_mat is None or needs_transform_baking(baked_mat)[0]:
        raise RuntimeError(f"Baked MP4 still has non-standard matrix: {baked_mat}")

    patched_head = patch_xmp_offset(jpg_head, seg_start, seg_end, len(baked_mp4))
    out_dir.mkdir(parents=True, exist_ok=True)
    dst = out_dir / src.name
    if dst.resolve() == src.resolve():
        raise RuntimeError("Refusing to overwrite original file!")

    dst.write_bytes(patched_head + baked_mp4)
    st = src.stat()
    os.utime(dst, (st.st_atime, st.st_mtime))
    print(f"       -> {dst} (mp4 {len(mp4_bytes)} -> {len(baked_mp4)} bytes, tkhd={baked_mat[:4]})")
    return "FIXED"


def main() -> int:
    parser = argparse.ArgumentParser(
        description="离线修复带镜像/翻转矩阵的小米/Google MicroVideo 实况照片（绝不覆盖原文件）"
    )
    parser.add_argument("input", help="单个 JPG 文件或包含照片的目录")
    parser.add_argument("--out-dir", help="输出目录（默认：<输入目录>/fixed_motion_photos）")
    parser.add_argument("--ffmpeg", default="ffmpeg", help="ffmpeg 可执行文件路径（默认从 PATH 查找）")
    parser.add_argument("--crf", type=int, default=18, help="H.264 编码质量 CRF（默认 18，越小画质越高）")
    parser.add_argument("--dry-run", action="store_true", help="仅扫描报告，不写任何文件")
    parser.add_argument("--copy-normal", action="store_true", help="同时将无需修复的正常实况原样复制到输出目录")
    args = parser.parse_args()

    in_path = Path(args.input).resolve()
    if not in_path.exists():
        print(f"Error: path not found: {in_path}", file=sys.stderr)
        return 1

    if in_path.is_file():
        files = [in_path]
        base_dir = in_path.parent
    else:
        files = sorted(
            p for p in in_path.iterdir()
            if p.is_file() and p.suffix.lower() in (".jpg", ".jpeg")
        )
        base_dir = in_path

    out_dir = Path(args.out_dir).resolve() if args.out_dir else (base_dir / "fixed_motion_photos")
    if out_dir == base_dir:
        print("Error: --out-dir cannot be the same as input directory (refusing to overwrite originals).", file=sys.stderr)
        return 1

    if not args.dry_run and shutil.which(args.ffmpeg) is None and not Path(args.ffmpeg).is_file():
        print(f"Error: ffmpeg not found ({args.ffmpeg}). Please install ffmpeg or pass --ffmpeg.", file=sys.stderr)
        return 1

    counts = {"FIXED": 0, "WOULD_FIX": 0, "SKIPPED": 0, "NOT_MOTION": 0, "ERROR": 0}
    for f in files:
        try:
            res = process_file(
                f,
                out_dir=out_dir,
                ffmpeg_bin=args.ffmpeg,
                crf=args.crf,
                dry_run=args.dry_run,
                copy_normal=args.copy_normal,
            )
            counts[res] = counts.get(res, 0) + 1
        except Exception as exc:
            counts["ERROR"] += 1
            print(f"[ERR ] {f.name}: {exc}", file=sys.stderr)

    print(
        f"\nSummary: fixed={counts['FIXED']}, would_fix={counts['WOULD_FIX']}, "
        f"skipped_normal={counts['SKIPPED']}, non_motion={counts['NOT_MOTION']}, errors={counts['ERROR']}"
    )
    if not args.dry_run and counts["FIXED"] > 0:
        print(f"Output directory (originals untouched): {out_dir}")
    return 1 if counts["ERROR"] > 0 else 0


if __name__ == "__main__":
    raise SystemExit(main())
