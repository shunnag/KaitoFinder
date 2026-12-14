import Foundation

let factories: [(String, DecoderFactory)] = [
    ("base", { try OriginalLZHUFDecoder(source: $1, offset: 0, compressedSize: $1.length, uncompressedSize: $2, limits: ReadLimits()) }),
    ("candidate", { try LZHUFDecoder(source: $1, offset: 0, compressedSize: $1.length, uncompressedSize: $2, limits: ReadLimits()) }),
]
try measureLegacyLHA(directory: "lh1", methods: ["lh1"], factories: factories)
