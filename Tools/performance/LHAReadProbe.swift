import Foundation

let factories: [(String, DecoderFactory)] = [
    ("base", { try OriginalStaticHuffmanDecoder(method: $0, source: $1, offset: 0, compressedSize: $1.length, uncompressedSize: $2, limits: ReadLimits()) }),
    ("candidate", { try LHAStaticHuffmanDecoder(method: $0, source: $1, offset: 0, compressedSize: $1.length, uncompressedSize: $2, limits: ReadLimits()) }),
]
print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
for filename in CommandLine.arguments.dropFirst() {
    let path = URL(fileURLWithPath: filename)
    let bytes = try Data(contentsOf: path)
    for method: LHACompressionMethod in [.lh5, .lh7, .lh6] {
        let source = DataByteSource(try Original.encode(bytes, configuration: .init(method: method, level: 6)))
        try measureReads(path: path, method: String(describing: method), bytes: bytes, source: source, factories: factories)
    }
}
