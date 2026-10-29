#!/bin/zsh

# Build/package pinned Darwin arm64 ADB without touching the installed SDK,
# guest build, or host/UI source. The source checkout and release root are
# intentionally external to this source-recovery checkout.
set -euo pipefail

SCRIPT_DIR="$(/usr/bin/cd "$(/usr/bin/dirname "$0")" && /bin/pwd)"
RELEASE_ROOT="${ADB_SOURCE_RELEASE_ROOT:-$HOME/Library/Developer/MeoMeoPlayer/ADBSourceRelease/20261030}"
SOURCE_ROOT="${ADB_SOURCE_ROOT:-$RELEASE_ROOT/source}"
BUILD_ROOT="${ADB_SOURCE_BUILD_ROOT:-$RELEASE_ROOT/build27}"
PACKAGE_ROOT="$RELEASE_ROOT/package"
DEPS_ROOT="$RELEASE_ROOT/deps"
GTEST_VERSION="1.18.0"
GTEST_SHA256="6e3191c1455468b3fc35a417fb565c1c5071aee1b7e7f85e30cf48a98d37d8b5"
SOURCE_URL="https://github.com/nmeum/android-tools"
SOURCE_TAG="37.0.0p1"
SOURCE_COMMIT="fc6d1ecca7fb40746f58699c566b25dac902f44c"
QA_PORT="${ADB_SOURCE_QA_PORT:-51030}"
JOBS="${ADB_SOURCE_JOBS:-8}"
ACTION="build"

die() { print -u2 -- "build-source-adb: $*"; exit 1; }
usage() {
  cat <<'USAGE'
Usage: Scripts/build-source-adb.sh [--build|--package-only|--qa-only]

The source checkout must already be at the pinned tag/commit. The script never
resets or cleans that checkout. --package-only uses build27/vendor/adb;
--qa-only exercises an already packaged binary.

Overrides:
  ADB_SOURCE_ROOT, ADB_SOURCE_RELEASE_ROOT, ADB_SOURCE_BUILD_ROOT
  ADB_SOURCE_JOBS (default 8), ADB_SOURCE_QA_PORT (default 51030; never 5037)
USAGE
}
while (( $# > 0 )); do
  case "$1" in
    --build) ACTION="build"; shift ;;
    --package-only) ACTION="package"; shift ;;
    --qa-only) ACTION="qa"; shift ;;
    --help|-h) usage; exit 0 ;;
    *) die "unknown option: $1 (use --help)" ;;
  esac
done
[[ "$JOBS" == <-> ]] || die "ADB_SOURCE_JOBS must be an integer"
(( JOBS >= 1 && JOBS <= 32 )) || die "ADB_SOURCE_JOBS must be between 1 and 32"
[[ "$QA_PORT" == <-> ]] || die "ADB_SOURCE_QA_PORT must be an integer"
(( QA_PORT >= 1024 && QA_PORT <= 65535 && QA_PORT != 5037 )) || die "ADB_SOURCE_QA_PORT must be a non-default port"
for command_name in git cmake shasum otool install_name_tool codesign python3; do
  command -v "$command_name" >/dev/null 2>&1 || die "missing command: $command_name"
done
[[ "$(/usr/bin/uname -s)" == "Darwin" ]] || die "this script requires Darwin"
[[ "$(/usr/bin/uname -m)" == "arm64" ]] || die "this release is arm64-only"
mkdir -p "$RELEASE_ROOT" "$DEPS_ROOT"

if [[ "$ACTION" == "build" ]]; then
  [[ -d "$SOURCE_ROOT/.git" ]] || die "pinned source checkout is missing: $SOURCE_ROOT"
  [[ "$(git -C "$SOURCE_ROOT" rev-parse HEAD)" == "$SOURCE_COMMIT" ]] || die "source HEAD is not $SOURCE_COMMIT"
  PATCH_VENDOR="ON"
  if [[ -n "$(git -C "$SOURCE_ROOT" status --short -- vendor)" ]]; then PATCH_VENDOR="OFF"; fi

  GTEST_ARCHIVE="$DEPS_ROOT/googletest-v$GTEST_VERSION.tar.gz"
  GTEST_ROOT="$DEPS_ROOT/googletest-$GTEST_VERSION"
  if [[ ! -f "$GTEST_ARCHIVE" ]]; then
    curl --fail --location --retry 3 --output "$GTEST_ARCHIVE" \
      "https://github.com/google/googletest/archive/refs/tags/v$GTEST_VERSION.tar.gz"
  fi
  echo "$GTEST_SHA256  $GTEST_ARCHIVE" | shasum -a 256 -c -
  if [[ ! -f "$GTEST_ROOT/googletest/include/gtest/gtest_prod.h" ]]; then
    /usr/bin/tar -xzf "$GTEST_ARCHIVE" -C "$DEPS_ROOT"
  fi
  [[ -f "$GTEST_ROOT/googletest/include/gtest/gtest_prod.h" ]] || die "GoogleTest extraction is incomplete"

  brew --prefix protobuf >/dev/null 2>&1 || die "missing Homebrew protobuf"
  for dependency in brotli lz4 libusb pcre2 zstd; do
    brew --prefix "$dependency" >/dev/null 2>&1 || die "missing Homebrew dependency: $dependency"
  done
  PROTOBUF_PREFIX="$(brew --prefix protobuf)"
  PROTOBUF_INCLUDE="$RELEASE_ROOT/protobuf-include"
  python3 - "$PROTOBUF_INCLUDE" "$PROTOBUF_PREFIX/include/google" "$(brew --prefix)/include/absl" <<'PY'
import pathlib, sys
stage=pathlib.Path(sys.argv[1]); stage.mkdir(parents=True, exist_ok=True)
for name, source in (("google", sys.argv[2]), ("absl", sys.argv[3])):
    dest=stage/name
    if dest.is_symlink() or dest.exists(): dest.unlink()
    dest.symlink_to(source)
PY
  EXTERNAL_INCLUDES="-I$(brew --prefix brotli)/include -I$(brew --prefix lz4)/include -I$(brew --prefix libusb)/include -I$(brew --prefix pcre2)/include -I$(brew --prefix zstd)/include -I$GTEST_ROOT/googletest/include"
  cmake -S "$SOURCE_ROOT" -B "$BUILD_ROOT" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$RELEASE_ROOT/stage27" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=27.0 \
    -DANDROID_TOOLS_PATCH_VENDOR="$PATCH_VENDOR" \
    -DANDROID_TOOLS_USE_BUNDLED_FMT=ON \
    -DANDROID_TOOLS_ADB_ENABLE_MDNS=OFF \
    -DANDROID_TOOLS_USE_BUNDLED_LIBUSB=OFF \
    -DProtobuf_INCLUDE_DIR="$PROTOBUF_INCLUDE" \
    -DProtobuf_INCLUDE_DIRS="$PROTOBUF_INCLUDE" \
    -DCMAKE_C_FLAGS="$EXTERNAL_INCLUDES" \
    -DCMAKE_CXX_FLAGS="$EXTERNAL_INCLUDES" \
    2>&1 | tee "$RELEASE_ROOT/configure-macos27.log"
  cmake --build "$BUILD_ROOT" --target adb --parallel "$JOBS" \
    2>&1 | tee "$RELEASE_ROOT/build-adb-macos27.log"
fi

if [[ "$ACTION" == "build" || "$ACTION" == "package" ]]; then
  ARTIFACT="$BUILD_ROOT/vendor/adb"
  [[ -f "$ARTIFACT" ]] || die "built adb is missing: $ARTIFACT"
  python3 - "$ARTIFACT" "$PACKAGE_ROOT" <<'PY'
import hashlib, json, pathlib, re, shutil, subprocess, sys
artifact=pathlib.Path(sys.argv[1]).resolve()
package=pathlib.Path(sys.argv[2])
if package.exists(): shutil.rmtree(package)
bin_dir=package/'bin'
lib_dir=package/'lib'
bin_dir.mkdir(parents=True)
lib_dir.mkdir()
dest_bin=bin_dir/'adb'
shutil.copy2(artifact,dest_bin)

def deps(path):
    out=subprocess.check_output(['otool','-L',str(path)],text=True)
    return [line.strip().split(' (',1)[0] for line in out.splitlines()[1:] if line.strip()]

def rpaths(path):
    lines=subprocess.check_output(['otool','-l',str(path)],text=True).splitlines()
    values=[]
    for i,line in enumerate(lines):
        if line.strip()=='cmd LC_RPATH':
            for candidate in lines[i+1:i+8]:
                match=re.search(r'path (.+?) \(offset',candidate)
                if match:
                    values.append(match.group(1))
                    break
    return values

def resolve_rpath(path,dep):
    name=dep[len('@rpath/'):]
    for rp in rpaths(path):
        if rp=='@loader_path':
            base=path.parent
        elif rp.startswith('@loader_path/'):
            base=path.parent/rp[len('@loader_path/'):]
        elif rp.startswith('/'):
            base=pathlib.Path(rp)
        else:
            continue
        candidate=(base/name).resolve()
        if candidate.exists():
            return candidate
    return None

source_to_dest={artifact:dest_bin}
queue=[artifact]
while queue:
    path=queue.pop(0)
    for dep in deps(path):
        resolved=None
        if dep.startswith('/opt/homebrew/'):
            candidate=pathlib.Path(dep).resolve()
            if candidate.exists():
                resolved=candidate
        elif dep.startswith('@rpath/'):
            resolved=resolve_rpath(path,dep)
        if resolved is None or resolved==artifact:
            continue
        if resolved not in source_to_dest:
            destination=lib_dir/resolved.name
            if any(old_dest==destination and old!=resolved for old,old_dest in source_to_dest.items()):
                raise SystemExit(f'dylib basename collision for {resolved}')
            source_to_dest[resolved]=destination
            queue.append(resolved)
for source,destination in source_to_dest.items():
    if source!=artifact:
        shutil.copy2(source,destination)

def package_name(path,dep):
    if dep.startswith('/opt/homebrew/'):
        source=pathlib.Path(dep).resolve()
    elif dep.startswith('@rpath/'):
        source=resolve_rpath(path,dep)
    else:
        return None
    destination=source_to_dest.get(source) if source else None
    return destination.name if destination else None

changes=[]
for source,destination in source_to_dest.items():
    args=[]
    for dep in deps(source):
        name=package_name(source,dep)
        if name:
            replacement=('@executable_path/../lib/' if source==artifact else '@loader_path/')+name
            if dep!=replacement:
                args += ['-change',dep,replacement]
                changes.append({'file':str(destination.relative_to(package)),'old':dep,'new':replacement})
    if destination!=dest_bin:
        args += ['-id','@loader_path/'+destination.name]
    if args:
        subprocess.run(['install_name_tool',*args,str(destination)],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    subprocess.run(['codesign','--force','--sign','-',str(destination)],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)

# CMake adds the Homebrew linker directory as an executable LC_RPATH. Remove it
# after the dependency changes so the package contains no machine-specific path.
if '/opt/homebrew/lib' in rpaths(dest_bin):
    subprocess.run(['install_name_tool','-delete_rpath','/opt/homebrew/lib',str(dest_bin)],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    subprocess.run(['codesign','--force','--sign','-',str(dest_bin)],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)

residual=[]
for source,destination in source_to_dest.items():
    if any(path.startswith('/opt/homebrew/') for path in rpaths(destination)):
        residual.append((destination,'LC_RPATH '+repr(rpaths(destination))))
    for dep in deps(destination):
        if dep.startswith('/opt/homebrew/') or dep.startswith('@rpath/'):
            residual.append((destination,dep))
        elif dep.startswith('@loader_path/') and not (destination.parent/dep[len('@loader_path/'):]).exists():
            residual.append((destination,'UNRESOLVED '+dep))
        elif dep.startswith('@executable_path/../lib/') and not (dest_bin.parent.parent/'lib'/dep[len('@executable_path/../lib/'):]).exists():
            residual.append((destination,'UNRESOLVED '+dep))
if residual:
    raise SystemExit('residual package dependency: '+repr([(str(a),b) for a,b in residual]))

def sha256(path):
    digest=hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda:stream.read(1024*1024),b''):
            digest.update(chunk)
    return digest.hexdigest()

(package/'dependency-map.tsv').write_text(
    'source_path\tpackaged_path\tsha256\n'+
    ''.join(f'{source}\t{destination.relative_to(package)}\t{sha256(destination)}\n'
            for source,destination in sorted(source_to_dest.items(),key=lambda x:str(x[0])))
)
(package/'binary-dependencies.txt').write_text(subprocess.check_output(['otool','-L',str(dest_bin)],text=True))
(package/'install-name-changes.json').write_text(json.dumps(changes,indent=2,sort_keys=True)+'\n')
print(f'packaged {len(source_to_dest)-1} dynamic libraries; adb sha256={sha256(dest_bin)}')
PY
fi

if [[ "$ACTION" == "build" || "$ACTION" == "package" || "$ACTION" == "qa" ]]; then
  QA_ROOT="$RELEASE_ROOT/qa"
  QA_HOME="$QA_ROOT/home"
  QA_ANDROID="$QA_HOME/.android"
  QA_BIN="$PACKAGE_ROOT/bin/adb"
  mkdir -p "$QA_ANDROID"
  [[ -x "$QA_BIN" ]] || die "packaged adb is missing: $QA_BIN"
  # Explicit host/port on every call: default SDK ADB port 5037 is untouched.
  # 5553 is below the emulator scan range, so a running guest cannot appear in
  # this first fake/no-device check.
  QA_ENV=(env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$QA_HOME" ADB_VENDOR_KEYS="$QA_ANDROID/adbkey" ADB_LOCAL_TRANSPORT_MAX_PORT=5553)
  "${QA_ENV[@]}" "$QA_BIN" version > "$QA_ROOT/version.txt"
  "${QA_ENV[@]}" "$QA_BIN" -H localhost -P "$QA_PORT" devices -l > "$QA_ROOT/devices.txt" 2>&1
  python3 - "$QA_ROOT/devices.txt" <<'PY'
from pathlib import Path
import sys
lines=Path(sys.argv[1]).read_text().splitlines()
try:
    header=lines.index('List of devices attached')
except ValueError:
    raise SystemExit('ADB devices output has no header')
if any(line.strip() for line in lines[header+1:]):
    raise SystemExit('unexpected device line in fake/no-device QA')
PY
  "${QA_ENV[@]}" "$QA_BIN" -H localhost -P "$QA_PORT" kill-server > "$QA_ROOT/kill-server.txt" 2>&1
  if lsof -nP -iTCP:"$QA_PORT" -sTCP:LISTEN > "$QA_ROOT/listener-after-kill.txt" 2>&1; then
    die "private ADB server still listens after owned kill-server on port $QA_PORT"
  fi
  {
    echo "status=PASS"
    echo "server_host=localhost"
    echo "server_port=$QA_PORT"
    echo "home=$QA_HOME"
    echo "vendor_keys=$QA_ANDROID/adbkey"
    echo "default_port_5037_touched=false"
  } > "$QA_ROOT/summary.txt"
fi
print -- "build-source-adb: $ACTION complete under $RELEASE_ROOT"
