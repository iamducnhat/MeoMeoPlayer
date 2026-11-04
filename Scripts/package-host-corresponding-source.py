#!/usr/bin/env python3
"""Create a sanitized, source-only corresponding-source asset for the host engine.

The input is the already-audited host-source staging plus the four additional
dynamic-closure source archives produced for the headless GPU0046 host.  The
output intentionally contains source, patches, adapters, recipes, and notices
only.  It does not copy a host binary, guest image, Google package, ADB,
userdata, signing material, credentials, or raw machine-path provenance.

The eight archive records retain their upstream project, exact commit, origin,
and original archive hash.  The archive bytes in this asset are filtered
source archives: compiled artifact suffixes and credential-like test fixtures
are omitted and recorded in the generated manifest.  This makes the filtering
truthful instead of presenting a filtered archive as a byte-identical upstream
tarball.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tarfile
import tempfile
from typing import Any, Iterable


PRODUCT = "MeoMeoPlayer"
COMPILED_SUFFIXES = {
    ".a", ".apk", ".bin", ".dylib", ".dll", ".dtb", ".exe", ".img",
    ".jar", ".lib", ".lid", ".o", ".rom", ".so",
}
CREDENTIAL_SUFFIXES = {".crt", ".der", ".jks", ".key", ".keystore", ".p12", ".pem", ".pfx"}
FORBIDDEN_PATH_PARTS = {".git", ".repo", "__pycache__"}
FIRMWARE_BASENAMES = {
    "openbios-ppc",
    "openbios-sparc32",
    "openbios-sparc64",
    "palcode-clipper",
    "qemu_vga.ndrv",
    "skiboot.lid",
    "u-boot.e500",
}


def die(message: str) -> "NoReturn":
    raise SystemExit(f"error: {message}")


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    temporary.write_text(json.dumps(value, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)
    os.chmod(path, 0o600)


def run(command: list[str], *, cwd: Path | None = None, capture: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        cwd=cwd,
        check=True,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def zstd_path() -> str:
    for candidate in ("/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "zstd"):
        if candidate == "zstd" or Path(candidate).is_file():
            return candidate
    die("zstd is required")


def path_has_forbidden_part(path: str) -> bool:
    return any(part in FORBIDDEN_PATH_PARTS for part in PurePosixPath(path).parts)


def should_filter_archive_member(name: str) -> str | None:
    normalized = name.lstrip("./")
    if path_has_forbidden_part(normalized):
        return "repository or Python cache path"
    # The QEMU archive's COPYING.LIB is a license document, not a compiled
    # library.  Preserve license files even when their suffix resembles a
    # binary extension.
    if PurePosixPath(normalized).name.lower() in {"copying.lib", "license.lib"}:
        return None
    suffix = PurePosixPath(normalized).suffix.lower()
    if suffix in COMPILED_SUFFIXES:
        return f"compiled artifact suffix {suffix}"
    if suffix in CREDENTIAL_SUFFIXES:
        # These are test-fixture certificates/keys rather than source needed
        # to rebuild the host.  Keep source code directories named credentials.
        return f"credential-like fixture suffix {suffix}"
    lower = normalized.lower()
    if "/pc-bios/" in f"/{lower}" and PurePosixPath(lower).name in FIRMWARE_BASENAMES:
        return "compiled pc-bios firmware basename"
    if "/examples/" in lower and "/credentials/" in lower:
        return "credential example fixture"
    if PurePosixPath(normalized).name.lower() in {"localhost.key", "root.key", "private.key"}:
        return "credential example fixture"
    if normalized.startswith("/" ) or ".." in PurePosixPath(normalized).parts:
        return "unsafe archive path"
    return None


def copy_source_archive(source: Path, destination: Path) -> dict[str, Any]:
    """Copy a zstd tar archive while applying source-only filters."""
    if not source.is_file():
        die(f"source archive is missing: {source}")
    zstd = zstd_path()
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    kept = 0
    omitted: list[dict[str, str]] = []
    with tempfile.TemporaryDirectory(prefix="meomeo-source-archive-") as temporary:
        raw_path = Path(temporary) / "input.tar"
        filtered_path = Path(temporary) / "filtered.tar"
        with raw_path.open("wb") as raw:
            subprocess.run([zstd, "-dc", str(source)], check=True, stdout=raw)
        with raw_path.open("rb") as raw, filtered_path.open("wb") as filtered:
            with tarfile.open(fileobj=raw, mode="r:") as source_tar, tarfile.open(fileobj=filtered, mode="w:") as output_tar:
                for member in source_tar:
                    reason = should_filter_archive_member(member.name)
                    if reason:
                        omitted.append({"path": member.name, "reason": reason})
                        continue
                    if member.isfile():
                        extracted = source_tar.extractfile(member)
                        if extracted is None:
                            die(f"cannot read archive member: {member.name}")
                        output_tar.addfile(member, extracted)
                    else:
                        output_tar.addfile(member)
                    kept += 1
        subprocess.run([zstd, "-q", "-T0", "-19", "-f", "-o", str(destination), str(filtered_path)], check=True)
    os.chmod(destination, 0o600)
    return {
        "source_archive_sha256": sha256_file(source),
        "asset_archive_sha256": sha256_file(destination),
        "source_archive_bytes": source.stat().st_size,
        "asset_archive_bytes": destination.stat().st_size,
        "members_kept": kept,
        "members_omitted": omitted,
    }


def copy_tree_filtered(source: Path, destination: Path) -> list[str]:
    """Copy source-only tree material and reject unsafe files."""
    if not source.is_dir():
        die(f"source tree is missing: {source}")
    omitted: list[str] = []
    for root, directories, files in os.walk(source):
        root_path = Path(root)
        relative_root = root_path.relative_to(source)
        directories[:] = [name for name in directories if name not in FORBIDDEN_PATH_PARTS]
        for name in sorted(files):
            source_path = root_path / name
            relative = (relative_root / name).as_posix()
            reason = should_filter_archive_member(relative)
            if reason:
                omitted.append(f"{relative}: {reason}")
                continue
            destination_path = destination / relative_root / name
            destination_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            if source_path.is_symlink():
                die(f"symlink is not allowed in source-only tree: {source_path}")
            shutil.copy2(source_path, destination_path)
            os.chmod(destination_path, 0o600)
    return omitted


def file_inventory(root: Path) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    for path in sorted((p for p in root.rglob("*") if p.is_file()), key=lambda p: p.relative_to(root).as_posix()):
        entries.append({
            "path": path.relative_to(root).as_posix(),
            "bytes": path.stat().st_size,
            "sha256": sha256_file(path),
        })
    return entries


def license_paths_from_archive(path: Path) -> list[str]:
    zstd = zstd_path()
    output = subprocess.run([zstd, "-dc", str(path)], check=True, stdout=subprocess.PIPE).stdout
    result: list[str] = []
    with tarfile.open(fileobj=io.BytesIO(output), mode="r:") as archive:
        for member in archive:
            if not member.isfile():
                continue
            base = PurePosixPath(member.name).name.upper()
            if base.startswith(("LICENSE", "COPYING", "NOTICE", "MODULE_LICENSE", "PATENTS", "AUTHORS")):
                result.append(member.name)
    return result


def source_archive_specs(host_source: Path, host_build: Path) -> list[dict[str, Any]]:
    manifest_path = host_source / "MANIFEST.json"
    source_record_path = host_build / "provenance/engine-source-provenance.json"
    if not manifest_path.is_file() or not source_record_path.is_file():
        die("host-source MANIFEST.json or host-build source provenance is missing")
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    source_record = json.loads(source_record_path.read_text(encoding="utf-8"))
    specs: list[dict[str, Any]] = []
    for record in manifest.get("projects", []):
        specs.append({
            "project": record["project"],
            "origin": record.get("origin"),
            "commit": record["commit"],
            "source_archive": host_source / record["archive"],
            "original_archive_sha256": record["sha256"],
        })
    for record in source_record.get("dynamic_closure_source_archives", []):
        specs.append({
            "project": record["project"],
            "origin": record.get("origin"),
            "commit": record["commit"],
            "source_archive": host_build / "sources" / record["archive"],
            "original_archive_sha256": record["archive_sha256"],
        })
    if len(specs) != 8:
        die(f"expected exactly eight source archives, found {len(specs)}")
    projects = [record["project"] for record in specs]
    if len(set(projects)) != 8:
        die(f"source archive project set is not unique: {projects}")
    return specs


def write_recipe_files(root: Path) -> None:
    recipes = root / "recipes"
    recipes.mkdir(mode=0o700, parents=True, exist_ok=True)
    (recipes / "reproduce-host-source-8repos.sh").write_text(r"""#!/bin/sh
set -eu
BASE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:?usage: reproduce-host-source-8repos.sh OUTPUT_DIRECTORY}
[ ! -e "$OUT" ] || { echo "refusing to overwrite existing output: $OUT" >&2; exit 2; }
mkdir -p "$OUT"
command -v zstd >/dev/null 2>&1 || { echo 'zstd is required' >&2; exit 2; }
command -v patch >/dev/null 2>&1 || { echo 'patch is required' >&2; exit 2; }
for archive in "$BASE"/sources/*.tar.zst; do
  zstd -dc "$archive" | tar -xf - -C "$OUT"
done
patch -p1 -d "$OUT/external/qemu" < "$BASE/overlays/worktree/external__qemu-worktree.diff"
patch -p1 -d "$OUT/hardware/google/gfxstream" < "$BASE/overlays/worktree/hardware__google__gfxstream-worktree.diff"
patch -p1 -d "$OUT/external/grpc" < "$BASE/overlays/worktree/external__grpc-worktree.diff"
if [ -s "$BASE/overlays/worktree/external__angle-worktree.diff" ]; then
  patch -p1 -d "$OUT/external/angle" < "$BASE/overlays/worktree/external__angle-worktree.diff"
fi
find "$BASE/overlays/untracked/gfxstream" -type f -print | while IFS= read -r file; do
  rel=${file#"$BASE/overlays/untracked/gfxstream/"}
  mkdir -p "$OUT/hardware/google/gfxstream/$(dirname "$rel")"
  cp "$file" "$OUT/hardware/google/gfxstream/$rel"
done
patch -p1 -d "$OUT" < "$BASE/overlays/gpu0045/gpu0045-context-lock-order.patch"
patch -p1 -d "$OUT/hardware/google/gfxstream" < "$BASE/overlays/gpu0046/new0046-empty-invalidation.patch"
check_sha() {
  expected=$1
  file=$2
  actual=$(shasum -a 256 "$file" | awk '{print $1}')
  [ "$actual" = "$expected" ] || { echo "hash mismatch: $file: $actual" >&2; exit 1; }
}
check_sha 5547641674a7406c8b147461c2a8bbbe0f29f10d84fa72011e2a2b75762552d4 "$OUT/hardware/google/gfxstream/host/gl/emulation_gl.h"
check_sha 91cc09e66bc026bd08c9343247d898e1e16f83f3c730bd1f64a4dd0c0bdbf9c5 "$OUT/hardware/google/gfxstream/host/gl/emulation_gl.cpp"
check_sha b51779fb6db6a7766cb962401eb4588d0de614e8150f46b5beb9d8588f184ed3 "$OUT/hardware/google/gfxstream/host/frame_buffer.cpp"
check_sha 8eb64f72fa36f3ee03593b8d2b22fb7020f5d05136cd92fc84c5fb5b7537614c "$OUT/hardware/google/gfxstream/host/gl/glestranslator/gles_v2/gles_v30_imp.cpp"
if find "$OUT" -type f \( -name '*.a' -o -name '*.lib' -o -name '*.jar' -o -name '*.o' -o -name '*.so' -o -name '*.dylib' -o -name '*.dll' -o -name '*.exe' -o -name '*.apk' -o -name '*.img' -o -name '*.bin' -o -name '*.dtb' -o -name '*.lid' -o -name '*.rom' -o -name '*.key' -o -name '*.crt' -o -name '*.pem' \) -print -quit | grep -q .; then
  echo 'compiled or credential-like artifact found in source-only reconstruction' >&2
  exit 1
fi
printf '%s\n' "reconstructed source tree: $OUT"
""", encoding="utf-8")
    (recipes / "rebuild-host-with-source-deps.sh").write_text(r"""#!/bin/sh
set -eu
BASE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC=${1:?usage: rebuild-host-with-source-deps.sh SOURCE_TREE BUILD_DIRECTORY}
BUILD=${2:?usage: rebuild-host-with-source-deps.sh SOURCE_TREE BUILD_DIRECTORY}
mkdir -p "$BUILD"
command -v meson >/dev/null 2>&1 || { echo 'meson is required for the GLib dependency recipe' >&2; exit 2; }
command -v ninja >/dev/null 2>&1 || { echo 'ninja is required for the GLib dependency recipe' >&2; exit 2; }

# The current GPU0046 artifact has a dynamic GLib dylib in its audited closure.
# These two builds are the reproducible dependency choices for a clean host
# rebuild; neither claim that the existing binary was rebuilt here.
meson setup "$BUILD/glib-shared" "$SRC/external/glib" \
  --buildtype=release --default-library=shared \
  -Dtests=false -Dinstalled_tests=false -Dintrospection=disabled \
  -Ddocumentation=false -Dman=false -Dgtk_doc=false
ninja -C "$BUILD/glib-shared"

# Use this variant only when the host link policy explicitly requires static
# GLib.  Preserve the exact ninja -v link line and all linkable objects used.
meson setup "$BUILD/glib-static" "$SRC/external/glib" \
  --buildtype=release --default-library=static \
  -Dtests=false -Dinstalled_tests=false -Dintrospection=disabled \
  -Ddocumentation=false -Dman=false -Dgtk_doc=false
ninja -C "$BUILD/glib-static"

# Configure the Android QEMU/gfxstream host build with the repository's own
# build system and the prepared source tree.  The exact host command is
# toolchain-specific and must be recorded in "$BUILD/qemu-build-command.txt".
# Do not silently substitute the existing curated host binary.
cat > "$BUILD/static-link-relink-requirements.txt" <<'EOF'
For a static GLib link, retain the exact .a files and/or relocatable .o files
used by the final QEMU link, plus the complete verbose linker command.  A
relinkable distribution must be able to replace GLib and relink the covered
executable without the original private build tree.  This source-only asset
contains no .a/.o files and makes no static-link claim for the existing host
artifact.  Prefer the shared GLib build above unless the final distribution
ships the corresponding relink inputs under the applicable LGPL terms.
EOF
printf '%s\n' "source dependencies prepared under $BUILD"
""", encoding="utf-8")
    (recipes / "curate-darwin-arm64-host.sh").write_text(r"""#!/bin/sh
set -eu

# Create a disposable Darwin/arm64 Host GPU curation.  This recipe never
# edits the input tree and refuses to overwrite an existing output.  It is a
# packaging aid, not a boot or license-closure claim: run the disposable
# boot/ADB/Metal smoke tests and close every remaining source obligation
# before shipping the resulting tree.
usage() {
  echo "usage: curate-darwin-arm64-host.sh INPUT_HOST_TREE OUTPUT_HOST_TREE [--remove-e2fs]" >&2
  exit 2
}
[ "$#" -ge 2 ] || usage
INPUT=$1
OUTPUT=$2
REMOVE_E2FS=0
if [ "$#" -gt 3 ]; then usage; fi
if [ "$#" -eq 3 ]; then
  [ "$3" = "--remove-e2fs" ] || usage
  REMOVE_E2FS=1
fi
[ -d "$INPUT" ] || { echo "input host tree is missing: $INPUT" >&2; exit 2; }
[ ! -e "$OUTPUT" ] || { echo "refusing to overwrite output: $OUTPUT" >&2; exit 2; }
case "$INPUT" in
  "$OUTPUT"|"$OUTPUT"/*) echo 'input and output must be different trees' >&2; exit 2 ;;
esac

mkdir -p "$OUTPUT"
cp -R "$INPUT"/. "$OUTPUT"/

removed_file=$(mktemp "${TMPDIR:-/tmp}/meomeo-curation.XXXXXX")
trap 'rm -f "$removed_file"' EXIT HUP INT TERM
remove_path() {
  path=$1
  if [ -e "$OUTPUT/$path" ] || [ -L "$OUTPUT/$path" ]; then
    printf '%s\n' "$path" >> "$removed_file"
    rm -rf "$OUTPUT/$path"
  fi
}

# The Android Darwin arm64 replacement script removes these x86/optional
# firmware files and keymaps.  Keep the source evidence in the corresponding
# source asset rather than shipping compiled firmware in this curation.
for path in \
  lib/pc-bios/efi-e1000.rom \
  lib/pc-bios/kvmvapic.bin \
  lib/pc-bios/multiboot.bin \
  lib/pc-bios/vgabios-stdvga.bin \
  lib/pc-bios/bios.bin \
  lib/pc-bios/vgabios-virtio.bin \
  lib/pc-bios/bios-256k.bin \
  lib/pc-bios/linuxboot_dma.bin \
  lib/pc-bios/linuxboot.bin \
  lib/pc-bios/efi-virtio.rom \
  lib/pc-bios/efi-e1000e.rom \
  lib/pc-bios/vgabios-cirrus.bin \
  lib/pc-bios/efi-eepro100.rom \
  lib/pc-bios/efi-ne2k_pci.rom \
  lib/pc-bios/efi-pcnet.rom \
  lib/pc-bios/efi-rtl8139.rom \
  lib/pc-bios/efi-vmxnet3.rom \
  lib/pc-bios/pxe-e1000.rom \
  lib/pc-bios/pxe-eepro100.rom \
  lib/pc-bios/pxe-ne2k_pci.rom \
  lib/pc-bios/pxe-pcnet.rom \
  lib/pc-bios/pxe-rtl8139.rom \
  lib/pc-bios/pxe-virtio.rom \
  lib/pc-bios/vgabios.bin \
  lib/pc-bios/vgabios-qxl.bin \
  lib/pc-bios/vgabios-vmware.bin \
  lib/pc-bios/ppc_rom.bin \
  lib/pc-bios/QEMU,cgthree.bin \
  lib/pc-bios/QEMU,tcx.bin \
  lib/pc-bios/s390-netboot.img \
  lib/pc-bios/hppa-firmware.img \
  lib/pc-bios/bamboo.dtb \
  lib/pc-bios/canyonlands.dtb \
  lib/pc-bios/petalogix-ml605.dtb \
  lib/pc-bios/petalogix-s3adsp1800.dtb \
  lib/pc-bios/openbios-ppc \
  lib/pc-bios/openbios-sparc32 \
  lib/pc-bios/openbios-sparc64 \
  lib/pc-bios/palcode-clipper \
  lib/pc-bios/qemu_vga.ndrv \
  lib/pc-bios/skiboot.lid \
  lib/pc-bios/u-boot.e500
do
  remove_path "$path"
done
remove_path lib/pc-bios/keymaps

# Host GPU uses ANGLE Metal plus gfxstream's Vulkan/MoltenVK path.  The
# Vulkan loader, MoltenVK ICD, and shader translator are required by the
# selected Host GPU startup path and must remain.  Remove only software,
# validation, and developer backends whose independent source closure is not
# part of this curated runtime.
remove_path lib64/vulkan/glslangValidator
remove_path lib64/vulkan/layers
remove_path lib64/vulkan/libLLVM.dylib
remove_path lib64/vulkan/libkosmickrisp_icd.json
remove_path lib64/vulkan/libvk_swiftshader.dylib
remove_path lib64/vulkan/libvulkan_kosmickrisp.dylib
remove_path lib64/vulkan/libvulkan_lvp.dylib
remove_path lib64/vulkan/libz3.4.15.dylib
remove_path lib64/vulkan/libzstd.1.dylib
remove_path lib64/vulkan/lvp_icd.json
remove_path lib64/vulkan/vk_swiftshader_icd.json
remove_path lib64/gles_swiftshader
remove_path lib64/gles_angle/libswiftshader_libEGL.dylib
remove_path lib64/gles_angle/libswiftshader_libGLESv2.dylib
remove_path lib64/gles_angle/libvk_swiftshader.dylib
remove_path lib64/libOpenglRender.dylib

if [ "$REMOVE_E2FS" -eq 1 ]; then
  for path in bin64/e2fsck bin64/fsck.ext4 bin64/mkfs.ext4 bin64/resize2fs bin64/tune2fs; do
    remove_path "$path"
  done
fi

manifest="$OUTPUT/provenance/darwin-arm64-curation-manifest.txt"
mkdir -p "$(dirname "$manifest")"
{
  echo 'schema=meomeoplayer.darwin-arm64-host-curation.v1'
  echo 'target=Darwin/arm64 Host GPU via gfxstream + ANGLE Metal'
  echo "input=$INPUT"
  echo "e2fs_removed=$REMOVE_E2FS"
  echo 'upstream_evidence=external/qemu/android/scripts/unix/darwin-aarch64-replace.sh'
  echo 'removed_paths='
  if [ -s "$removed_file" ]; then sort -u "$removed_file"; fi
  echo 'host_vulkan_required=lib64/vulkan/libvulkan.dylib + lib64/vulkan/libMoltenVK.dylib + MoltenVK_icd.json + lib64/libshadertranslator.dylib'
  echo 'qa_status=pending_disposable_boot_adb_metal_smoke'
} > "$manifest"
chmod 600 "$manifest"
echo "created disposable curation: $OUTPUT"
""", encoding="utf-8")
    (recipes / "verify-corresponding-source-asset.sh").write_text(r"""#!/bin/sh
set -eu
BASE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
command -v zstd >/dev/null 2>&1 || { echo 'zstd is required' >&2; exit 2; }
for archive in "$BASE"/sources/*.tar.zst; do zstd -t "$archive" >/dev/null; done
if find "$BASE" -type f \( -name '*.a' -o -name '*.o' -o -name '*.dylib' -o -name '*.so' -o -name '*.apk' -o -name '*.img' -o -name '*.bin' -o -name '*.dtb' -o -name '*.lid' -o -name '*.rom' -o -name '*.lib' -o -name '*.key' -o -name '*.crt' -o -name '*.pem' \) ! -name 'COPYING.LIB' ! -name 'LICENSE.LIB' -print -quit | grep -q .; then
  echo 'forbidden compiled or credential-like asset found' >&2
  exit 1
fi
printf '%s\n' 'source-only asset checks passed'
""", encoding="utf-8")
    for path in recipes.iterdir():
        os.chmod(path, 0o700)


def write_documents(root: Path, bindings: dict[str, Any]) -> None:
    (root / "README.md").write_text("""# MeoMeoPlayer host corresponding-source asset

This private, source-only asset corresponds to the curated Darwin ARM64
GPU0046 host lineage.  It contains eight exact-commit source archives, source
overlays, adapters, build/relink recipes, and upstream notices.

It contains no host binary, `.meomeosystem`, guest image, Google Play/GMS
package, ADB binary, userdata, signing key, credential, token, or machine log.
The source archives are filtered copies: compiled artifact suffixes and
credential-like test fixtures are omitted and recorded in
`provenance/corresponding-source-manifest.json`.

The source-only asset is intentionally separate from the installable Android
guest.  The operator may keep the locally installed Google Play image private
while distributing this source bundle and a Google-free guest export.

The asset is not a turnkey release and does not claim that the existing
GPU0046 host binary was cleanly rebuilt from this directory.  The current
artifact binding, exact hashes, and remaining verification gates are recorded
in `provenance/host-bindings.json`.  Run
`recipes/reproduce-host-source-8repos.sh` to reconstruct the prepared source
tree, then use the dependency/relink recipe before attempting a clean host
build.  `recipes/curate-darwin-arm64-host.sh` creates a disposable Host GPU
tree with the optional Vulkan/SwiftShader fallbacks and unused pc-bios
firmware removed; it requires a fresh boot/ADB/Metal smoke test before use.
""", encoding="utf-8")
    (root / "SOURCE_CORRESPONDENCE.md").write_text("""# Host source correspondence

The `sources/` directory contains exact-commit archives for QEMU, gfxstream,
gRPC, ANGLE, GLib, protobuf, abseil-cpp, and curl.  `overlays/` contains the
tracked worktree diffs, canonical patches, GPU0045/GPU0046 overlays, and the
source-only gfxstream adapter files.  `additional-source/` contains the
adapter file that is outside the four upstream archives.

`recipes/reproduce-host-source-8repos.sh` applies the prepared worktree
overlays and GPU0045/GPU0046 patches in the recorded order.  The archive
manifest records the exact source commit and both the original and filtered
archive hashes.  The filtering is intentional and excludes compiled outputs
and credential-like test fixtures; it does not claim byte identity with the
unfiltered upstream archive.

`recipes/rebuild-host-with-source-deps.sh` documents the shared and static
GLib dependency builds.  If a final QEMU link statically consumes GLib, the
corresponding `.a`/relocatable `.o` link inputs and verbose relink command
must be retained under the applicable LGPL terms.  This source-only asset
contains none of those compiled link inputs and therefore makes no static
link or clean-rebuild claim for the existing host artifact.

`provenance/remaining-source-gaps.json` is a release gate.  The broad host
tree still contains e2fsprogs GPL helpers and optional Vulkan/SwiftShader
backends whose complete corresponding-source closure is outside these eight
archives.  Static FFmpeg/x264/libvpx obligations are bound to the sibling
`host-copyleft-codecs-source-20261030.tar.gz` asset with an exact checksum;
keep that asset beside any host release.  The Darwin ARM64 curation can
remove the optional backends and unused pc-bios firmware, but e2fs still needs
its exact source or a fresh, tested removal.  The file also records that
dtc/libfdt source is present inside the QEMU archive but its exact
compiled-object mapping remains an audit gate.

No Google package, signed guest image, platform-tools binary, credentials, or
machine-specific provenance is part of this asset.
""", encoding="utf-8")
    (root / "BUILD-HOST-SOURCE.md").write_text("""# Rebuild boundary

1. Run `recipes/reproduce-host-source-8repos.sh OUTPUT` with `zstd`, `tar`,
   `patch`, and a POSIX shell.
2. Run `recipes/rebuild-host-with-source-deps.sh OUTPUT BUILD` to prepare the
   shared and static GLib dependency variants and to write the relink
   obligations for any static GLib QEMU link.
3. Configure and build QEMU/gfxstream/ANGLE using the Android emulator
   checkout's documented build system, recording the exact toolchain, command,
   link line, and output hashes.  The current compiled GPU0046 host artifact
   is an external binding only; do not substitute it for a clean build.
4. Preserve source notices and the applicable GPL/LGPL/Apache/MIT terms beside
   every generated binary.  A static GLib link requires the corresponding
   relinkable objects or an equivalent relink mechanism; the asset intentionally
   contains source only.

The broad canonical host tree has additional open gates recorded in
`provenance/remaining-source-gaps.json`: e2fsprogs GPL helpers and optional
Vulkan/SwiftShader binaries are not silently covered by the eight archives.
Static FFmpeg/x264/libvpx inputs are supplied in the separately hashed
`host-copyleft-codecs` source asset.  The existing QEMU source archive does
include dtc/libfdt source, but the exact binary-to-source mapping must be
verified.  Remove an obligation only in a disposable Darwin/arm64 curation,
then regenerate its receipt and run boot/ADB/Metal QA; otherwise add the
exact source and notices before shipping.

`recipes/curate-darwin-arm64-host.sh INPUT OUTPUT` follows the removal evidence
in QEMU's `darwin-aarch64-replace.sh`.  Add `--remove-e2fs` only after the
runtime no longer needs disk filesystem helpers.  The recipe never edits its
input tree and writes a curation manifest with a pending QA state.

The selected runtime path is Host GPU through gfxstream and ANGLE Metal.  A
separate runtime smoke test is required for boot, Metal presentation, and the
absence of the omitted Qt/GUI-QEMU components.
""", encoding="utf-8")
    codec = (bindings.get("corresponding_source_assets") or [{}])[0]
    codec_hash = codec.get("sha256") or "not supplied"
    (root / "CODEC_SOURCE_BINDING.md").write_text(f"""# Static codec source binding

The host-engine audit found static FFmpeg 4.4.2, x264 snapshot
20170103-2245, and libvpx 1.11.0 obligations in the broad GPU0046 host tree.
Their exact source archives, build recipes, notices, and configuration
evidence are kept in the sibling package:

`../host-copyleft-codecs/host-copyleft-codecs-source-20261030.tar.gz`

- SHA-256: `{codec_hash}`
- Components: FFmpeg 4.4.2, x264 snapshot 20170103-2245, libvpx 1.11.0
- Binding status: `{codec.get('status', 'unknown')}`

Keep the sibling package beside any host release and verify its checksum from
the release root.  This file records a source correspondence binding; it does
not include or redistribute the compiled codec objects.
""", encoding="utf-8")


def build(args: argparse.Namespace) -> Path:
    host_source = args.host_source.resolve()
    host_build = args.host_build.resolve()
    output = args.output.resolve()
    if output.exists():
        die(f"output already exists; create-only: {output}")
    if not host_source.is_dir() or not host_build.is_dir():
        die("host-source and host-build directories are required")

    receipt_path = host_build / "provenance/engine-receipt.json"
    source_record_path = host_build / "provenance/engine-source-provenance.json"
    if not receipt_path.is_file() or not source_record_path.is_file():
        die("host-build receipt/source provenance is missing")
    receipt = json.loads(receipt_path.read_text(encoding="utf-8"))
    source_record = json.loads(source_record_path.read_text(encoding="utf-8"))
    specs = source_archive_specs(host_source, host_build)

    output.mkdir(mode=0o700, parents=True)
    omitted_tree: list[str] = []
    for relative in ("overlays/canonical", "overlays/gpu0045", "overlays/gpu0046", "overlays/untracked", "overlays/worktree", "additional-source"):
        omitted_tree.extend(copy_tree_filtered(host_source / relative, output / relative))
    for relative in ("notices/source",):
        omitted_tree.extend(copy_tree_filtered(host_source / relative, output / "licenses/upstream"))
    source_notice = host_source / "THIRD_PARTY_NOTICES.md"
    if source_notice.is_file():
        shutil.copy2(source_notice, output / source_notice.name)
        os.chmod(output / source_notice.name, 0o600)
    else:
        die(f"source notice is missing: {source_notice}")
    source_archives: list[dict[str, Any]] = []
    for spec in specs:
        source_archive = spec["source_archive"]
        destination = output / "sources" / source_archive.name
        filtered = copy_source_archive(source_archive, destination)
        record = {
            "project": spec["project"],
            "origin": spec["origin"],
            "commit": spec["commit"],
            "archive": f"sources/{destination.name}",
            "original_archive_sha256": spec["original_archive_sha256"],
            "original_archive_bytes": source_archive.stat().st_size,
            "asset_archive_sha256": filtered["asset_archive_sha256"],
            "asset_archive_bytes": filtered["asset_archive_bytes"],
            "members_kept": filtered["members_kept"],
            "members_omitted": filtered["members_omitted"],
            "license_paths": license_paths_from_archive(destination),
            "source_filter": {
                "compiled_suffixes_excluded": sorted(COMPILED_SUFFIXES),
                "credential_fixture_suffixes_excluded": sorted(CREDENTIAL_SUFFIXES),
                "known_firmware_basenames_excluded": sorted(FIRMWARE_BASENAMES),
                "license_name_exceptions": ["COPYING.LIB", "LICENSE.LIB"],
            },
        }
        source_archives.append(record)

    codec_source_asset = None
    if args.codec_source_asset:
        codec_source_asset = args.codec_source_asset.resolve()
        if not codec_source_asset.is_file():
            die(f"codec source asset is missing: {codec_source_asset}")
    codec_record = {
        "asset": "../host-copyleft-codecs/host-copyleft-codecs-source-20261030.tar.gz",
        "sha256": sha256_file(codec_source_asset) if codec_source_asset else None,
        "bytes": codec_source_asset.stat().st_size if codec_source_asset else None,
        "components": ["FFmpeg 4.4.2", "x264 snapshot 20170103-2245", "libvpx 1.11.0"],
        "status": "sibling_source_asset_recorded" if codec_source_asset else "sibling_source_asset_not_supplied",
        "notes": "The sibling package contains exact source archives, build recipes, notices, and host-binary configuration evidence; keep it beside the host release and preserve this checksum.",
    }

    bindings = {
        "schema": "meomeoplayer.host-corresponding-source-bindings.v1",
        "product": PRODUCT,
        "target": {"os": "Darwin", "arch": "arm64"},
        "release_id": args.release_id,
        "compiled_layer": {
            "included": False,
            "status": "source_only_asset",
            "clean_rebuild_claimed": False,
            "canonical_engine_sha256": receipt.get("engine_sha256"),
            "canonical_gfxstream_backend_sha256": source_record.get("compiled_layer", {}).get("gfxstream_backend_sha256"),
            "canonical_host_archive_sha256": receipt.get("archive_sha256") or receipt.get("zip_sha256"),
        },
        "guest_and_google_boundary": {
            "guest_image_included": False,
            "google_packages_included": False,
            "platform_tools_adb_included": False,
            "userdata_included": False,
            "signing_material_included": False,
            "credentials_included": False,
        },
        "source_archive_count": len(source_archives),
        "source_archive_projects": [record["project"] for record in source_archives],
        "corresponding_source_assets": [codec_record],
        "raw_machine_path_provenance_included": False,
        "optional_vulkan_swiftshader_closure_asserted": False,
        "runtime_smoke_qa": "pending_external_host_qa",
        "recorded_at_utc": dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    }
    provenance = output / "provenance"
    write_json(provenance / "host-bindings.json", bindings)
    write_json(provenance / "corresponding-source-manifest.json", {
        "schema": "meomeoplayer.host-corresponding-source-manifest.v1",
        "product": PRODUCT,
        "release_id": args.release_id,
        "source_archives": source_archives,
        "corresponding_source_assets": [codec_record],
        "copied_source_roots": [
            "overlays/canonical",
            "overlays/gpu0045",
            "overlays/gpu0046",
            "overlays/untracked",
            "overlays/worktree",
            "additional-source",
            "licenses/upstream",
            "THIRD_PARTY_NOTICES.md",
        ],
        "omitted_tree_files": omitted_tree,
        "source_only_exclusions": [
            ".git", ".repo", "__pycache__", "*.pyc", "compiled artifact suffixes (.a/.apk/.bin/.dylib/.dll/.dtb/.exe/.img/.jar/.lib/.lid/.o/.rom/.so)",
            "credential-like test fixtures (.crt/.der/.jks/.key/.keystore/.p12/.pem/.pfx)",
            "raw machine-path provenance", "host binaries", "guest images", "Google packages", "ADB", "userdata", "signing material",
        ],
        "upstream_metadata": {
            "source_manifest_sha256": sha256_file(host_source / "MANIFEST.json"),
            "source_record_dynamic_closure_count": len(source_record.get("dynamic_closure_source_archives", [])),
        },
        "recorded_at_utc": bindings["recorded_at_utc"],
    })
    write_json(provenance / "static-link-obligations.json", {
        "schema": "meomeoplayer.host-static-link-obligations.v1",
        "current_artifact_observation": {
            "glib_linkage": "dynamic_in_selected_gpu0046_host_closure",
            "qemu_static_glib_claim": False,
            "source": "host-build/provenance/static-dependency-audit.json was inspected before this asset was created",
        },
        "recipe": "recipes/rebuild-host-with-source-deps.sh",
        "if_static_glib_is_used": [
            "retain the exact libglib static archive and/or relocatable objects used by the final link",
            "retain the complete verbose linker command and toolchain versions",
            "provide a relink path that can replace the LGPL-covered GLib component",
            "ship the matching source and license notices",
        ],
        "asset_boundary": "This source-only asset contains no compiled .a/.o link inputs and makes no static-link claim.",
    })
    write_json(provenance / "remaining-source-gaps.json", {
        "schema": "meomeoplayer.host-corresponding-source-gaps.v2",
        "status": "open_release_blockers_for_current_broad_host_tree",
        "meaning": "These gaps describe binaries or bundled firmware that remain in the separately staged broad host tree. They are not silently covered by the eight source archives. A gap may be closed by adding exact corresponding source and notices, or by removing the component from a disposable Darwin/arm64 curation and regenerating its receipt after runtime QA.",
        "covered_sibling_source_assets": [codec_record],
        "mandatory_if_retained": [
            {
                "paths": [
                    "emulator/bin64/e2fsck",
                    "emulator/bin64/fsck.ext4",
                    "emulator/bin64/mkfs.ext4",
                    "emulator/bin64/resize2fs",
                    "emulator/bin64/tune2fs",
                ],
                "license": "GPL-2.0-only",
                "source_reference": "https://android.googlesource.com/platform/prebuilts/android-emulator-build/archive/+/refs/heads/emu-master-dev/e2fsprogs-1.42.13-patches.tar.xz",
                "local_build_recipe": "external/qemu/android/scripts/unix/build-e2fsprogs.sh",
                "status": "not_in_eight_source_archives; add the exact 1.42.13-patches source and notice bundle or remove these helpers with --remove-e2fs after disk-resize QA",
            },
            {
                "paths": [
                    "emulator/lib/pc-bios/**",
                ],
                "license": "mixed firmware licenses; QEMU NOTICE.txt identifies the bundled projects",
                "source_reference": "external/qemu/android/scripts/unix/darwin-aarch64-replace.sh",
                "status": "broad tree includes unused x86/other-architecture firmware; remove the listed firmware/keymaps in a disposable ARM64 curation or add exact firmware sources/notices; fresh boot QA is required",
            },
        ],
        "source_present_but_mapping_pending": [
            {
                "components": ["dtc", "libfdt"],
                "source_location": "sources/external__qemu-f0c183f1cc74.tar.zst (external/qemu/dtc and external/qemu/android/third_party/dtc)",
                "notice_reference": "host-build/host-engine/emulator/NOTICE.txt (dtc/libfdt entry)",
                "status": "QEMU source is present; exact compiled-object/link mapping for the shipped host still requires verification before the obligation can be called closed",
            }
        ],
        "optional_backend_gaps": [
            {
                "paths": [
                    "emulator/lib64/vulkan/glslangValidator",
                    "emulator/lib64/vulkan/layers/libVkLayer_khronos_validation.dylib",
                    "emulator/lib64/vulkan/libLLVM.dylib",
                    "emulator/lib64/vulkan/libMoltenVK.dylib",
                    "emulator/lib64/vulkan/libvk_swiftshader.dylib",
                    "emulator/lib64/vulkan/libvulkan.dylib",
                    "emulator/lib64/vulkan/libvulkan_kosmickrisp.dylib",
                    "emulator/lib64/vulkan/libvulkan_lvp.dylib",
                    "emulator/lib64/vulkan/libz3.4.15.dylib",
                    "emulator/lib64/vulkan/libzstd.1.dylib",
                ],
                "notice_reference": "host-engine/emulator/NOTICE.csv (Vulkan SDK aggregate entry)",
                "status": "optional Host GPU backends; exact corresponding source/licensing closure is not asserted by this asset; remove before distribution or add exact source/notice bundle",
            },
            {
                "paths": [
                    "emulator/lib64/gles_angle/libswiftshader_libEGL.dylib",
                    "emulator/lib64/gles_angle/libswiftshader_libGLESv2.dylib",
                    "emulator/lib64/gles_angle/libvk_swiftshader.dylib",
                ],
                "notice_reference": "host-engine/emulator/NOTICE.csv (ANGLE renderer entry)",
                "status": "optional fallback renderer; ANGLE source is present but SwiftShader source closure is not independently asserted",
            }
        ],
        "release_rule": "Do not publish the broad host tree as a complete corresponding-source distribution while any mandatory gap remains open. A minimal Host GPU curation may remove optional files, but it needs a fresh archive, receipt, and disposable boot/ADB/Metal QA. The source-only asset itself remains source correspondence, not a turnkey host binary.",
    })
    write_recipe_files(output)
    write_documents(output, bindings)
    # Generate recipes and human-readable correspondence before taking the
    # inventory so every packaged source/document file is covered.  The
    # inventory intentionally excludes itself because a self-hash would be
    # recursive; SHA256SUMS below covers it after all other files are fixed.
    write_json(provenance / "archive-file-inventory.json", {
        "schema": "meomeoplayer.host-corresponding-source-inventory.v1",
        "entries": file_inventory(output),
    })

    # Every generated/copy file is private staging material.  Keep executable
    # bits only on the recipes; everything else is read-only data for packaging.
    for path in output.rglob("*"):
        if path.is_file() and path.parent.name != "recipes":
            os.chmod(path, 0o600)
    sums = []
    for path in sorted((p for p in output.rglob("*") if p.is_file()), key=lambda p: p.relative_to(output).as_posix()):
        sums.append(f"{sha256_file(path)}  {path.relative_to(output).as_posix()}")
    (output / "SHA256SUMS").write_text("\n".join(sums) + "\n", encoding="utf-8")
    os.chmod(output / "SHA256SUMS", 0o600)
    os.chmod(output, 0o700)
    return output


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host-source", required=True, type=Path)
    parser.add_argument("--host-build", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--release-id", default="20261030")
    parser.add_argument(
        "--codec-source-asset",
        type=Path,
        help="optional sibling FFmpeg/x264/libvpx source package to bind by hash",
    )
    return parser.parse_args(argv)


if __name__ == "__main__":
    try:
        print(build(parse_args(sys.argv[1:])))
    except subprocess.CalledProcessError as exc:
        die(f"command failed ({exc.returncode}): {' '.join(exc.cmd)}")
