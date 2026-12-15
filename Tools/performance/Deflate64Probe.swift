import Foundation

@main
struct Deflate64Probe {
    static func main() throws {
        let factories: [(String, DecoderFactory)] = [
            ("base", { _, source, size in
                try OriginalDeflate64Decompressor(source: source, offset: 0, compressedSize: source.length, expectedSize: size)
            }),
            ("candidate", { _, source, size in
                try Deflate64Decompressor(source: source, offset: 0, compressedSize: source.length, expectedSize: size)
            }),
        ]
        print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
        for filename in CommandLine.arguments.dropFirst() {
            let path = URL(fileURLWithPath: filename)
            let input = try Data(contentsOf: path)
            let archive = try Data(contentsOf: path.deletingPathExtension().appendingPathExtension("zip"))
            precondition(archive.count >= 30 && archive[6...9].elementsEqual([0, 0, 9, 0]))
            func word(_ offset: Int) -> Int { Int(archive[offset]) + Int(archive[offset + 1]) * 256 }
            let start = 30 + word(26) + word(28)
            let length = word(18) + word(20) * 65536
            precondition(start + length <= archive.count && input.count == word(22) + word(24) * 65536)
            let source = DataByteSource(Data(archive[start..<(start + length)]))
            try measureReads(path: path, method: "d64", bytes: input, source: source, factories: factories)
        }
    }
}
