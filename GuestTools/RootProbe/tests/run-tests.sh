#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source_dir="$(cd "$script_dir/../src/dev/meomeoplayer/rootprobe" && pwd)"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/meomeo-root-probe-tests.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

command -v javac >/dev/null 2>&1 || {
    echo "javac is required" >&2
    exit 2
}

javac \
    -source 8 \
    -target 8 \
    -Xlint:-options \
    -d "$work_dir" \
    "$source_dir/OwnCanaryCommand.java" \
    "$source_dir/CompanionCanaryCommand.java" \
    "$source_dir/MemoryProbeOutput.java" \
    "$source_dir/BoundedCommandOutput.java" \
    "$source_dir/CommandTimeoutClassifier.java" \
    "$source_dir/CommandCleanupStatus.java" \
    "$script_dir/OwnCanaryCommandTest.java" \
    "$script_dir/CompanionCanaryCommandTest.java" \
    "$script_dir/MemoryProbeOutputTest.java" \
    "$script_dir/BoundedCommandOutputTest.java" \
    "$script_dir/CommandTimeoutClassifierTest.java" \
    "$script_dir/CommandCleanupStatusTest.java"

java -cp "$work_dir" dev.meomeoplayer.rootprobe.OwnCanaryCommandTest
java -cp "$work_dir" dev.meomeoplayer.rootprobe.CompanionCanaryCommandTest
java -cp "$work_dir" dev.meomeoplayer.rootprobe.MemoryProbeOutputTest
java -cp "$work_dir" dev.meomeoplayer.rootprobe.BoundedCommandOutputTest
java -cp "$work_dir" dev.meomeoplayer.rootprobe.CommandTimeoutClassifierTest
java -cp "$work_dir" dev.meomeoplayer.rootprobe.CommandCleanupStatusTest
