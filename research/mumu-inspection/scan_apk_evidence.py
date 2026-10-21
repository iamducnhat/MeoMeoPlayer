#!/usr/bin/env python3
"""Read-only APK string/ZIP observations. No target execution or patching."""
import hashlib
import json
import re
import struct
import zipfile
from pathlib import Path

BASE = Path(__file__).resolve().parent


def dex_strings(data):
    if not data.startswith(b"dex\n"):
        return
    count, offset = struct.unpack_from("<II", data, 56)
    if count > 2000000 or offset + count * 4 > len(data):
        raise ValueError("Invalid or unsupported DEX string table")
    for i in range(count):
        pos = struct.unpack_from("<I", data, offset + i * 4)[0]
        for _ in range(5):
            byte = data[pos]
            pos += 1
            if not byte & 128:
                break
        end = data.find(b"\0", pos)
        if end >= 0:
            yield pos, data[pos:end].decode("utf-8", errors="replace")


namespaces = {
    "play_integrity": "Lcom/google/android/play/core/integrity/",
    "safetynet": "Lcom/google/android/gms/safetynet/",
    "firebase_appcheck": "Lcom/google/firebase/appcheck/",
    "tencent_tss": "Lcom/tencent/tp/",
    "tencent_msdk": "Lcom/tencent/msdk/",
    "tencent_intl": "Lcom/intlgame/",
}
error = re.compile(rb"(?:access.{0,40}temporar.{0,50}restrict|temporar.{0,40}restrict)", re.I)
rows = []
for apk in sorted((BASE / "apk").glob("*.apk")):
    row = {"apk": apk.name, "sha256": hashlib.sha256(apk.read_bytes()).hexdigest(), "dex": [], "error_literal_hits": [], "coverage_members": 0, "limits": "Static strings only; dynamically downloaded, compressed or encrypted code/assets and server policy are not resolved."}
    with zipfile.ZipFile(apk) as z:
        for info in z.infolist():
            if info.is_dir() or info.file_size > 100000000:
                continue
            if info.filename.endswith((".png", ".webp", ".jpg", ".mp4", ".ogg", ".ttf", ".otf")):
                continue
            data = z.read(info)
            row["coverage_members"] += 1
            for match in error.finditer(data):
                row["error_literal_hits"].append({"member": info.filename, "offset": match.start(), "literal": match.group().decode("utf-8", errors="replace")})
                if len(row["error_literal_hits"]) >= 30:
                    break
            if info.filename.endswith(".dex"):
                observed = {key: [] for key in namespaces}
                sdk_markers = []
                for pos, value in dex_strings(data):
                    for key, prefix in namespaces.items():
                        if value.startswith(prefix) and len(observed[key]) < 12:
                            observed[key].append(value)
                    if re.search(r"^(?:L[^;]+(?:TssSDK|AntiCheat|AntiCheatExpert|AnoSDK|GCloud|Msdk|MSDK|Anort|AnoSdk)[^;]*;)$", value) and len(sdk_markers) < 30:
                        sdk_markers.append(value)
                row["dex"].append({"member": info.filename, "namespace_samples": observed, "sdk_class_markers": sdk_markers})
    rows.append(row)
(BASE / "lienquan-static-strings.json").write_text(json.dumps(rows, ensure_ascii=False, indent=2) + "\n")
for row in rows:
    print(json.dumps({"apk": row["apk"], "coverage_members": row["coverage_members"], "error_literal_hits": row["error_literal_hits"], "dex_namespace_presence": [{"member": d["member"], "present": {key: len(value) for key, value in d["namespace_samples"].items() if value}, "sdk_class_markers": d["sdk_class_markers"][:8]} for d in row["dex"]]}, ensure_ascii=False))
