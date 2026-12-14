import Foundation

print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
for filename in CommandLine.arguments.dropFirst() {
    let path = URL(fileURLWithPath: filename)
    let archive = try Data(contentsOf: path)
    let expected = try Data(contentsOf: path.deletingPathExtension().appendingPathExtension("bin"))
    precondition(archive[22] == 0x74 && archive[12] == 13 && archive[13] == 0)
    let start = 20 + Int(archive[25]) + Int(archive[26]) * 256
    let packed = archive.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 27, as: UInt32.self))) }
    let size = archive.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 31, as: UInt32.self))) }
    let version = archive[44], method = archive[45]
    precondition(size == expected.count && (version == 15 || version == 20))
    let dictionary: UInt64 = 65536 << ((archive[23] >> 5) & 7)
    let source = DataByteSource(Data(archive[start..<(start + packed)]))
    let factories: [(String, DecoderFactory)] = [
        ("base", { _, source, size in
            if version == 15 {
                return try OriginalRAR15Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: size,
                    unpackVersion: version, method: method, dictionarySize: dictionary, isSolid: false, limits: ReadLimits())
            }
            return try OriginalRAR20Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: size,
                unpackVersion: version, method: method, dictionarySize: dictionary, isSolid: false, limits: ReadLimits())
        }),
        ("candidate", { _, source, size in
            if version == 15 {
                return try RAR15Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: size,
                    unpackVersion: version, method: method, dictionarySize: dictionary, isSolid: false, limits: ReadLimits())
            }
            return try RAR20Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: size,
                unpackVersion: version, method: method, dictionarySize: dictionary, isSolid: false, limits: ReadLimits())
        }),
    ]
    try measureReads(path: path, method: "RAR\(version)", bytes: expected, source: source, factories: factories)
}
