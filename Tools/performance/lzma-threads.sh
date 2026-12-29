#!/bin/zsh
set -eu
library=${1:?GyoshukuKit}/Sources/GyoshukuKit
output=${2:?Output executable}
swiftc -swift-version 6 -O -whole-module-optimization -target arm64-apple-macosx26.0 \
  "$library"/Support/{CallerQoS,Data+LittleEndian}.swift \
  "$library"/Compression/LZMA/LZMA{2Encoder,Encoder*,MatchFinder*,RangeEncoder}.swift \
  "${0:h}/LZMAThreadProbe.swift" -o "$output"
