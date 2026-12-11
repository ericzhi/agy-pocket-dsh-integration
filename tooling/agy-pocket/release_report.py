#!/usr/bin/env python3
"""Fail closed for a Pocket delivery. No device, credentials or network needed."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import zipfile

PACKAGE = "dev.agy.pocket.dshnative.release"
ABI = "arm64-v8a"
LIB = f"lib/{ABI}/"
AGY = LIB + "libagy.so"
FLUTTER = {LIB + "libflutter.so", LIB + "libapp.so"}
AGY_HASH = "4bfd1e1017938a86b0a8514694887b51a3403be0380d51e2896990ff47c7c3b5"
DEBUG = re.compile(
    r"kernel_blob\.bin|vm_snapshot_data|isolate_snapshot_data|"
    r"khronos_validation|vulkan.?validation|gdbserver|lldb-server|"
    r"libflutter_debug|observatory|devtools", re.I
)
PERMISSIONS = {
    "android.permission.INTERNET",
    "android.permission.ACCESS_NETWORK_STATE",
    PACKAGE + ".DYNAMIC_RECEIVER_NOT_EXPORTED_PERMISSION",
}


def validate_archive(apk: Path) -> dict[str, int]:
    totals = dict(agy=0, flutter_engine_and_aot=0, other_native_runtime=0,
                  flutter_app_assets=0, android_resources_and_code=0,
                  zip_and_signature_overhead=0)
    with zipfile.ZipFile(apk) as z:
        names = z.namelist()
        if len(set(names)) != len(names):
            raise ValueError("Duplicate archive member")
        blocked = [n for n in names if DEBUG.search(n)]
        if blocked:
            raise ValueError("Development artifacts: " + ", ".join(blocked))
        if not FLUTTER.union({AGY}).issubset(names):
            raise ValueError("Missing release Flutter AOT or verified AGY")
        if any(n.startswith("lib/") and not n.startswith(LIB) for n in names):
            raise ValueError("Unexpected ABI")
        with z.open(AGY) as f:
            if hashlib.file_digest(f, "sha256").hexdigest() != AGY_HASH:
                raise ValueError("Bundled AGY digest is not approved")
        for entry in z.infolist():
            n = entry.filename
            key = ("agy" if n == AGY else
                   "flutter_engine_and_aot" if n in FLUTTER else
                   "other_native_runtime" if n.startswith(LIB) else
                   "flutter_app_assets" if n.startswith("assets/flutter_assets/") else
                   "android_resources_and_code")
            totals[key] += entry.compress_size
    totals["zip_and_signature_overhead"] = apk.stat().st_size - sum(totals.values())
    return totals


def cli(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("apk", type=Path)
    parser.add_argument("--build-tools", type=Path, required=True)
    parser.add_argument("--approved-signer-sha256", required=True)
    a = parser.parse_args(argv)
    apk = a.apk.resolve(strict=True)
    signer = a.approved_signer_sha256.lower()
    if not re.fullmatch(r"[0-9a-f]{64}", signer):
        parser.error("Expected an independently pinned release signer SHA-256")
    split = validate_archive(apk)
    def run(name, *args):
        return subprocess.check_output(
            [str(a.build_tools / name), *args, str(apk)], text=True
        )
    signed = run("apksigner", "verify", "--verbose", "--print-certs")
    signer_digests = re.findall(r"(?mi)^Signer #\d+ certificate SHA-256 digest: ([0-9a-f]{64})$", signed)
    if [s.lower() for s in signer_digests] != [signer] or re.search(r"CN=Android Debug", signed, re.I):
        raise ValueError("Not signed by the pinned release signer")
    badging = run("aapt2", "dump", "badging")
    meta = re.search(r"^package: name='([^']+)' versionCode='(\d+)' versionName='([^']+)'", badging, re.M)
    if not meta or meta[1] != PACKAGE or re.search(r"^application-debuggable", badging, re.M):
        raise ValueError("Unexpected package identity or debuggable manifest")
    declared = set(re.findall(r"^uses-permission[^:]*: name='([^']+)'", badging, re.M))
    if "android.permission.INTERNET" not in declared or declared - PERMISSIONS:
        raise ValueError("Unexpected manifest permissions")
    with apk.open("rb") as f:
        digest = hashlib.file_digest(f, "sha256").hexdigest()
    print(json.dumps({
        "package": meta[1], "version_code": int(meta[2]), "version_name": meta[3],
        "apk_bytes": apk.stat().st_size, "sha256": digest,
        "signer_sha256": signer, "compressed_bytes": split,
        "packaging_rationale": "ARM64 only; official local AGY required for ACP, Flutter AOT for DSH-style UI, other native libraries only when used; debug kernel and validation layers excluded."
    }, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    cli()
