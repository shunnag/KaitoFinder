import Foundation

let factories: [(String, DecoderFactory)] = [
    ("base", { try OriginalArcDecoder(source: $1, offset: 0, compressedSize: $1.length, uncompressedSize: $2, method: $0, limits: ReadLimits()) }),
    ("candidate", { try LArcDecoder(source: $1, offset: 0, compressedSize: $1.length, uncompressedSize: $2, method: $0, limits: ReadLimits()) }),
]
try measureLegacyLHA(directory: "larc", methods: ["lzs", "lz5"], factories: factories)
