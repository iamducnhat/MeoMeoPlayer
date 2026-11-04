#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH= cd -- "$script_dir/../../.." && pwd)
developer_dir=${DEVELOPER_DIR:-/Applications/Xcode-beta.app/Contents/Developer}
sdk_path=$(DEVELOPER_DIR="$developer_dir" xcrun --sdk macosx --show-sdk-path)
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/meomeo-surface-transport-tests.XXXXXX")
trap 'rm -rf "$build_dir"' EXIT INT TERM

DEVELOPER_DIR="$developer_dir" xcrun clang \
    -std=c11 \
    -Wall \
    -Wextra \
    -Werror \
    -mmacosx-version-min=27.0 \
    -isysroot "$sdk_path" \
    -I "$script_dir/../include" \
    "$script_dir/../MeoMeoSurfaceTransport.c" \
    "$script_dir/MeoMeoSurfaceTransportTests.c" \
    -framework IOSurface \
    -framework CoreFoundation \
    -lbsm \
    -lproc \
    -o "$build_dir/MeoMeoSurfaceTransportTests"

exec "$build_dir/MeoMeoSurfaceTransportTests"
