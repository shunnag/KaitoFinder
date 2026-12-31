#!/bin/zsh
set -eu
before=${1:?Baseline KaitoKit package}/Sources/KaitoKit
after=${2:?Candidate KaitoKit package}/Sources/KaitoKit
output=${3:?Probe executable}
scratch=$(mktemp -d)
sed -E 's/(RAR5Decoder|RAR5HuffmanTable|RAR5RawBitReader|RARLiteralRun|copyMatchWithinWindow)/Original\1/g' \
    "$before/Codecs/RAR/RAR5Decoder.swift" > "$scratch/Original.swift"
swiftc -O -swift-version 6 -whole-module-optimization \
    "$after"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget,CPUTopology,LeafDecodePool,CRC32}.swift \
    "$after"/Codecs/{Decompressor,LZWindowCopy,RAR/RARStandardFilters,RAR/RAR5Decoder}.swift \
    "$scratch/Original.swift" "${0:h}"/{RAR5Probe,ReadBenchmark}.swift -lz -o "$output"
