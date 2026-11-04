#!/bin/zsh

# Build the pinned upstream QEMU component used by the future native runtime.
# This script intentionally does not start a guest or touch an Android SDK AVD.

set -euo pipefail

QEMU_VERSION="10.1.5"
QEMU_ARCHIVE="qemu-${QEMU_VERSION}.tar.xz"
QEMU_SOURCE_URL="https://download.qemu.org/${QEMU_ARCHIVE}"
QEMU_SIGNATURE_URL="${QEMU_SOURCE_URL}.sig"
QEMU_RELEASE_KEY_URL="https://keys.openpgp.org/vks/v1/by-fingerprint/CEACC9E15534EBABB82D3FA03353C9CEF108B584"
QEMU_RELEASE_KEY_FINGERPRINT="CEACC9E15534EBABB82D3FA03353C9CEF108B584"

# This digest is the immutable source pin for QEMU 10.1.5. It is populated
# from the official release archive before the first successful build and is
# checked on every later invocation.
QEMU_ARCHIVE_SHA256="1f1209b4db82e6c4417eaf6e7e0b073563572a042d9fb7492b084ba65a9c0693"

SCRIPT_DIR="${0:A:h}"
REPO_ROOT="${SCRIPT_DIR:h}"
SOURCE_CACHE="${MEOMEOPLAYER_QEMU_SOURCE_CACHE:-${HOME}/Library/Caches/MeoMeoPlayer/Source}"
BUILD_ROOT="${MEOMEOPLAYER_QEMU_BUILD_ROOT:-${HOME}/Library/Developer/MeoMeoPlayer/NativeBuild/qemu-${QEMU_VERSION}}"
SOURCE_DIR="${SOURCE_CACHE}/qemu-${QEMU_VERSION}"
ARCHIVE_PATH="${SOURCE_CACHE}/${QEMU_ARCHIVE}"
SIGNATURE_PATH="${ARCHIVE_PATH}.sig"
PROVENANCE_PATH="${SOURCE_CACHE}/qemu-${QEMU_VERSION}-source-provenance.json"
BUILD_PROVENANCE_PATH="${BUILD_ROOT}/build-provenance.json"
INSTALL_ROOT="${BUILD_ROOT}/install"
QEMU_BUILD_JOBS="${MEOMEOPLAYER_QEMU_BUILD_JOBS:-2}"
CALLBACK_LINK_MAP="${MEOMEOPLAYER_QEMU_CALLBACK_LINK_MAP:-}"
CALLBACK_DISASSEMBLY="${MEOMEOPLAYER_QEMU_CALLBACK_DISASSEMBLY:-}"
CALLBACK_EXPECTED_SHA256="${MEOMEOPLAYER_QEMU_CALLBACK_EXPECTED_SHA256:-}"
[[ "${QEMU_BUILD_JOBS}" == <-> ]] && (( QEMU_BUILD_JOBS >= 1 && QEMU_BUILD_JOBS <= 4 )) || {
  print -u2 -- "MEOMEOPLAYER_QEMU_BUILD_JOBS must be between 1 and 4"
  exit 2
}

typeset -a CONFIGURE_ARGS
CONFIGURE_ARGS=(
  "--target-list=aarch64-softmmu"
  "--enable-hvf"
  "--enable-tools"
  "--enable-pixman"
  "--enable-slirp"
  "--enable-fdt"
  "--disable-gtk"
  "--disable-sdl"
  "--disable-cocoa"
  "--disable-vnc"
  "--disable-opengl"
  "--disable-virglrenderer"
  "--disable-pvg"
  "--disable-xen"
  "--disable-docs"
  "--disable-werror"
  "--prefix=${INSTALL_ROOT}"
  "--with-pkgversion=MeoMeoPlayer-QEMU-${QEMU_VERSION}"
)

die() {
  print -u2 -- "build-native-qemu: $*"
  exit 1
}

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

mkdir -p "${SOURCE_CACHE}" "${BUILD_ROOT}"

require_command /usr/bin/curl
require_command /usr/bin/tar
require_command /usr/bin/shasum
require_command /usr/bin/awk
require_command /usr/bin/sed
require_command /usr/bin/stat
require_command xcrun

CLANG_PATH="$(xcrun --find clang)"
CLANGXX_PATH="$(xcrun --find clang++)"
MACOS_SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
[[ -x "${CLANG_PATH}" ]] || die "Xcode clang is not executable: ${CLANG_PATH}"
[[ -x "${CLANGXX_PATH}" ]] || die "Xcode clang++ is not executable: ${CLANGXX_PATH}"
[[ -d "${MACOS_SDK_PATH}" ]] || die "macOS SDK is not available: ${MACOS_SDK_PATH}"

if [[ -x "${REPO_ROOT}/RuntimeBridge/python/bin/python3.13" ]]; then
  PYTHON_FOR_TOOLS="${REPO_ROOT}/RuntimeBridge/python/bin/python3.13"
elif [[ -x "/opt/homebrew/bin/python3" ]]; then
  PYTHON_FOR_TOOLS="/opt/homebrew/bin/python3"
else
  PYTHON_FOR_TOOLS="$(command -v python3)"
fi
[[ -x "${PYTHON_FOR_TOOLS}" ]] || die "Python 3 is not executable: ${PYTHON_FOR_TOOLS}"

MESON_VENV="${BUILD_ROOT}/tooling-venv"
MESON_BIN="${MESON_VENV}/bin/meson"
NINJA_BIN="${MESON_VENV}/bin/ninja"

if [[ ! -x "${MESON_BIN}" || ! -x "${NINJA_BIN}" ]]; then
  mkdir -p "${MESON_VENV}"
  if [[ ! -x "${MESON_VENV}/bin/python" ]]; then
    "${PYTHON_FOR_TOOLS}" -m venv "${MESON_VENV}"
  fi
  "${MESON_VENV}/bin/python" -m pip install --disable-pip-version-check --no-input --upgrade meson ninja
fi
[[ -x "${MESON_BIN}" ]] || die "Meson was not installed in ${MESON_VENV}"
[[ -x "${NINJA_BIN}" ]] || die "Ninja was not installed in ${MESON_VENV}"
CONFIGURE_ARGS+=("--ninja=${NINJA_BIN}")
CONFIGURE_ARGS+=("--objcc=${CLANG_PATH}")

download_once() {
  local url="$1"
  local destination="$2"
  local temporary="${destination}.download.$$.part"
  if [[ -f "${destination}" ]]; then
    return
  fi
  print -- "Downloading ${url}"
  /usr/bin/curl --fail --location --retry 3 --retry-delay 2 --output "${temporary}" "${url}"
  [[ -s "${temporary}" ]] || die "downloaded file is empty: ${url}"
  mv "${temporary}" "${destination}"
}

download_once "${QEMU_SOURCE_URL}" "${ARCHIVE_PATH}"
download_once "${QEMU_SIGNATURE_URL}" "${SIGNATURE_PATH}"

actual_sha256="$(/usr/bin/shasum -a 256 "${ARCHIVE_PATH}" | /usr/bin/awk '{print $1}')"
if [[ "${QEMU_ARCHIVE_SHA256}" == __QEMU_10_1_5_SHA256__ ]]; then
  die "source digest is not pinned; set QEMU_ARCHIVE_SHA256 after verifying the official archive (actual ${actual_sha256})"
fi
[[ "${actual_sha256}" == "${QEMU_ARCHIVE_SHA256}" ]] || die "QEMU source SHA-256 mismatch: expected ${QEMU_ARCHIVE_SHA256}, got ${actual_sha256}"

signature_status="unverified"
signature_detail=""
if command -v gpg >/dev/null 2>&1; then
  GNUPGHOME="${SOURCE_CACHE}/gnupg-${QEMU_RELEASE_KEY_FINGERPRINT}"
  export GNUPGHOME
  mkdir -p "${GNUPGHOME}"
  chmod 700 "${GNUPGHOME}"
  key_path="${SOURCE_CACHE}/qemu-release-${QEMU_RELEASE_KEY_FINGERPRINT}.asc"
  download_once "${QEMU_RELEASE_KEY_URL}" "${key_path}"
  gpg --batch --import "${key_path}" >/dev/null 2>&1
  fingerprint_line="$(gpg --batch --with-colons --fingerprint "${QEMU_RELEASE_KEY_FINGERPRINT}" | /usr/bin/awk -F: '$1 == "fpr" {print $10; exit}')"
  [[ "${fingerprint_line}" == "${QEMU_RELEASE_KEY_FINGERPRINT}" ]] || die "release key fingerprint mismatch: ${fingerprint_line}"
  if gpg --batch --status-fd 1 --verify "${SIGNATURE_PATH}" "${ARCHIVE_PATH}" >"${SOURCE_CACHE}/qemu-${QEMU_VERSION}-signature-status.txt" 2>&1; then
    signature_status="verified"
    signature_detail="GnuPG verified the official release signature with ${QEMU_RELEASE_KEY_FINGERPRINT}"
  else
    signature_detail="GnuPG was available but the official release signature did not verify"
    die "${signature_detail}"
  fi
else
  signature_detail="GnuPG is unavailable; the downloaded .sig is recorded but not verified"
fi

if [[ -f "${SOURCE_DIR}/.meomeoplayer-source-pin" ]]; then
  source_pin="$(/bin/cat "${SOURCE_DIR}/.meomeoplayer-source-pin")"
  [[ "${source_pin}" == "${QEMU_ARCHIVE_SHA256}" ]] || die "existing source tree pin does not match ${QEMU_ARCHIVE_SHA256}"
else
  [[ ! -e "${SOURCE_DIR}" ]] || die "source directory exists without a MeoMeoPlayer pin: ${SOURCE_DIR}"
  staging="$(mktemp -d "${SOURCE_CACHE}/.qemu-${QEMU_VERSION}.extract.XXXXXX")"
  /usr/bin/tar -xJf "${ARCHIVE_PATH}" -C "${staging}"
  [[ -d "${staging}/qemu-${QEMU_VERSION}" ]] || die "archive did not contain qemu-${QEMU_VERSION}/"
  print -n -- "${QEMU_ARCHIVE_SHA256}" >"${staging}/qemu-${QEMU_VERSION}/.meomeoplayer-source-pin"
  mv "${staging}/qemu-${QEMU_VERSION}" "${SOURCE_DIR}"
  rmdir "${staging}"
fi

if [[ ! -f "${PROVENANCE_PATH}" ]]; then
  if [[ -x "${REPO_ROOT}/RuntimeBridge/python/bin/python3.13" ]]; then
    provenance_python="${REPO_ROOT}/RuntimeBridge/python/bin/python3.13"
  else
    provenance_python="/usr/bin/python3"
  fi
  "${provenance_python}" - \
    "${PROVENANCE_PATH}" "${actual_sha256}" "${signature_status}" "${signature_detail}" \
    "${QEMU_SOURCE_URL}" "${QEMU_SIGNATURE_URL}" "${QEMU_RELEASE_KEY_FINGERPRINT}" \
    "${SOURCE_DIR}" "${QEMU_VERSION}" <<'PY'
import json, os, platform, sys
from datetime import datetime, timezone

(path, sha256, signature_status, signature_detail, source_url, signature_url,
 key_fingerprint, source_dir, version) = sys.argv[1:]
record = {
    "schema": "meomeoplayer.qemu-source-provenance.v1",
    "product": "MeoMeoPlayer",
    "component": "qemu",
    "version": version,
    "source_url": source_url,
    "signature_url": signature_url,
    "archive": os.path.basename(source_url),
    "sha256": sha256,
    "signature": {
        "status": signature_status,
        "detail": signature_detail,
        "key_fingerprint": key_fingerprint,
    },
    "source_directory": source_dir,
    "recorded_at_utc": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    "host": {"system": platform.system(), "machine": platform.machine(), "release": platform.release()},
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(record, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
fi

if [[ -f "${BUILD_ROOT}/.meomeoplayer-build-pin" ]]; then
  build_pin="$(/bin/cat "${BUILD_ROOT}/.meomeoplayer-build-pin")"
  [[ "${build_pin}" == "${QEMU_ARCHIVE_SHA256}" ]] || die "build directory belongs to another source digest: ${BUILD_ROOT}"
else
  [[ ! -e "${BUILD_ROOT}/build.ninja" ]] || die "build directory has no source pin: ${BUILD_ROOT}"
  print -n -- "${QEMU_ARCHIVE_SHA256}" >"${BUILD_ROOT}/.meomeoplayer-build-pin"
fi

if [[ ! -f "${BUILD_ROOT}/build.ninja" ]]; then
  print -- "Configuring QEMU ${QEMU_VERSION} for aarch64-softmmu/HVF"
  cd "${BUILD_ROOT}"
  env PATH="${MESON_VENV}/bin:${CLANG_PATH:h}:${PATH}" CC="${CLANG_PATH}" CXX="${CLANGXX_PATH}" PYTHON="${PYTHON_FOR_TOOLS}" NINJA="${NINJA_BIN}" SDKROOT="${MACOS_SDK_PATH}" \
    CFLAGS="-arch arm64 -isysroot ${MACOS_SDK_PATH}" CXXFLAGS="-arch arm64 -isysroot ${MACOS_SDK_PATH}" OBJCFLAGS="-arch arm64 -isysroot ${MACOS_SDK_PATH}" LDFLAGS="-arch arm64 -isysroot ${MACOS_SDK_PATH}" \
    "${SOURCE_DIR}/configure" "${CONFIGURE_ARGS[@]}"
fi

print -- "Building with ${NINJA_BIN} -j ${QEMU_BUILD_JOBS}"
env PATH="${MESON_VENV}/bin:${CLANG_PATH:h}:${PATH}" NINJA="${NINJA_BIN}" SDKROOT="${MACOS_SDK_PATH}" \
  "${NINJA_BIN}" -C "${BUILD_ROOT}" -j "${QEMU_BUILD_JOBS}"
env PATH="${MESON_VENV}/bin:${CLANG_PATH:h}:${PATH}" NINJA="${NINJA_BIN}" SDKROOT="${MACOS_SDK_PATH}" \
  "${NINJA_BIN}" -C "${BUILD_ROOT}" install

QEMU_SYSTEM="${INSTALL_ROOT}/bin/qemu-system-aarch64"
QEMU_IMG="${INSTALL_ROOT}/bin/qemu-img"
[[ -x "${QEMU_SYSTEM}" ]] || die "missing built qemu-system-aarch64: ${QEMU_SYSTEM}"
[[ -x "${QEMU_IMG}" ]] || die "missing built qemu-img: ${QEMU_IMG}"

if [[ -n "${CALLBACK_LINK_MAP}${CALLBACK_DISASSEMBLY}${CALLBACK_EXPECTED_SHA256}" ]]; then
  [[ -n "${CALLBACK_LINK_MAP}" && -n "${CALLBACK_DISASSEMBLY}" ]] || die "callback binary gate requires both MEOMEOPLAYER_QEMU_CALLBACK_LINK_MAP and MEOMEOPLAYER_QEMU_CALLBACK_DISASSEMBLY"
  [[ -f "${CALLBACK_LINK_MAP}" && ! -L "${CALLBACK_LINK_MAP}" ]] || die "callback link map is missing or a symlink: ${CALLBACK_LINK_MAP}"
  [[ -f "${CALLBACK_DISASSEMBLY}" && ! -L "${CALLBACK_DISASSEMBLY}" ]] || die "callback disassembly is missing or a symlink: ${CALLBACK_DISASSEMBLY}"
  typeset -a callback_gate_args
  callback_gate_args=(
    "${PYTHON_FOR_TOOLS}"
    "${REPO_ROOT}/Scripts/verify-native-qemu-callback-fix.py"
    "--qemu" "${QEMU_SYSTEM}"
    "--link-map" "${CALLBACK_LINK_MAP}"
    "--disassembly" "${CALLBACK_DISASSEMBLY}"
    "--output" "${BUILD_ROOT}/callback-binary-gate.json"
  )
  [[ -z "${CALLBACK_EXPECTED_SHA256}" ]] || callback_gate_args+=("--expected-sha256" "${CALLBACK_EXPECTED_SHA256}")
  "${callback_gate_args[@]}"
  print -- "Callback binary gate passed: ${BUILD_ROOT}/callback-binary-gate.json"
fi

if [[ -x "${REPO_ROOT}/RuntimeBridge/python/bin/python3.13" ]]; then
  provenance_python="${REPO_ROOT}/RuntimeBridge/python/bin/python3.13"
else
  provenance_python="/usr/bin/python3"
fi
MEOMEOPLAYER_QEMU_BUILD_JOBS="${QEMU_BUILD_JOBS}" "${provenance_python}" - \
  "${BUILD_PROVENANCE_PATH}" "${QEMU_VERSION}" "${QEMU_ARCHIVE_SHA256}" \
  "${CLANG_PATH}" "${CLANGXX_PATH}" "${BUILD_ROOT}/pyvenv/bin/meson" "${NINJA_BIN}" \
  "${SOURCE_DIR}" "${BUILD_ROOT}" "${INSTALL_ROOT}" \
  "${QEMU_SYSTEM}" "${QEMU_IMG}" "${signature_status}" "${signature_detail}" <<'PY'
import hashlib, json, os, platform, subprocess, sys
from datetime import datetime, timezone

(path, version, source_sha256, clang, clangxx, meson, ninja, source_dir,
 build_root, install_root, qemu_system, qemu_img, signature_status,
 signature_detail) = sys.argv[1:]

def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()

def version_of(command):
    try:
        lines = subprocess.check_output([command, "--version"], text=True, stderr=subprocess.STDOUT).splitlines()
        lines = [line for line in lines if not line.startswith("Could not find platform dependent libraries")]
        return lines[0] if lines else "unavailable: no version output"
    except Exception as exc:
        return f"unavailable: {exc}"

record = {
    "schema": "meomeoplayer.qemu-build-provenance.v1",
    "product": "MeoMeoPlayer",
    "component": "qemu",
    "version": version,
    "build_jobs": int(os.environ["MEOMEOPLAYER_QEMU_BUILD_JOBS"]),
    "source_sha256": source_sha256,
    "source_directory": source_dir,
    "build_root": build_root,
    "install_root": install_root,
    "configure": {
        "target_list": ["aarch64-softmmu"],
        "accel": "hvf",
        "headless": True,
        "disabled_host_ui": ["cocoa", "gtk", "sdl", "vnc", "opengl", "virglrenderer", "pvg"],
        "tools": ["qemu-img"],
        "compiler": {"cc": clang, "cxx": clangxx, "cc_version": version_of(clang), "cxx_version": version_of(clangxx)},
        "meson": version_of(meson),
        "ninja": version_of(ninja),
    },
    "signature": {"status": signature_status, "detail": signature_detail},
    "host": {"system": platform.system(), "machine": platform.machine(), "release": platform.release()},
    "artifacts": {
        "qemu-system-aarch64": {"path": qemu_system, "sha256": digest(qemu_system)},
        "qemu-img": {"path": qemu_img, "sha256": digest(qemu_img)},
    },
    "recorded_at_utc": datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(record, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY

"${QEMU_SYSTEM}" --version
"${QEMU_SYSTEM}" --accel help
"${QEMU_SYSTEM}" -machine help | /usr/bin/sed -n '1,30p'
"${QEMU_SYSTEM}" -device help | /usr/bin/awk '/virtio-(blk|net|serial|gpu)|virtio-rng|virtio-balloon/ {print}' | /usr/bin/sed -n '1,60p'
"${QEMU_IMG}" --version

print -- "QEMU ${QEMU_VERSION} build complete"
print -- "system: ${QEMU_SYSTEM}"
print -- "qemu-img: ${QEMU_IMG}"
print -- "source provenance: ${PROVENANCE_PATH}"
print -- "build provenance: ${BUILD_PROVENANCE_PATH}"
