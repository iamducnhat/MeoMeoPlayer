#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
source_dir="$script_dir/../src/dev/meomeoplayer/ui"
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/meomeoui-geometry.XXXXXX")

javac -source 8 -target 8 -Xlint:-options -d "$work_dir" \
    "$source_dir/MeoMeoCornerGeometry.java" \
    "$source_dir/MeoMeoColorMath.java" \
    "$source_dir/MeoMeoDesignTokens.java" \
    "$source_dir/MeoMeoIconMetrics.java" \
    "$script_dir/MeoMeoCornerGeometryTest.java" \
    "$script_dir/MeoMeoColorMathTest.java"
java -cp "$work_dir" dev.meomeoplayer.ui.MeoMeoCornerGeometryTest
java -cp "$work_dir" dev.meomeoplayer.ui.MeoMeoColorMathTest
