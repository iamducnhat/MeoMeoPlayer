#!/bin/bash
set -euo pipefail

# Install and validate a relocatable Python runtime for RuntimeBridge. The
# interpreter comes from Astral's python-build-standalone distribution via uv;
# no host Python framework is copied and no global Python environment is
# modified. This script is independent from Swift compilation.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
    echo "embed-python.sh: this runtime is currently provisioned for macOS arm64" >&2
    exit 2
fi

RUNTIME_ROOT="$ROOT/RuntimeBridge"
PYTHON_ROOT="$RUNTIME_ROOT/python"
BOOTSTRAP_PYTHON="$RUNTIME_ROOT/.runtime-venv/bin/python"
RUNTIME_REQUIREMENTS="$RUNTIME_ROOT/runtime-requirements.txt"
RUNTIME_REQUIREMENTS_PROVENANCE="$PYTHON_ROOT/runtime-requirements.txt"
PYTHON_VERSION="${ORBIT_PYTHON_VERSION:-3.13}"

if [[ ! -f "$RUNTIME_REQUIREMENTS" ]]; then
    echo "embed-python.sh: runtime requirements are missing: $RUNTIME_REQUIREMENTS" >&2
    exit 2
fi

if [[ ! -x "$BOOTSTRAP_PYTHON" ]]; then
    if [[ ! -x "$RUNTIME_ROOT/bootstrap.sh" ]]; then
        echo "embed-python.sh: RuntimeBridge/bootstrap.sh is missing" >&2
        exit 2
    fi
    echo "[Orbit] creating the local uv bootstrap environment"
    "$RUNTIME_ROOT/bootstrap.sh"
fi

if ! "$BOOTSTRAP_PYTHON" -c 'import uv' >/dev/null 2>&1; then
    echo "[Orbit] installing uv into RuntimeBridge/.runtime-venv only"
    "$BOOTSTRAP_PYTHON" -m pip install uv
fi
UV="$RUNTIME_ROOT/.runtime-venv/bin/uv"
if [[ ! -x "$UV" ]]; then
    echo "embed-python.sh: uv was not installed in the local bootstrap environment" >&2
    exit 1
fi

mkdir -p "$PYTHON_ROOT"
DIST_DIR=""
shopt -s nullglob
for candidate in "$PYTHON_ROOT"/cpython-"$PYTHON_VERSION".*-macos-aarch64-none; do
    if [[ -d "$candidate/bin" && -x "$candidate/bin/python$PYTHON_VERSION" ]]; then
        DIST_DIR="$candidate"
        break
    fi
done
shopt -u nullglob

if [[ -z "$DIST_DIR" ]]; then
    echo "[Orbit] downloading Astral python-build-standalone Python $PYTHON_VERSION"
    "$UV" python install "$PYTHON_VERSION" \
        --install-dir "$PYTHON_ROOT" \
        --no-bin \
        --no-cache
    shopt -s nullglob
    for candidate in "$PYTHON_ROOT"/cpython-"$PYTHON_VERSION".*-macos-aarch64-none; do
        if [[ -d "$candidate/bin" && -x "$candidate/bin/python$PYTHON_VERSION" ]]; then
            DIST_DIR="$candidate"
            break
        fi
    done
    shopt -u nullglob
fi

if [[ -z "$DIST_DIR" ]]; then
    echo "embed-python.sh: uv did not install a macOS arm64 CPython $PYTHON_VERSION distribution" >&2
    exit 1
fi

DIST_NAME="$(basename -- "$DIST_DIR")"
STABLE_DIST_LINK="$PYTHON_ROOT/cpython-$PYTHON_VERSION-macos-aarch64-none"
STABLE_BIN_LINK="$PYTHON_ROOT/bin"

replace_relative_link() {
    local link_path="$1"
    local link_target="$2"
    if [[ -L "$link_path" ]]; then
        if [[ "$(readlink "$link_path")" == "$link_target" ]]; then
            return 0
        fi
        unlink "$link_path"
    elif [[ -e "$link_path" ]]; then
        echo "embed-python.sh: refusing to replace a non-symlink: $link_path" >&2
        exit 1
    fi
    ln -s "$link_target" "$link_path"
}

# Keep both the stable distribution name and executable path relative so
# copying RuntimeBridge/python to another directory preserves execution.
replace_relative_link "$STABLE_DIST_LINK" "$DIST_NAME"
replace_relative_link "$STABLE_BIN_LINK" "$DIST_NAME/bin"

# Keep the tracked source of the dependency contract beside RuntimeBridge and
# copy it into the ignored runtime tree as provenance for the generated bundle.
cp "$RUNTIME_REQUIREMENTS" "$RUNTIME_REQUIREMENTS_PROVENANCE"

PYTHON="$PYTHON_ROOT/bin/python$PYTHON_VERSION"
if [[ ! -x "$PYTHON" ]]; then
    echo "embed-python.sh: stable interpreter path is not executable: $PYTHON" >&2
    exit 1
fi

echo "[Orbit] installing RuntimeBridge runtime requirements into the standalone interpreter"
"$UV" pip install \
    --system \
    --break-system-packages \
    --python "$PYTHON" \
    --no-cache \
    --only-binary=:all: \
    --requirement "$RUNTIME_REQUIREMENTS"

if "$PYTHON" -c 'import grpc_tools' >/dev/null 2>&1; then
    echo "embed-python.sh: grpcio-tools must remain outside the bundled runtime" >&2
    exit 1
fi

echo "[Orbit] validating standalone imports"
PYTHONPATH="$RUNTIME_ROOT/generated" "$PYTHON" - <<'PY'
import grpc
import google.protobuf
import emulator_controller_pb2
import emulator_controller_pb2_grpc

print(f"grpcio={grpc.__version__}")
print(f"protobuf={google.protobuf.__version__}")
print(f"generated={emulator_controller_pb2.__file__}")
print(f"generated_grpc={emulator_controller_pb2_grpc.__file__}")
PY

if ! command -v otool >/dev/null 2>&1; then
    echo "embed-python.sh: otool is required for Mach-O dependency validation" >&2
    exit 2
fi

echo "[Orbit] checking bundled Mach-O dependencies"
MACHO_COUNT=0
while IFS= read -r -d '' macho; do
    description="$(file "$macho")"
    if [[ "$description" != *Mach-O* ]]; then
        continue
    fi
    MACHO_COUNT=$((MACHO_COUNT + 1))
    dependencies="$(otool -L "$macho")"
    if printf '%s\n' "$dependencies" | grep -Eq '/opt/homebrew|/Cellar/|/usr/local/(opt|Cellar)/'; then
        echo "embed-python.sh: host dependency found in $macho" >&2
        printf '%s\n' "$dependencies" >&2
        exit 1
    fi
done < <(find "$PYTHON_ROOT" -type f -print0)
if (( MACHO_COUNT == 0 )); then
    echo "embed-python.sh: no Mach-O files were found under $PYTHON_ROOT" >&2
    exit 1
fi

echo "[Orbit] checking relative symlinks"
while IFS= read -r -d '' symlink; do
    target="$(readlink "$symlink")"
    if [[ "$target" == /* ]]; then
        echo "embed-python.sh: absolute symlink is not relocatable: $symlink -> $target" >&2
        exit 1
    fi
done < <(find "$PYTHON_ROOT" -type l -print0)

echo "[Orbit] testing after relocation to a temporary directory"
RELOCATION_ROOT="$(mktemp -d /tmp/orbit-python-relocation.XXXXXX)"
RELOCATED_RUNTIME="$RELOCATION_ROOT/RuntimeBridge"
mkdir -p "$RELOCATED_RUNTIME"
/usr/bin/ditto "$PYTHON_ROOT" "$RELOCATED_RUNTIME/python"
/usr/bin/ditto "$RUNTIME_ROOT/generated" "$RELOCATED_RUNTIME/generated"
/usr/bin/ditto "$RUNTIME_ROOT/runtime_bridge.py" "$RELOCATED_RUNTIME/runtime_bridge.py"
RELOCATED_PYTHON="$RELOCATED_RUNTIME/python/bin/python$PYTHON_VERSION"
if [[ ! -x "$RELOCATED_PYTHON" ]]; then
    echo "embed-python.sh: relocated interpreter is not executable: $RELOCATED_PYTHON" >&2
    exit 1
fi
PYTHONPATH="$RELOCATED_RUNTIME/generated" "$RELOCATED_PYTHON" - <<'PY'
import grpc
import google.protobuf
import emulator_controller_pb2
import emulator_controller_pb2_grpc

assert grpc.__version__ == "1.76.0"
assert google.protobuf.__version__ == "6.33.6"
assert emulator_controller_pb2.DESCRIPTOR is not None
assert emulator_controller_pb2_grpc is not None
print("relocation-imports=passed")
PY

LICENSE_DIR="$PYTHON_ROOT/licenses"
mkdir -p "$LICENSE_DIR"
LICENSE_URL="https://raw.githubusercontent.com/astral-sh/python-build-standalone/main/LICENSE"
curl --fail --location --silent --show-error "$LICENSE_URL" \
    -o "$LICENSE_DIR/python-build-standalone-LICENSE.txt"

PYTHON_VERSION_FULL="$("$PYTHON" -c 'import platform; print(platform.python_version())')"
GRPC_VERSION_FULL="$("$PYTHON" -c 'import grpc; print(grpc.__version__)')"
PROTOBUF_VERSION_FULL="$("$PYTHON" -c 'import google.protobuf; print(google.protobuf.__version__)')"
BUILD_ID="$(cat "$DIST_DIR/BUILD")"
cat > "$PYTHON_ROOT/README.md" <<EOF
# Orbit RuntimeBridge Python runtime

This directory contains the macOS arm64 CPython runtime downloaded through
uv from Astral's python-build-standalone distribution, plus the RuntimeBridge
runtime dependencies. It is intended to remain relocatable inside the Orbit
app bundle.

- Python: $PYTHON_VERSION_FULL
- Distribution: $DIST_NAME
- python-build-standalone build: $BUILD_ID
- grpcio: $GRPC_VERSION_FULL
- protobuf: $PROTOBUF_VERSION_FULL
- Runtime interpreter: bin/python$PYTHON_VERSION
- Pinned runtime requirements: ../runtime-requirements.txt (copied here for provenance)
- Distribution source: https://github.com/astral-sh/python-build-standalone
- Runtime license: licenses/python-build-standalone-LICENSE.txt
- Python license: cpython-*/lib/python*/LICENSE.txt
- Dependency licenses: the *.dist-info/LICENSE* files under bundled
  site-packages.

grpcio-tools and uv are kept in the project-local bootstrap environment for
development/protobuf generation and are not runtime dependencies here.
EOF

echo "[Orbit] standalone runtime ready"
echo "[Orbit] python=$PYTHON"
echo "[Orbit] distribution=$DIST_NAME"
echo "[Orbit] size=$(du -sh "$PYTHON_ROOT" | awk '{print $1}')"
echo "[Orbit] relocation=$RELOCATION_ROOT"
