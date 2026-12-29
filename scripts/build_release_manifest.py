#!/usr/bin/env python3
"""
Build or merge update-manifest.json and binary delta patches for GitHub Releases.

Supports:
  - macOS: bundles a bsdiff40 or gzdelta-v1 patch with the signed app resources
  - Windows: generates gzdelta-v1 (.gzdelta)
  - Merging macOS and Windows sections into an existing update-manifest.json
"""

from __future__ import annotations

import argparse
import copy
import datetime as dt
import hashlib
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile
from typing import Any, Dict, List

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, SCRIPT_DIR)
import gzdelta  # noqa: E402


def extract_single_member(zip_path: str, suffix: str, dest_dir: str) -> str:
    with zipfile.ZipFile(zip_path, "r") as zf:
        for name in zf.namelist():
            if name.endswith(suffix) and not name.endswith("/"):
                out = os.path.join(dest_dir, os.path.basename(name))
                with zf.open(name) as src, open(out, "wb") as dst:
                    shutil.copyfileobj(src, dst)
                return out
    raise FileNotFoundError(f"Could not find *{suffix} inside {zip_path}")


APP_ROOT = "AppleMusicLyricsTranslator.app/"
MAC_BIN = APP_ROOT + "Contents/MacOS/AppleMusicLyricsTranslator"
MAC_ICON = APP_ROOT + "Contents/Resources/AppIcon.icns"


def icon_hash(zf: zipfile.ZipFile) -> str:
    return hashlib.sha256(zf.read(MAC_ICON)).hexdigest() if MAC_ICON in zf.namelist() else ""


def write_bundle_delta(full_zip: str, output: str, patch: str, reuse_icon: bool) -> None:
    # Preserve the exact signed plist, resource seal, and other bundle files.
    # Omit only files the client can reconstruct verbatim and AppleDouble ._* sidecars.
    with zipfile.ZipFile(full_zip) as source, zipfile.ZipFile(output, "w") as delta:
        delta.write(patch, "binary.patch")
        for entry in source.infolist():
            name = entry.filename
            if (
                not name.startswith(APP_ROOT)
                or name == MAC_BIN
                or (reuse_icon and name == MAC_ICON)
                or os.path.basename(name).startswith("._")
            ):
                continue
            with source.open(entry) as src, delta.open(copy.copy(entry), "w") as dst:
                shutil.copyfileobj(src, dst)


def build_macos_section(
    tag: str,
    full_zip: str,
    out_dir: str,
    prev_zips: List[str],
    prefer_bsdiff: bool = True,
) -> Dict[str, Any]:
    version = tag.lstrip("v")
    with tempfile.TemporaryDirectory() as tmp:
        with zipfile.ZipFile(full_zip) as zf:
            new_bin = zf.extract(MAC_BIN, tmp)
            plist = plistlib.loads(zf.read(APP_ROOT + "Contents/Info.plist"))
            if APP_ROOT + "Contents/_CodeSignature/CodeResources" not in zf.namelist():
                raise ValueError("Missing _CodeSignature/CodeResources; sign the macOS app before packaging")
            icon_sha = icon_hash(zf)
        target_sha = gzdelta.sha256_file(new_bin)

        deltas: List[Dict[str, Any]] = []
        bsdiff_bin = shutil.which("bsdiff") if prefer_bsdiff else None

        for idx, prev_spec in enumerate(prev_zips):
            # Format: "v1.4.0=/path/to/prev.zip"
            if "=" not in prev_spec:
                raise ValueError(f"Expected prev spec 'vX.Y.Z=/path/to/zip', got: {prev_spec}")
            prev_tag, prev_zip = prev_spec.split("=", 1)
            prev_ver = prev_tag.lstrip("v")
            prev_dir = os.path.join(tmp, f"prev_{idx}")
            os.makedirs(prev_dir, exist_ok=True)
            with zipfile.ZipFile(prev_zip) as zf:
                old_bin = zf.extract(MAC_BIN, prev_dir)
                reuse_icon = bool(icon_sha) and icon_hash(zf) == icon_sha
            old_sha = gzdelta.sha256_file(old_bin)

            binary_patch = os.path.join(prev_dir, "binary.patch")
            if bsdiff_bin:
                subprocess.run([bsdiff_bin, old_bin, new_bin, binary_patch], check=True)
                fmt = "bundle-v1+bsdiff40"
            else:
                gzdelta.generate_delta(old_bin, new_bin, binary_patch)
                fmt = "bundle-v1+gzdelta-v1"

            asset_name = f"AppleMusicLyricsTranslator-macOS-{prev_tag}-to-{tag}.delta.zip"
            patch_path = os.path.join(out_dir, asset_name)
            write_bundle_delta(full_zip, patch_path, binary_patch, reuse_icon)
            patch_size = os.path.getsize(patch_path)
            full_size = os.path.getsize(full_zip)
            # Only publish delta if it actually saves bandwidth (< 85% of full zip)
            if patch_size < full_size * 0.85:
                deltas.append(
                    {
                        "fromVersion": prev_ver,
                        "fromSha256": old_sha,
                        "reuseIcon": reuse_icon,
                        "asset": asset_name,
                        "sha256": gzdelta.sha256_file(patch_path),
                        "size": patch_size,
                        "format": fmt,
                    }
                )
            else:
                os.remove(patch_path)

        section: Dict[str, Any] = {
            "targetSha256": target_sha,
            "iconSha256": icon_sha,
            "plistVersion": str(plist.get("CFBundleShortVersionString", version)),
            "plistBuild": str(plist.get("CFBundleVersion", "1")),
            "fullAsset": os.path.basename(full_zip),
            "fullSha256": gzdelta.sha256_file(full_zip),
            "fullSize": os.path.getsize(full_zip),
            "deltas": deltas,
        }
        return section


def build_windows_section(
    tag: str,
    full_zip: str,
    out_dir: str,
    prev_zips: List[str],
) -> Dict[str, Any]:
    with tempfile.TemporaryDirectory() as tmp:
        new_exe = extract_single_member(full_zip, "AppleMusicLyricsTranslator.exe", tmp)
        target_sha = gzdelta.sha256_file(new_exe)
        deltas: List[Dict[str, Any]] = []

        for idx, prev_spec in enumerate(prev_zips):
            if "=" not in prev_spec:
                raise ValueError(f"Expected prev spec 'vX.Y.Z=/path/to/zip', got: {prev_spec}")
            prev_tag, prev_zip = prev_spec.split("=", 1)
            prev_ver = prev_tag.lstrip("v")
            prev_dir = os.path.join(tmp, f"prev_win_{idx}")
            os.makedirs(prev_dir, exist_ok=True)
            old_exe = extract_single_member(prev_zip, "AppleMusicLyricsTranslator.exe", prev_dir)
            old_sha = gzdelta.sha256_file(old_exe)

            asset_name = f"AppleMusicLyricsTranslator-Windows-x64-{prev_tag}-to-{tag}.gzdelta"
            patch_path = os.path.join(out_dir, asset_name)
            gzdelta.generate_delta(old_exe, new_exe, patch_path)

            patch_size = os.path.getsize(patch_path)
            full_size = os.path.getsize(full_zip)
            if patch_size < full_size * 0.85:
                deltas.append(
                    {
                        "fromVersion": prev_ver,
                        "fromSha256": old_sha,
                        "asset": asset_name,
                        "sha256": gzdelta.sha256_file(patch_path),
                        "size": patch_size,
                        "format": "gzdelta-v1",
                    }
                )
            else:
                os.remove(patch_path)

        return {
            "targetSha256": target_sha,
            "fullAsset": os.path.basename(full_zip),
            "fullSha256": gzdelta.sha256_file(full_zip),
            "fullSize": os.path.getsize(full_zip),
            "deltas": deltas,
        }


def main() -> int:
    parser = argparse.ArgumentParser(description="Build/merge update-manifest.json and delta patches")
    parser.add_argument("--tag", required=True, help="Release tag, e.g. v1.5.0")
    parser.add_argument("--manifest", required=True, help="Output path for update-manifest.json")
    parser.add_argument("--out-dir", required=True, help="Directory to write generated delta patch files")
    parser.add_argument("--existing-manifest", default="", help="Optional existing update-manifest.json to merge into")
    parser.add_argument("--notes-file", default="", help="Optional markdown file for release notes")
    parser.add_argument("--macos-zip", default="", help="Path to new macOS full zip")
    parser.add_argument("--macos-prev", action="append", default=[], help="Previous macOS zip as vX.Y.Z=/path/to/zip")
    parser.add_argument("--windows-zip", default="", help="Path to new Windows full zip")
    parser.add_argument("--windows-prev", action="append", default=[], help="Previous Windows zip as vX.Y.Z=/path/to/zip")
    args = parser.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)
    os.makedirs(os.path.dirname(os.path.abspath(args.manifest)), exist_ok=True)

    manifest: Dict[str, Any] = {}
    if args.existing_manifest and os.path.isfile(args.existing_manifest):
        with open(args.existing_manifest, "r", encoding="utf-8") as f:
            manifest = json.load(f)

    manifest["version"] = args.tag.lstrip("v")
    manifest["tag"] = args.tag
    manifest["publishedAt"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if args.notes_file and os.path.isfile(args.notes_file):
        with open(args.notes_file, "r", encoding="utf-8") as f:
            manifest["notes"] = f.read().strip()
    elif "notes" not in manifest:
        manifest["notes"] = ""

    if args.macos_zip:
        manifest["macos"] = build_macos_section(args.tag, args.macos_zip, args.out_dir, args.macos_prev)
    if args.windows_zip:
        manifest["windows"] = build_windows_section(args.tag, args.windows_zip, args.out_dir, args.windows_prev)

    with open(args.manifest, "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
        f.write("\n")

    print(f"Wrote manifest: {args.manifest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
