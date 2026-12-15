import Foundation

@main
struct RAR29Probe {
    static func main() throws {
        print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
        let archives = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        for filename in CommandLine.arguments.dropFirst(2) {
            let path = URL(fileURLWithPath: filename)
            let input = try Data(contentsOf: path)
            let archive = try Data(contentsOf: archives.appendingPathComponent(path.deletingPathExtension().lastPathComponent + ".rar"))
            precondition(archive.count > 52 && archive.prefix(7).elementsEqual([82, 97, 114, 33, 26, 7, 0]))
            precondition(archive[9] == 0x73 && archive[12..<14].elementsEqual([13, 0]))
            precondition(archive[22] == 0x74 && archive[23] & 0xe0 == 0x80 && archive[44] == 29 && archive[45] == 0x33)
            let start = 20 + Int(archive[25]) + 256 * Int(archive[26])
            let length = archive.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 27, as: UInt32.self).littleEndian) }
            precondition(start + length + 7 == archive.count && archive[archive.count - 5] == 0x7b)
            let source = DataByteSource(Data(archive[start..<(start + length)]))
            let factories: [(String, DecoderFactory)] = [
                ("base", { _, source, size in
                    try OriginalRAR29Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: size,
                                             unpackVersion: 29, method: 0x33, dictionarySize: 1 << 20, isSolid: false, limits: ReadLimits())
                }),
                ("candidate", { _, source, size in
                    try RAR29Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: size,
                                     unpackVersion: 29, method: 0x33, dictionarySize: 1 << 20, isSolid: false, limits: ReadLimits())
                }),
            ]
            try measureReads(path: path, method: "rar29", bytes: input, source: source, factories: factories)
        }
    }
}
