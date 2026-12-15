#!/bin/zsh
set -eu
before=${1:?Baseline KaitoKit package}/Sources/KaitoKit
after=${2:?Candidate KaitoKit package}/Sources/KaitoKit
output=${3:?Probe executable}
scratch=$(mktemp -d)
sed 's/Deflate64Decompressor/OriginalDeflate64Decompressor/g' \
    "$before/Codecs/Deflate64Decompressor.swift" > "$scratch/Original.swift"
swiftc -O -swift-version 6 -whole-module-optimization \
    "$after"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget}.swift \
    "$after"/Codecs/{Decompressor,LZWindowCopy,Deflate64Decompressor}.swift \
    "$scratch/Original.swift" "${0:h}"/{Deflate64Probe,ReadBenchmark}.swift -o "$output"
