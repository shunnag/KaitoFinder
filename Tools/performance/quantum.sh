#!/bin/zsh
set -eu
before=${1:?Baseline package}/Sources/KaitoKit
after=${2:?Candidate package}/Sources/KaitoKit
output=${3:?Probe executable}
scratch=$(mktemp -d)
sed -E 's/QuantumDecoder/OriginalQuantumDecoder/g' "$before"/Formats/Cab/QuantumDecoder.swift > "$scratch/Original.swift"
swiftc -O -swift-version 6 -whole-module-optimization "${@:4}" \
    "$after"/Core/{Checked,KaitoError}.swift "$after"/Codecs/LZWindowCopy.swift \
    "$after"/Formats/Cab/QuantumDecoder.swift "$scratch/Original.swift" "${0:h}"/QuantumProbe.swift -o "$output"
