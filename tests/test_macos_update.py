"""Run with python3 -B -m unittest discover -s tests -v. Uses only temporary app copies."""
import hashlib
import json
import os
import plistlib
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import build_release_manifest as release

APP = "AppleMusicLyricsTranslator.app"
BIN = Path(release.MAC_BIN)
ICON = Path(release.MAC_ICON)
SCRIPT = ROOT / "scripts/update-macos.sh"
MAC = sys.platform == "darwin"


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def files(app):
    return {p.relative_to(app): sha(p) for p in app.rglob("*") if p.is_file()}


def make_release(root, n):
    app = root / str(n) / APP
    shutil.copytree(ROOT / APP, app)
    plist = app / "Contents/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    info.update(CFBundleShortVersionString=f"1.0.{n}", CFBundleVersion=str(n))
    plist.write_bytes(plistlib.dumps(info))
    (app / f"Contents/Resources/only-in-{n}.txt").write_text(str(n))
    if n == 3:
        (app.parent / ICON).write_bytes(b"changed icon")
    if MAC:
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
    else:
        # Simulate different embedded signatures for byte-level tests only.
        with (app.parent / BIN).open("ab") as f:
            f.write(bytes([n]))
    archive = root / f"full-{n}.zip"
    if MAC:
        subprocess.run(["ditto", "-c", "-k", "--keepParent", app, archive], check=True)
    else:
        with zipfile.ZipFile(archive, "w", zipfile.ZIP_DEFLATED) as z:
            for p in app.rglob("*"):
                z.write(p, p.relative_to(app.parent))
    return archive


def shell_python(index, *args):
    # Exercise the actual inline planner and gzdelta decoder, even without Bash.
    code = SCRIPT.read_text(encoding="utf8").split("<<'PY'\n")[index].split("\nPY\n")[0]
    return subprocess.check_output([sys.executable, "-c", code, *args], text=True)


class Updates(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.root = Path(tmp.name)
        cls.zips = {n: make_release(cls.root, n) for n in (1, 2, 3)}
        cls.manifest = cls.root / "update-manifest.json"
        if MAC:
            subprocess.run(["swiftc", "-parse-as-library", "-target", f"{os.uname().machine}-apple-macosx13.0",
                            ROOT / "src/Sources/AppleMusicLyricsTranslator/AppUpdater.swift",
                            ROOT / "tests/StageMacUpdate.swift", "-o", cls.root / "stage"], check=True)

    def build(self, n, bsdiff=False):
        section = release.build_macos_section(
            f"v1.0.{n}", str(self.zips[n]), str(self.root),
            [f"v1.0.{n-1}={self.zips[n-1]}"], prefer_bsdiff=bsdiff)
        self.assertEqual(len(section["deltas"]), 1)
        self.manifest.write_text(json.dumps({"version": f"1.0.{n}", "macos": section}))
        return section

    def mode(self, version, binary, icon):
        plan = shell_python(1, self.manifest, version, binary, icon)
        return dict(item.split("=", 1) for item in shlex.split(plan))["MODE"]

    def test_consecutive_updates(self):
        current = self.root / "1"
        for n in (2, 3):
            mac = self.build(n)
            delta = mac["deltas"][0]
            self.assertEqual(delta["fromSha256"], sha(current / BIN))
            self.assertEqual(self.mode(f"1.0.{n-1}", sha(current / BIN), sha(current / ICON)), "delta")
            self.assertEqual(delta["reuseIcon"], n == 2)
            patch = self.root / delta["asset"]
            self.assertEqual(sha(patch), delta["sha256"])
            out = self.root / f"stage-{n}"
            with zipfile.ZipFile(patch) as z:
                self.assertNotIn(release.MAC_BIN, z.namelist())
                self.assertEqual(release.MAC_ICON in z.namelist(), n == 3)
                z.extractall(out)
            if delta["reuseIcon"]:
                shutil.copyfile(current / ICON, out / ICON)
            (out / BIN).parent.mkdir(parents=True, exist_ok=True)
            shell_python(2, current / BIN, out / "binary.patch", out / BIN)
            self.assertEqual(sha(out / BIN), mac["targetSha256"])
            self.assertEqual(files(out / APP), files(self.root / str(n) / APP))
            current = out

    def test_planner_fallbacks(self):
        mac = self.build(2)
        old = mac["deltas"][0]["fromSha256"]
        self.assertEqual(self.mode("1.0.1", "resigned", mac["iconSha256"]), "full")
        self.assertEqual(self.mode("1.0.1", old, "changed"), "full")
        self.assertEqual(self.mode("1.0.2", "resigned", mac["iconSha256"]), "none")
        self.assertEqual(self.mode("1.0.3", "newer", mac["iconSha256"]), "none")
        self.assertEqual(self.mode("1.0.10", "newer", mac["iconSha256"]), "none")
        mac["deltas"][0]["format"] = "gzdelta-v1"
        self.manifest.write_text(json.dumps({"version": "1.0.2", "macos": mac}))
        self.assertEqual(self.mode("1.0.1", old, mac["iconSha256"]), "full")

    def test_reject_missing_resource_seal(self):
        unsigned = self.root / "unsigned.zip"
        with zipfile.ZipFile(self.zips[2]) as src, zipfile.ZipFile(unsigned, "w") as dst:
            for name in src.namelist():
                if not name.endswith("/_CodeSignature/CodeResources"):
                    dst.writestr(name, src.read(name))
        with self.assertRaisesRegex(ValueError, "CodeResources"):
            release.build_macos_section("v1.0.2", str(unsigned), str(self.root), [])

    def native_update(self, client, current, expected, target):
        with tempfile.TemporaryDirectory(dir=self.root) as temp:
            tmp = Path(temp)
            if client == "swift":
                command = [self.root / "stage", self.root, current, tmp]
            else:
                # No network, no launching or stopping any running app.
                shutil.copytree(current, tmp / APP)
                command = ["/bin/bash", "-c", r'''
                    curl() {
                      while [[ "$2" != "-o" ]]; do shift || return 1; done
                      echo "$1" >> "$LOG"
                      cp "$FIXTURES/$(basename "$1")" "$3"
                    }
                    pgrep() { return 1; }
                    pkill() { return 1; }
                    source "$0"
                ''', SCRIPT, "--app", tmp / APP, "--no-relaunch"]
            log = tmp / "downloads"
            result = subprocess.run(command, capture_output=True, text=True,
                                    env=dict(os.environ, FIXTURES=str(self.root), LOG=str(log)), timeout=60)
            self.assertEqual(result.returncode == 0, expected != "reject", result.stdout + result.stderr)
            if expected == "reject":
                if client == "shell":
                    self.assertEqual(files(tmp / APP), files(current))
                else:
                    self.assertFalse((tmp / APP).exists())
                return
            if client == "swift":
                self.assertEqual(result.stdout.strip(), expected)
            else:
                self.assertEqual("full-" in log.read_text(), expected == "full")
            self.assertEqual(files(tmp / APP), files(self.root / str(target) / APP))

    @unittest.skipUnless(MAC, "requires macOS codesign, ditto and Swift")
    def test_native_installers(self):
        for n in (2, 3):
            mac = self.build(n, bsdiff=n == 3 and Path("/usr/bin/bspatch").exists())
            for client in ("swift", "shell"):
                with self.subTest(n=n, client=client):
                    self.native_update(client, self.root / str(n-1) / APP, "delta", n)

        mac = self.build(2)
        delta = mac["deltas"][0]
        current = self.root / "1" / APP
        for kind, expected in (("delta", "full"), ("full", "reject")):
            # Keep the archive digest valid but invalidate the signed resources.
            src = self.root / (delta["asset"] if kind == "delta" else mac["fullAsset"])
            bad = self.root / f"bad-{kind}.zip"
            shutil.copyfile(src, bad)
            with zipfile.ZipFile(bad, "a") as z:
                z.writestr(APP + "/Contents/Resources/unsealed.txt", b"invalid")
            if kind == "delta":
                delta.update(asset=bad.name, sha256=sha(bad))
            else:
                mac.update(fullAsset=bad.name, fullSha256=sha(bad))
            self.manifest.write_text(json.dumps({"version": "1.0.2", "macos": mac}))
            for client in ("swift", "shell"):
                with self.subTest(kind=kind, client=client):
                    self.native_update(client, current, expected, 2)
