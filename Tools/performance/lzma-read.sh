#!/bin/zsh
set -eu
before=${1:?Baseline KaitoKit package}/Sources/KaitoKit
after=${2:?Candidate KaitoKit package}/Sources/KaitoKit
output=${3:?Executable path}
scratch=$(mktemp -d)
sed -E 's/(LZMADecoder|copyLZMAMatchDirect|copyLZMAShortMatch)/Original\1/g' \
    "$before/Codecs/LZMA/LZMADecoder.swift" > "$scratch/OriginalLZMADecoder.swift"
cp "${0:h}/LZMAReadProbe.swift" "$scratch/main.swift"
swiftc -O -swift-version 6 -whole-module-optimization \
    "$after"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget,ByteReader}.swift \
    "$after"/Codecs/{Decompressor,LZMA/LZMAProperties,LZMA/LZMA2ChunkHeader,LZMA/LZMADecoder}.swift \
    "$scratch"/*.swift "${0:h}/ReadBenchmark.swift" -o "$output"
