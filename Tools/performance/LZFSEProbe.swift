private import Compression
import Foundation
import Synchronization

enum WriterError: Error {
    case invalidState, compression(Int32)
}

func encode(_ bytes: Data, mode: String, size: Int) throws -> Data {
    if mode == "baseline" {
        let encoder = try AppleCompressionStreamEncoder(algorithm: .lzfse)
        var packed = Data()
        for start in stride(from: 0, to: bytes.count, by: IOChunk.size) {
            try encoder.write(bytes[start..<min(start + IOChunk.size, bytes.count)]) { packed.append($0) }
        }
        try encoder.write(Data(), finish: true) { packed.append($0) }
        return packed
    }
    let count = (bytes.count + size - 1) / size
    let blocks = Mutex([Data](repeating: Data(), count: count))
    let end = Data("bvx$".utf8)
    DispatchQueue.concurrentPerform(iterations: count) { index in
        let start = index * size
        let block = bytes[start..<min(bytes.count, start + size)]
        var packed = Data()
        if mode == "stream" {
            let encoder = try! AppleCompressionStreamEncoder(algorithm: .lzfse)
            try! encoder.write(block, finish: true) { packed.append($0) }
        } else {
            packed = Data(count: block.count + 65536)
            let written = block.withUnsafeBytes { source in
                packed.withUnsafeMutableBytes { target in
                    compression_encode_buffer(target.baseAddress!.assumingMemoryBound(to: UInt8.self), target.count,
                                              source.baseAddress!.assumingMemoryBound(to: UInt8.self), source.count,
                                              nil, COMPRESSION_LZFSE)
                }
            }
            precondition(written > 0)
            packed.count = written
        }
        precondition(packed.suffix(end.count) == end)
        blocks.withLock { $0[index] = packed.dropLast(end.count) }
    }
    var result = Data()
    for block in blocks.withLock({ $0 }) { result.append(block) }
    result.append(end)
    return result
}

let methods = [("baseline", 0)] + [128, 256, 512, 1024, 2048].flatMap { size in
    [("stream", size * 1024), ("buffer", size * 1024)]
}
print("file\tbytes\tmode\tblock\tpacked\tmedianNS\trunsNS")
for filename in CommandLine.arguments.dropFirst() {
    let path = URL(fileURLWithPath: filename)
    let bytes = try Data(contentsOf: path)
    var times = [[UInt64]](repeating: [], count: methods.count)
    var sizes = [Int](repeating: 0, count: methods.count)
    var result = Data(count: bytes.count + 1)
    for turn in 0...8 {
        for index in methods.indices {
            let variant = (index + turn * 3) % methods.count
            let (mode, size) = methods[variant]
            let start = DispatchTime.now().uptimeNanoseconds
            let packed = try encode(bytes, mode: mode, size: size)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            result.resetBytes(in: 0..<result.count)
            let length = packed.withUnsafeBytes { source in
                result.withUnsafeMutableBytes { target in
                    compression_decode_buffer(target.baseAddress!.assumingMemoryBound(to: UInt8.self), target.count,
                                              source.baseAddress!.assumingMemoryBound(to: UInt8.self), source.count,
                                              nil, COMPRESSION_LZFSE)
                }
            }
            precondition(length == bytes.count && result.prefix(length) == bytes)
            if turn == 0 { sizes[variant] = packed.count } else {
                precondition(sizes[variant] == packed.count)
                times[variant].append(elapsed)
            }
        }
    }
    for (index, method) in methods.enumerated() {
        let sorted = times[index].sorted()
        let raw = times[index].map(String.init).joined(separator: ",")
        print("\(path.lastPathComponent)\t\(bytes.count)\t\(method.0)\t\(method.1)\t\(sizes[index])\t\((sorted[3] + sorted[4]) / 2)\t\(raw)")
    }
}
