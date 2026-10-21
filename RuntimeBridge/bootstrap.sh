#!/bin/sh
set -eu

# Build the bridge in a private, reproducible environment. This script is
# intentionally relative to its own directory so it can be run from Xcode,
# SwiftPM, or a checkout shell without changing global Python state.
ROOT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PYTHON_BIN=${PYTHON_BIN:-python3}
VENV_DIR="$ROOT_DIR/.runtime-venv"

if [ ! -x "$VENV_DIR/bin/python" ]; then
    "$PYTHON_BIN" -m venv "$VENV_DIR"
fi

"$VENV_DIR/bin/python" -m pip install --upgrade pip
"$VENV_DIR/bin/python" -m pip install -r "$ROOT_DIR/requirements.txt"
"$VENV_DIR/bin/python" "$ROOT_DIR/generate_stubs.py"
printf '%s\n' "RuntimeBridge ready: $VENV_DIR/bin/python"
