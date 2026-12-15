import Foundation

@main
struct RAR5Probe {
    static func main() throws {
        print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
        for filename in CommandLine.arguments.dropFirst() {
            let path = URL(fileURLWithPath: filename)
            let input = try Data(contentsOf: path)
            let archive = try Data(contentsOf: path.deletingPathExtension().appendingPathExtension("rar"))
            precondition(archive.count > 40 && archive.prefix(8).elementsEqual([82, 97, 114, 33, 26, 7, 1, 0]))
            precondition(archive[12..<16].elementsEqual([3, 1, 4, 0]) && archive[20] < 128)
            precondition(archive[21..<23].elementsEqual([2, 3]) && archive[23] < 128)
            precondition(archive.suffix(4).elementsEqual([3, 5, 4, 0]))
            let start = 21 + Int(archive[20])
            let length = archive[24..<29].enumerated().reduce(0) { $0 | (Int($1.element & 127) << ($1.offset * 7)) }
            precondition(start + length + 8 == archive.count)
            let source = DataByteSource(Data(archive[start..<(start + length)]))
            for threads in [1, 8] {
                let factories: [(String, DecoderFactory)] = [
                    ("base", { _, source, size in
                        try OriginalRAR5Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: size,
                                                dictionarySize: 1 << 20, limits: ReadLimits(), decodeThreads: threads)
                    }),
                    ("candidate", { _, source, size in
                        try RAR5Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: size,
                                        dictionarySize: 1 << 20, limits: ReadLimits(), decodeThreads: threads)
                    }),
                ]
                try measureReads(path: path, method: "rar5-\(threads)", bytes: input, source: source, factories: factories)
            }
        }
    }
}
