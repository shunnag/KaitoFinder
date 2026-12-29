#!/bin/zsh
set -eu
before=${1:?Baseline KaitoKit package}/Sources/KaitoKit
after=${2:?Candidate KaitoKit package}/Sources/KaitoKit
output=${3:?Probe executable}
scratch=$(mktemp -d)
sed -E 's/(SnappyFrameDecompressor|SnappyBlockDecoder)/Original\1/g' \
    "$before/Codecs/Snappy/SnappyFrameDecompressor.swift" > "$scratch/Original.swift"
swiftc -O -swift-version 6 -whole-module-optimization -I "$after"/../CBzip2 "${@:4}" \
    "$after"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ByteFields,Cancellation,CPUFeatures,CRC32C,ParallelDecodeMemoryBudget,CPUTopology,LeafDecodePool}.swift \
    "$after"/Codecs/{Decompressor,LZWindowCopy,Snappy/SnappyFrameDecompressor}.swift \
    "$scratch/Original.swift" "${0:h}"/{SnappyProbe,ReadBenchmark}.swift -o "$output"
