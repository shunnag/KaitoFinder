import Foundation
@testable import KaitoKit

struct Vector: Decodable {
    let method: Int?
    let arguments: [String]?
    let name: String
    let inputHex: String?
    let outputHex: String?
    let expectedHex: String?
    let input: String?
    let output: String?
}

struct JPEGVectors: Decodable {
    let cases: [Vector]
}

func hex(_ text: String) -> Data {
    let bytes = Array(text.utf8)
    precondition(bytes.count.isMultiple(of: 2))
    return Data(stride(from: 0, to: bytes.count, by: 2).map { index in
        UInt8(String(decoding: bytes[index...index + 1], as: UTF8.self), radix: 16)!
    })
}

func benchmark(_ method: Int, _ name: String, _ packed: Data, _ expected: Data) throws {
    let source = DataByteSource(data: packed)
    let size = UInt64(expected.count)
    var buffer = Data(count: expected.count + 1)
    var times = [UInt64]()
    for run in 0...11 {
        buffer.resetBytes(in: 0..<buffer.count)
        let start = DispatchTime.now().uptimeNanoseconds
        let decoder: any Decompressor
        if method < 100 {
            decoder = try StuffItCodec.make(method: method, source: source, offset: 0, stored: source.length,
                                           size: size, limits: ReadLimits())
        } else {
            decoder = try StuffItXCodec.make(method: UInt64(method - 100), source: source,
                                            size: size, limits: ReadLimits())
        }
        let length = try buffer.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                let end = min(offset + 131_072, bytes.count)
                let read = try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[offset..<end]))
                if read == 0 { break }
                offset += read
            }
            return offset
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        precondition(length == expected.count && buffer.prefix(length) == expected, name)
        if run != 0 { times.append(elapsed) }
    }
    print(method, name, packed.count, expected.count, times.sorted()[times.count / 2],
          times.map(String.init).joined(separator: ","), separator: "\t")
}

let fixtures = URL(fileURLWithPath: CommandLine.arguments[1])
let parser = JSONDecoder()
parser.keyDecodingStrategy = .convertFromSnakeCase
print("method\tname\tpacked\tbytes\tmedianNS\treadNS")
try benchmark(0, "stored", Data([65]), Data([65]))
try benchmark(1, "rle90", hex("419004429000"), hex("414141414290"))
try benchmark(2, "lzw", hex("4184041c08"), Data("ABABABA".utf8))
try benchmark(3, "tree", hex("50684c"), Data("ABBA".utf8))
try benchmark(6, "translation", hex("0000000d000000020002004104fffffff980fe420000000c0000000200010004"), Data("ABBBA".utf8))
var matches = Data(repeating: 65, count: 2 + 3 * 32_832)
for index in stride(from: 1, to: matches.count, by: 2) { matches[index] = 66 }
matches.append(Data(repeating: 67, count: 32_833))
try benchmark(13, "overlap", hex("1009add6ffffbfffffffffffffffffffffffffbaf5ffff07"), matches)
try benchmark(15, "arsenic", hex("42c1c36f2985d5f7a9f1549484"), Data([65]))
for stem in ["slice2", "slice3", "slice4", "slice4-iron-native", "slice7-jpeg"] {
    let data = try Data(contentsOf: fixtures.appendingPathComponent("\(stem)-vectors.json"))
    let vectors = try stem == "slice7-jpeg" ? parser.decode(JPEGVectors.self, from: data).cases
        : parser.decode([Vector].self, from: data)
    for vector in vectors {
        let method = vector.method ?? 107
        guard method <= 107, !(method == 106 && stem == "slice4") else { continue }
        var packed = hex(vector.inputHex ?? vector.input!)
        if method == 100 {
            let order = vector.arguments.flatMap { UInt8($0[0]) } ?? 4
            let memory = vector.arguments.flatMap { Int($0[1]) } ?? 1_048_576
            packed = Data([UInt8(memory.trailingZeroBitCount), order]) + packed
        }
        if method == 102 { packed.insert(20, at: 0) }
        if method == 103 { packed.insert(15, at: 0) }
        let expected = hex(vector.outputHex ?? vector.expectedHex ?? vector.output!)
        try benchmark(method, "\(stem)/\(vector.name)", packed, expected)
    }
}
