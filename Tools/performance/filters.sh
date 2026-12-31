#!/bin/zsh
set -eu
before=${1:?Baseline package}/Sources/KaitoKit/Codecs/SevenZipFilters
after=${2:?Candidate package}/Sources/KaitoKit
output=${3:?Probe executable}
scratch=$(mktemp -d)
for filter in BCJFilterDecompressor SwapFilterDecompressor BCJ2Decompressor; do
    sed -E -e '/^enum SevenZipBranchFilter/,/^}/d' \
        -e 's/(BCJFilterDecompressor|SwapFilterDecompressor|BCJ2Decompressor|FilterByteInput|SevenZipFilterBuffer)/Original\1/g' \
        "$before/$filter.swift"
    echo
done > "$scratch/Original.swift"
swiftc -O -swift-version 6 -whole-module-optimization "${@:4}" \
    "$after"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ByteFields,Cancellation,DecompressorExactRead,ParallelDecodeMemoryBudget,CPUTopology,LeafDecodePool}.swift \
    "$after"/Codecs/{Decompressor,CopyDecompressor,SevenZipFilters/{BCJFilterDecompressor,SwapFilterDecompressor,BCJ2Decompressor}}.swift \
    "$scratch/Original.swift" "${0:h}"/{FilterProbe,ReadBenchmark}.swift -o "$output"
