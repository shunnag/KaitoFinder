#!/bin/sh
set -eu
root=${1:?Parent directory containing KaitoKit and GyoshukuKit}
output=${2:?Output executable}
package="$root/GyoshukuKit"
swift build --package-path "$package" -c release --target GyoshukuKit -j 8
products=$(swift build --package-path "$package" -c release --show-bin-path)
swiftc -O -swift-version 6 -target arm64-apple-macosx26.0 \
    -I "$products" -I "$root/KaitoKit/Sources/CBzip2" -I "$package/Sources/CGyoshukuBzip2" \
    "$(dirname "$0")/CodecProbe.swift" "$products/KaitoKit.o" "$products/GyoshukuKit.o" \
    -lz -lbz2 -o "$output"
