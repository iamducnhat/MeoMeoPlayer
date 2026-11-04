#!/bin/zsh
# Build the small project-owned Hypervisor.framework ARM64 bring-up CLI.
# This script intentionally never starts an Android SDK emulator or touches
# an AVD/MuMu instance.  Pass --run to execute only the <=16 MiB bare-metal
# selftest guest and write its JSON report.

set -euo pipefail

ROOT_DIR="${0:A:h}/.."
BUILD_DIR="${NATIVE_HVF_BUILD_DIR:-$ROOT_DIR/.build/native-hvf}"
REPORT_PATH="$BUILD_DIR/native-hvf-report.json"
RUN_TEST=false

if [[ -z "${DEVELOPER_DIR:-}" && -d "/Applications/Xcode-beta.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer"
fi

while (( $# > 0 )); do
    case "$1" in
        --run)
            RUN_TEST=true
            shift
            ;;
        --report)
            if (( $# < 2 )); then
                print -u2 -- "build-native-hvf: --report requires a path"
                exit 2
            fi
            REPORT_PATH="$2"
            shift 2
            ;;
        --help|-h)
            print -- "Usage: Scripts/build-native-hvf.sh [--run] [--report PATH]"
            exit 0
            ;;
        *)
            print -u2 -- "build-native-hvf: unknown option: $1"
            exit 2
            ;;
    esac
done

mkdir -p "$BUILD_DIR"

CLANG=(xcrun clang)
CXX=(xcrun clang++)

"${CLANG[@]}" \
    -target aarch64-none-elf \
    -ffreestanding \
    -c "$ROOT_DIR/NativeRuntime/Hypervisor/guest_uart.S" \
    -o "$BUILD_DIR/guest_uart.o"

python3 "$ROOT_DIR/Scripts/extract-elf-text.py" \
    "$BUILD_DIR/guest_uart.o" \
    "$BUILD_DIR/guest_payload.bin"

"${CXX[@]}" \
    -std=c++20 \
    -Wall -Wextra -Wpedantic \
    -O2 \
    -mmacosx-version-min=14.0 \
    "$ROOT_DIR/NativeRuntime/Hypervisor/native_hvf.cpp" \
    -framework Hypervisor \
    -o "$BUILD_DIR/native-hvf-selftest"

codesign --force --sign - \
    --entitlements "$ROOT_DIR/NativeRuntime/Hypervisor/MeoMeoPlayer-Hypervisor.entitlements" \
    "$BUILD_DIR/native-hvf-selftest" >/dev/null
codesign --verify --strict "$BUILD_DIR/native-hvf-selftest"

print -- "Built $BUILD_DIR/native-hvf-selftest"
print -- "Payload $(wc -c < "$BUILD_DIR/guest_payload.bin" | tr -d ' ') bytes"
print -- "Hypervisor entitlement verified"

if [[ "$RUN_TEST" == true ]]; then
    mkdir -p "${REPORT_PATH:h}"
    "$BUILD_DIR/native-hvf-selftest" \
        --payload "$BUILD_DIR/guest_payload.bin" \
        --report "$REPORT_PATH"
    print -- "Report $REPORT_PATH"
fi
