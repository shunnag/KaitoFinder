#!/bin/zsh
set -eu
before=${1:?Baseline KaitoKit package}/Sources/KaitoKit
after=${2:?Candidate KaitoKit package}/Sources/KaitoKit
output=${3:?Probe executable}
scratch=$(mktemp -d)
sed -E 's/(LZX(BitReader|HuffmanTable|Decoder)|XpressHuffmanDecoder)/Original\1/g' \
    "$before"/Codecs/{Xpress,LZX}/*.swift > "$scratch/Original.swift"
swiftc -O -swift-version 6 -whole-module-optimization "${@:4}" \
    "$after"/Core/{Checked,KaitoError}.swift "$after"/Codecs/{LZWindowCopy.swift,LZX/*.swift,Xpress/*.swift} \
    "$scratch/Original.swift" "${0:h}"/WIMProbe.swift -o "$output"
