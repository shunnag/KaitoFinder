import Foundation

print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
for filename in CommandLine.arguments.dropFirst() {
    let path = URL(fileURLWithPath: filename)
    let original = path.deletingPathExtension()
    let bytes = try Data(contentsOf: original)
    let coded = try Data(contentsOf: path)
    precondition(coded.count >= 18 && coded[5..<13].allSatisfy { $0 == 255 })
    let properties = Array(coded.prefix(5))
    let source = DataByteSource(Data(coded.dropFirst(13)))
    let factories: [(String, DecoderFactory)] = [
        ("base", { try OriginalLZMADecoder(source: $1, offset: 0, compressedSize: $1.length,
            properties: properties, expectedSize: nil, dictionarySizeLimit: 128 << 20, outputSizeHint: $2) }),
        ("candidate", { try LZMADecoder(source: $1, offset: 0, compressedSize: $1.length,
            properties: properties, expectedSize: nil, dictionarySizeLimit: 128 << 20, outputSizeHint: $2) }),
    ]
    try measureReads(path: original, method: "lzma", bytes: bytes, source: source, factories: factories)
}
