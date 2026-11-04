#!/usr/bin/env python3
"""Prepare a pinned bare-metal fixture from a completed local QEMU source build."""
import argparse
import hashlib
import json
import shutil
import subprocess
from pathlib import Path


def digest(path):
    checksum = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            checksum.update(block)
    return checksum.hexdigest()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--build-provenance", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--with-disk", action="store_true",
                        help="Include a disposable raw base and verified qemu-img for disk bring-up")
    args = parser.parse_args()
    repo = Path(__file__).resolve().parent.parent
    provenance = json.loads(args.build_provenance.read_text())
    if provenance.get("schema") != "meomeoplayer.qemu-build-provenance.v1":
        parser.error("expected completed MeoMeoPlayer source-build provenance")
    engine_record = provenance["artifacts"]["qemu-system-aarch64"]
    engine_source = Path(engine_record["path"])
    if digest(engine_source) != engine_record["sha256"]:
        parser.error("built engine digest differs from recorded provenance")
    disk_tool_source = None
    if args.with_disk:
        disk_tool_record = provenance["artifacts"]["qemu-img"]
        disk_tool_source = Path(disk_tool_record["path"])
        if digest(disk_tool_source) != disk_tool_record["sha256"]:
            parser.error("built qemu-img digest differs from recorded provenance")
    output = args.output.expanduser().resolve()
    output.mkdir(parents=True, exist_ok=False)
    shutil.copy2(engine_source, output / "qemu-system-aarch64")
    shutil.copy2(args.build_provenance, output / "build-provenance.json")
    subprocess.run(["xcrun", "clang", "-target", "aarch64-none-elf", "-ffreestanding", "-c",
                    str(repo / "NativeRuntime/QEMUSmoke/guest_uart.S"), "-o", str(output / "guest.o")], check=True)
    subprocess.run(["/usr/bin/python3", str(repo / "Scripts/extract-elf-text.py"),
                    str(output / "guest.o"), str(output / "guest.bin")], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(output / "qemu-system-aarch64")], check=True)

    def artifact(name, executable=False):
        path = output / name
        return {"relativePath": name, "sha256": digest(path), "sizeBytes": path.stat().st_size,
                "executable": executable}

    manifest = {
        "schemaVersion": 1, "kind": "bareMetal", "maturity": "experimental",
        "engine": artifact("qemu-system-aarch64", True), "kernel": artifact("guest.bin"), "disks": [],
        "engineProvenance": {
            "sourceURL": "https://download.qemu.org/qemu-" + provenance["version"] + ".tar.xz",
            "revision": "qemu-" + provenance["version"] + ":sha256:" + provenance["source_sha256"],
            "build": {"builder": "MeoMeoPlayer local source build",
                      "toolchain": provenance["configure"]["compiler"]["cc_version"],
                      "buildID": engine_record["sha256"],
                      "builtAtISO8601": provenance["recorded_at_utc"],
                      "flags": ["aarch64-softmmu", "hvf", "headless"]}},
        "evidence": {"capabilities": [], "references": ["build-provenance.json"]}}
    if disk_tool_source is not None:
        shutil.copy2(disk_tool_source, output / "qemu-img")
        with (output / "base.raw").open("xb") as disk:
            disk.write(b"MeoMeoPlayer disposable disk fixture\n" * 64)
            disk.truncate(16 * 1024 * 1024)
        (output / "base.raw").chmod(0o400)
        manifest["diskTool"] = artifact("qemu-img", True)
        manifest["disks"] = [{"role": "userdata", "format": "raw", "artifact": artifact("base.raw")}]
    (output / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(output / "manifest.json")


if __name__ == "__main__":
    main()
