#!/bin/zsh
set -eu
before=${1:?Baseline KaitoKit package}/Sources/KaitoKit
after=${2:?Candidate KaitoKit package}/Sources/KaitoKit
data=${3:?Directory from make_rar_legacy.py}
scratch=$(mktemp -d)
for unit in Core/BitReader Codecs/RAR/RAR{15,20}Decoder; do
    sed -E 's/(RAR15Decoder|RAR20Decoder|RAR20HuffmanTable|MSBFirstBitReader|LSBFirstBitReader)/Original\1/g' \
        "$before/$unit.swift" > "$scratch/Original${unit:t}.swift"
done
cp "${0:h}/RARLegacyProbe.swift" "$scratch/main.swift"
swiftc -O -swift-version 6 -whole-module-optimization \
    "$after"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget,BitReader}.swift \
    "$after"/Codecs/{Decompressor,LZWindowCopy,RAR/RAR15Decoder,RAR/RAR20Decoder}.swift \
    "$scratch"/*.swift "${0:h}/ReadBenchmark.swift" -o "$scratch/probe"
"$scratch/probe" "$data"/*.rar
