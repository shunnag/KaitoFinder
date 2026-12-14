import Foundation

typealias LegacyFactory = (DataByteSource, UInt64, UInt8, UInt16) throws -> any Decompressor

let decoders: [(String, LegacyFactory)] = [
    ("base", { source, size, method, flags in
        switch method {
        case 1: return try OriginalShrinkDecompressor(source: source, offset: 0, compressedSize: source.length, expectedSize: size)
        case 2...5: return try OriginalReduceDecompressor(source: source, offset: 0, compressedSize: source.length, expectedSize: size, factor: Int(method) - 1)
        case 6: return try OriginalImplodeDecompressor(source: source, offset: 0, compressedSize: source.length, expectedSize: size, flags: flags)
        default: preconditionFailure()
        }
    }),
    ("candidate", { source, size, method, flags in
        switch method {
        case 1: return try ShrinkDecompressor(source: source, offset: 0, compressedSize: source.length, expectedSize: size)
        case 2...5: return try ReduceDecompressor(source: source, offset: 0, compressedSize: source.length, expectedSize: size, factor: Int(method) - 1)
        case 6: return try ImplodeDecompressor(source: source, offset: 0, compressedSize: source.length, expectedSize: size, flags: flags)
        default: preconditionFailure()
        }
    }),
]

print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
let original = URL(fileURLWithPath: CommandLine.arguments[1])
for filename in CommandLine.arguments.dropFirst(2) {
    let path = URL(fileURLWithPath: filename)
    let archive = try Data(contentsOf: path)
    let method = archive[8]
    let flags = UInt16(archive[6])
    let label = String(path.deletingPathExtension().lastPathComponent.split(separator: "-").last!)
    let packed = archive.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 18, as: UInt32.self))) }
    let size = archive.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 22, as: UInt32.self))) }
    let start = 30 + Int(archive[26])
    precondition(archive[27...29].allSatisfy { $0 == 0 })
    let name = String(decoding: archive[30..<start], as: UTF8.self)
    precondition(!name.contains("/") && name.hasSuffix(".bin"))
    let bytes = try Data(contentsOf: original.appendingPathComponent(name)).prefix(size)
    let source = DataByteSource(Data(archive[start..<(start + packed)]))
    let factories: [(String, DecoderFactory)] = decoders.map { label, factory in
        (label, { _, source, size in try factory(source, size, method, flags) })
    }
    try measureReads(path: path, method: label, bytes: bytes, source: source, factories: factories)
}
