import Foundation

private final class DeltaInput: Decompressor {
    let encoded: [UInt8]
    private var offset = 0

    init(_ encoded: [UInt8]) { self.encoded = encoded }

    var isFinished: Bool { offset == encoded.count }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = min(buffer.count, encoded.count - offset)
        encoded.withUnsafeBytes { bytes in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[offset..<(offset + count)]))
        }
        offset += count
        return count
    }
}

@main
private enum DeltaProbe {
    static func main() throws {
        let size = (4 << 20) + 31
        let expected = (0..<size).map { UInt8(truncatingIfNeeded: $0 &* 137 &+ $0 / 11) }
        var output = [UInt8](repeating: 0, count: size + 1)
        print("probe\tdistance\tbytes\tmedianNS\tdecodeNS")
        for distance in [1, 2, 3, 4, 5, 8, 13, 16, 19, 64, 255, 256] {
            let encoded = expected.indices.map { index in
                index < distance ? expected[index] : expected[index] &- expected[index - distance]
            }
            var samples = [UInt64]()
            for iteration in 0...9 {
                let decoder = try DeltaFilterDecompressor(input: DeltaInput(encoded), distance: distance,
                                                          expectedSize: UInt64(size))
                let start = DispatchTime.now().uptimeNanoseconds
                try output.withUnsafeMutableBytes { bytes in
                    var offset = 1
                    while offset < bytes.count {
                        let end = min(bytes.count, offset + 131_071)
                        let count = try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[offset..<end]))
                        precondition(count > 0)
                        offset += count
                    }
                }
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                precondition(decoder.isFinished && output[0] == 0 && output.dropFirst().elementsEqual(expected))
                if iteration > 0 { samples.append(elapsed) }
            }
            let label = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent
            let durations = samples.map(String.init).joined(separator: ",")
            print("\(label)\t\(distance)\t\(size)\t\(samples.sorted()[4])\t\(durations)")
        }
    }
}
