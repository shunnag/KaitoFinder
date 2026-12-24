#!/bin/zsh
set -eu
before=${1:?Baseline KaitoKit package}/Sources/KaitoKit
after=${2:?Candidate KaitoKit package}/Sources/KaitoKit
output=${3:?Probe executable}
scratch=$(mktemp -d)
for unit in RAR29Decoder RAR3FilterToken; do
    sed -E 's/(RAR29Decoder|RAR29HuffmanTable|RAR3FilterToken|RARLiteralRun|copyMatchWithinWindow)/Original\1/g' \
        "$before/Codecs/RAR/$unit.swift" > "$scratch/Original$unit.swift"
done
{
    echo 'import Foundation'
    sed -n -e '/^enum RARLiteralRun/,/^}/p' -e '/^func copyMatchWithinWindow(/,$p' "$before/Codecs/RAR/RAR5Decoder.swift" | \
        sed -e 's/^enum RARLiteralRun/enum OriginalRARLiteralRun/' \
            -e 's/^func copyMatchWithinWindow/@inline(__always) func OriginalcopyMatchWithinWindow/'
} > "$scratch/OriginalRing.swift"
swiftc -O -swift-version 6 -whole-module-optimization \
    "$after"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget,CPUTopology,LeafDecodePool,CRC32}.swift \
    "$after"/Codecs/{Decompressor,LZWindowCopy,RAR/RARStandardFilters,RAR/RAR5Decoder,RAR/RAR29Decoder,RAR/RAR3FilterToken}.swift \
    -I "$after"/../CBzip2 "$after"/Codecs/PPMd/PPMdStateScan.swift \
    "$after"/Codecs/PPMd/VariantH/{PPMd7Model,PPMd7Suballocator,PPMd7RangeDecoding,RARPPMdRangeDecoder,SevenZipPPMdRangeDecoder}.swift \
    "$scratch"/*.swift "${0:h}"/{RAR29Probe,ReadBenchmark}.swift -lz -o "$output"
