#!/bin/zsh
set -eu
before=${1:?Baseline GyoshukuKit package}
after=${2:?Candidate GyoshukuKit package}
output=${3:?Probe executable}
scratch=$(mktemp -d)
extract() {
    sed -n '/^final class SevenZipFilterEncoder {/,/^}/p' "$1/Sources/GyoshukuKit/SevenZip/SevenZipWriteFilter.swift"
}
{
    echo 'import Foundation'
    sed -n '/^enum SevenZipWriteFilter:/,/^    case /p' "$after/Sources/GyoshukuKit/SevenZip/SevenZipWriteFilter.swift"
    echo '}'
    extract "$before" | sed 's/SevenZipFilterEncoder/OriginalSevenZipFilterEncoder/g'
    extract "$after"
} > "$scratch/Encoders.swift"
swiftc -O -swift-version 6 -whole-module-optimization "${@:4}" "$scratch/Encoders.swift" \
    "${0:h}/FilterEncoderProbe.swift" -o "$output"
