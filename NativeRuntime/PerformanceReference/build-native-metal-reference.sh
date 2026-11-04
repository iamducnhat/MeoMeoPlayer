#!/bin/zsh
set -euo pipefail

scriptDirectory="$(cd "$(dirname "$0")" && pwd)"
outputDirectory="$HOME/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/NativeReference"
outputBinary="$outputDirectory/NativeMetalReference"

mkdir -p "$outputDirectory"
xcrun --sdk macosx swiftc \
  -target arm64-apple-macos27.0 \
  -parse-as-library \
  -O \
  -framework Foundation \
  -framework AppKit \
  -framework Metal \
  -framework MetalKit \
  "$scriptDirectory/NativeMetalReference.swift" \
  -o "$outputBinary"

echo "$outputBinary"
