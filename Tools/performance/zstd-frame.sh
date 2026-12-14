#!/bin/sh
set -eu
src=${1:?Path to GyoshukuKit}/Sources/GyoshukuKit
output=${2:?Output executable}
codec=$src/Compression/Zstd
swiftc -O -whole-module-optimization -swift-version 6 -target arm64-apple-macosx26.0 \
    "$(dirname "$0")/ZstdFrameProbe.swift" "$src/API/WriterError.swift" \
    "$codec"/ZstdBitWriter.swift "$codec"/ZstdEncoderProperties.swift "$codec"/ZstdFSEEncoder.swift \
    "$codec"/ZstdFrameEncoder.swift "$codec"/ZstdHuffmanEncoder.swift "$codec"/ZstdMatchFinder.swift \
    "$codec"/ZstdParser.swift "$codec"/ZstdSequences.swift "$codec"/ZstdXXH64.swift -o "$output"
