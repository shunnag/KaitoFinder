#!/bin/sh
set -eu
source=${1:?GyoshukuKit package}/Sources/GyoshukuKit
output=${2:?Executable path}
scratch=$(mktemp -d)
cp "$(dirname "$0")/LZFSEProbe.swift" "$scratch/main.swift"
swiftc -O -swift-version 6 -whole-module-optimization \
    "$source/Support/IOChunk.swift" "$source/Compression/AppleCompressionStreamEncoder.swift" \
    "$scratch/main.swift" -o "$output"
