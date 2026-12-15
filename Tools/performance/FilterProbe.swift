import Foundation

@main
struct FilterProbe {
    static func main() throws {
        print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
        for filename in CommandLine.arguments.dropFirst() {
            let path = URL(fileURLWithPath: filename)
            let bytes = Data(try Data(contentsOf: path).dropLast(3))
            let source = DataByteSource(bytes)
            let branches: [SevenZipBranchFilter] = [.x86, .arm, .armThumb, .arm64, .powerPC, .sparc, .ia64, .riscv]
            for filter in branches {
                try compare(path, String(describing: filter), source) { original, input, size in
                    if original {
                        return try OriginalBCJFilterDecompressor(input: input, filter: filter, startOffset: 0xfffffff0, expectedSize: size)
                    }
                    return try BCJFilterDecompressor(input: input, filter: filter, startOffset: 0xfffffff0, expectedSize: size)
                }
            }
            for width in [2, 4] {
                try compare(path, "swap\(width)", source) { original, input, size in
                    if original { return try OriginalSwapFilterDecompressor(input: input, width: width, expectedSize: size) }
                    return try SwapFilterDecompressor(input: input, width: width, expectedSize: size)
                }
            }
            let empty = DataByteSource(Data())
            let range = DataByteSource(rangeBytes(bytes))
            try compare(path, "bcj2", source) { original, input, size in
                if original {
                    return try OriginalBCJ2Decompressor(main: input, call: copy(empty), jump: copy(empty), range: copy(range), expectedSize: size)
                }
                return try BCJ2Decompressor(main: input, call: copy(empty), jump: copy(empty), range: copy(range), expectedSize: size)
            }
        }
    }

    static func rangeBytes(_ bytes: Data) -> Data {
        var probability = [UInt32](repeating: 1024, count: 258)
        var previous: UInt8 = 0
        var length = 5
        var range = UInt32.max
        for byte in bytes {
            defer { previous = byte }
            let index: Int
            if byte == 0xe8 { index = 2 + Int(previous) }
            else if byte == 0xe9 { index = 1 }
            else if previous == 15, byte >> 4 == 8 { index = 0 }
            else { continue }
            while range < 1 << 24 {
                length += 1
                range <<= 8
            }
            range = (range >> 11) * probability[index]
            probability[index] += (2048 - probability[index]) >> 5
        }
        return Data(count: length)
    }

    static func copy(_ source: DataByteSource) throws -> CopyDecompressor {
        try CopyDecompressor(source: source, offset: 0, compressedSize: source.length)
    }

    static func compare(_ path: URL, _ method: String, _ source: DataByteSource,
                        make: @escaping (Bool, CopyDecompressor, UInt64) throws -> any Decompressor) throws {
        let factories: [(String, DecoderFactory)] = [true, false].map { original in
            (original ? "base" : "candidate", { _, source, size in try make(original, copy(source), size) })
        }
        let decoder = try make(true, copy(source), source.length)
        var expected = Data(count: Int(source.length))
        try expected.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let count = try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[offset...]))
                precondition(count > 0)
                offset += count
            }
        }
        precondition(decoder.isFinished)
        try measureReads(path: path, method: method, bytes: expected, source: source, factories: factories)
    }
}
