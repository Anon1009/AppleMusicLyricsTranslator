#!/usr/bin/env python3
"""
Zero-dependency binary delta generator & patcher (gzdelta-v1).
Uses FastCDC (Gear rolling hash) content-defined chunking so shifted sections
in large self-contained binaries (e.g. .NET 8 single-file executables) match
at >95% efficiency, compressed with standard gzip.

Wire format (inside gzip stream):
  - Magic:       8 bytes  b"GZDLTA01"
  - target_size: uint64 LE
  - Records:
      0x01 (COPY):    uint64 LE old_offset + uint32 LE length
      0x02 (LITERAL): uint32 LE length + <length raw bytes>
      0x00 (EOF):     end of stream
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import os
import struct
import sys
from typing import Dict, List, Tuple

MAGIC = b"GZDLTA01"
OP_EOF = 0
OP_COPY = 1
OP_LITERAL = 2

# Deterministic 256-entry 32-bit Gear table generated via SHA-256
def _build_gear_table() -> List[int]:
    table: List[int] = []
    for i in range(256):
        digest = hashlib.sha256(f"gzdelta-gear-{i}".encode("ascii")).digest()
        table.append(struct.unpack("<I", digest[:4])[0])
    return table

GEAR = _build_gear_table()

# Chunking parameters tuned for 2MB–150MB executables
MIN_CHUNK = 4 * 1024       # 4 KiB
AVG_CHUNK = 16 * 1024      # 16 KiB
MAX_CHUNK = 64 * 1024      # 64 KiB
MASK_SMALL = 0x00007FFF    # 15 bits (harder, used below AVG_CHUNK)
MASK_LARGE = 0x00001FFF    # 13 bits (easier, used above AVG_CHUNK)


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            buf = f.read(1024 * 1024)
            if not buf:
                break
            h.update(buf)
    return h.hexdigest()


def chunk_boundaries(data: memoryview) -> List[Tuple[int, int]]:
    """Split data into content-defined (offset, length) chunks using FastCDC."""
    n = len(data)
    if n == 0:
        return []
    gear = GEAR
    chunks: List[Tuple[int, int]] = []
    pos = 0
    while pos < n:
        remaining = n - pos
        if remaining <= MIN_CHUNK:
            chunks.append((pos, remaining))
            break
        max_end = pos + min(MAX_CHUNK, remaining)
        normal_end = pos + min(AVG_CHUNK, remaining)
        fp = 0
        i = pos + MIN_CHUNK
        cut = max_end
        while i < normal_end:
            fp = ((fp << 1) + gear[data[i]]) & 0xFFFFFFFF
            if (fp & MASK_SMALL) == 0:
                cut = i + 1
                break
            i += 1
        if cut == max_end:
            while i < max_end:
                fp = ((fp << 1) + gear[data[i]]) & 0xFFFFFFFF
                if (fp & MASK_LARGE) == 0:
                    cut = i + 1
                    break
                i += 1
        chunks.append((pos, cut - pos))
        pos = cut
    return chunks


def generate_delta(old_path: str, new_path: str, out_path: str, compresslevel: int = 6) -> Dict[str, object]:
    with open(old_path, "rb") as f:
        old_bytes = f.read()
    with open(new_path, "rb") as f:
        new_bytes = f.read()

    old_mv = memoryview(old_bytes)
    new_mv = memoryview(new_bytes)

    # Index old file chunks by SHA-256 digest -> (offset, length)
    old_index: Dict[bytes, Tuple[int, int]] = {}
    for off, length in chunk_boundaries(old_mv):
        digest = hashlib.sha256(old_mv[off : off + length]).digest()
        if digest not in old_index:
            old_index[digest] = (off, length)

    # Match new file chunks against old index and coalesce adjacent COPY / LITERAL ops
    ops: List[Tuple[int, int, int]] = []  # (op, offset_or_new_off, length)
    copied_bytes = 0
    literal_bytes = 0

    for new_off, length in chunk_boundaries(new_mv):
        digest = hashlib.sha256(new_mv[new_off : new_off + length]).digest()
        match = old_index.get(digest)
        if match is not None and match[1] == length:
            old_off = match[0]
            copied_bytes += length
            if ops and ops[-1][0] == OP_COPY and ops[-1][1] + ops[-1][2] == old_off and ops[-1][2] + length <= 0xFFFFFFFF:
                prev_op, prev_off, prev_len = ops[-1]
                ops[-1] = (prev_op, prev_off, prev_len + length)
            else:
                ops.append((OP_COPY, old_off, length))
        else:
            literal_bytes += length
            if ops and ops[-1][0] == OP_LITERAL and ops[-1][1] + ops[-1][2] == new_off and ops[-1][2] + length <= 4 * 1024 * 1024:
                prev_op, prev_off, prev_len = ops[-1]
                ops[-1] = (prev_op, prev_off, prev_len + length)
            else:
                ops.append((OP_LITERAL, new_off, length))

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with gzip.open(out_path, "wb", compresslevel=compresslevel) as gz:
        gz.write(MAGIC)
        gz.write(struct.pack("<Q", len(new_bytes)))
        for op, off, length in ops:
            if op == OP_COPY:
                gz.write(struct.pack("<BQI", OP_COPY, off, length))
            else:
                gz.write(struct.pack("<BI", OP_LITERAL, length))
                gz.write(new_mv[off : off + length])
        gz.write(struct.pack("<B", OP_EOF))

    delta_size = os.path.getsize(out_path)
    return {
        "old_size": len(old_bytes),
        "new_size": len(new_bytes),
        "delta_size": delta_size,
        "copied_bytes": copied_bytes,
        "literal_bytes": literal_bytes,
        "old_sha256": hashlib.sha256(old_bytes).hexdigest(),
        "new_sha256": hashlib.sha256(new_bytes).hexdigest(),
        "delta_sha256": sha256_file(out_path),
    }


def apply_delta(old_path: str, delta_path: str, out_path: str) -> str:
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(old_path, "rb") as old_f, gzip.open(delta_path, "rb") as gz, open(out_path, "wb") as out_f:
        magic = gz.read(len(MAGIC))
        if magic != MAGIC:
            raise ValueError(f"Invalid gzdelta magic: {magic!r}")
        size_raw = gz.read(8)
        if len(size_raw) != 8:
            raise ValueError("Truncated gzdelta header")
        expected_size = struct.unpack("<Q", size_raw)[0]

        h = hashlib.sha256()
        written = 0
        while True:
            op_raw = gz.read(1)
            if not op_raw:
                raise ValueError("Unexpected EOF in gzdelta stream")
            op = op_raw[0]
            if op == OP_EOF:
                break
            elif op == OP_COPY:
                meta = gz.read(12)
                if len(meta) != 12:
                    raise ValueError("Truncated COPY record")
                old_off, length = struct.unpack("<QI", meta)
                old_f.seek(old_off)
                remaining = length
                while remaining > 0:
                    chunk = old_f.read(min(remaining, 1024 * 1024))
                    if not chunk:
                        raise ValueError("COPY offset/length out of bounds")
                    out_f.write(chunk)
                    h.update(chunk)
                    written += len(chunk)
                    remaining -= len(chunk)
            elif op == OP_LITERAL:
                meta = gz.read(4)
                if len(meta) != 4:
                    raise ValueError("Truncated LITERAL record")
                (length,) = struct.unpack("<I", meta)
                remaining = length
                while remaining > 0:
                    chunk = gz.read(min(remaining, 1024 * 1024))
                    if not chunk:
                        raise ValueError("Truncated LITERAL payload")
                    out_f.write(chunk)
                    h.update(chunk)
                    written += len(chunk)
                    remaining -= len(chunk)
            else:
                raise ValueError(f"Unknown gzdelta opcode: {op}")

        if written != expected_size:
            raise ValueError(f"Output size mismatch: got {written}, expected {expected_size}")
        return h.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser(description="gzdelta-v1 binary delta generator & applier")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_diff = sub.add_parser("diff", help="Generate a .gzdelta patch")
    p_diff.add_argument("old_file")
    p_diff.add_argument("new_file")
    p_diff.add_argument("delta_file")
    p_diff.add_argument("--level", type=int, default=6)

    p_patch = sub.add_parser("patch", help="Apply a .gzdelta patch")
    p_patch.add_argument("old_file")
    p_patch.add_argument("delta_file")
    p_patch.add_argument("out_file")
    p_patch.add_argument("--expect-sha256", default="")

    args = parser.parse_args()
    if args.cmd == "diff":
        info = generate_delta(args.old_file, args.new_file, args.delta_file, compresslevel=args.level)
        ratio = (info["delta_size"] / info["new_size"] * 100.0) if info["new_size"] else 0.0
        print(
            f"Delta generated: {info['delta_size']} bytes ({ratio:.1f}% of {info['new_size']} bytes, "
            f"copied={info['copied_bytes']}, literal={info['literal_bytes']})"
        )
        print(f"OLD_SHA256={info['old_sha256']}")
        print(f"NEW_SHA256={info['new_sha256']}")
        print(f"DELTA_SHA256={info['delta_sha256']}")
        return 0
    elif args.cmd == "patch":
        got = apply_delta(args.old_file, args.delta_file, args.out_file)
        if args.expect_sha256 and got.lower() != args.expect_sha256.lower():
            os.remove(args.out_file)
            print(f"SHA-256 mismatch: got {got}, expected {args.expect_sha256}", file=sys.stderr)
            return 2
        print(f"Patched successfully: SHA256={got}")
        return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
