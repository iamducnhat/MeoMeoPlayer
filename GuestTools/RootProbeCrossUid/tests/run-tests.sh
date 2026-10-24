#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source_dir="$(cd "$script_dir/../src/common/dev/meomeoplayer/rootprobecrossuid" && pwd)"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-root-cross-uid-tests.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

command -v javac >/dev/null 2>&1 || { echo "javac is required" >&2; exit 2; }
javac -source 8 -target 8 -Xlint:-options -d "$work_dir" \
    "$source_dir/CrossUidBinding.java" \
    "$source_dir/CrossUidCanaryCommand.java" \
    "$script_dir/CrossUidBindingTest.java" \
    "$script_dir/CrossUidCanaryCommandTest.java"
java -cp "$work_dir" dev.meomeoplayer.rootprobecrossuid.CrossUidBindingTest
java -cp "$work_dir" dev.meomeoplayer.rootprobecrossuid.CrossUidCanaryCommandTest
python3 "$script_dir/test_runner.py"
echo "RootProbeCrossUid host tests passed"
