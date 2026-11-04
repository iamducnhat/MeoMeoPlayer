#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT"

python3 "$ROOT/Scripts/check-macos-ui-policy.py"

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "run-tests.sh: macOS is required by the package platform declaration" >&2
    exit 2
fi
if [[ ! -f "$ROOT/Package.swift" ]]; then
    echo "run-tests.sh: Package.swift is missing" >&2
    exit 2
fi

SWIFT_BIN="$(/usr/bin/xcrun --find swift)"
if [[ ! -x "$SWIFT_BIN" ]]; then
    echo "run-tests.sh: xcrun did not return an executable Swift toolchain" >&2
    exit 2
fi

FILTER_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --filter)
            if [[ $# -lt 2 ]]; then
                echo "run-tests.sh: --filter requires a test name or pattern" >&2
                exit 2
            fi
            FILTER_ARGS+=(--filter "$2")
            shift 2
            ;;
        -h|--help)
            cat <<'EOF'
Usage: Scripts/run-tests.sh [--filter <test-name-or-pattern>]

Run the Swift Package test target with the Xcode-selected Swift toolchain.
EOF
            exit 0
            ;;
        *)
            echo "run-tests.sh: unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

SWIFT_SCRATCH_DIR="${MEOMEOPLAYER_SWIFT_BUILD_DIR:-$HOME/Library/Developer/MeoMeoPlayer/SwiftProductBuild}"
echo "[MeoMeoPlayer] running SwiftPM tests"
TEST_ARGS=(test --build-system native --jobs 2 --scratch-path "$SWIFT_SCRATCH_DIR" --configuration debug)
if [[ ${#FILTER_ARGS[@]} -gt 0 ]]; then
    TEST_ARGS+=("${FILTER_ARGS[@]}")
fi
"$SWIFT_BIN" "${TEST_ARGS[@]}"
echo "[MeoMeoPlayer] tests passed"
