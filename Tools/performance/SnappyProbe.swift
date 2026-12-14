import Foundation

@main
struct SnappyProbe {
    static func main() throws {
        print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
        let factories: [(String, DecoderFactory)] = [
            ("base", { _, source, _ in try OriginalSnappyFrameDecompressor(source: source, limits: ReadLimits()) }),
            ("candidate", { _, source, _ in try SnappyFrameDecompressor(source: source, limits: ReadLimits()) }),
        ]
        for filename in CommandLine.arguments.dropFirst() {
            let path = URL(fileURLWithPath: filename)
            let bytes = try Data(contentsOf: path)
            let source = DataByteSource(try Data(contentsOf: path.deletingPathExtension().appendingPathExtension("sz")))
            try measureReads(path: path, method: "snappy", bytes: bytes, source: source, factories: factories)
        }
    }
}
