import Foundation

@main
enum QuantumProbe {
    struct Frame {
        let bytes: [UInt8]
        let size: Int
    }

    @inline(never)
    static func decode(frames: [Frame], bits: Int, candidate: Bool) throws -> [[UInt8]] {
        let decodeFrame: ([UInt8], Int, inout [UInt8]) throws -> Void
        if candidate {
            decodeFrame = try QuantumDecoder(windowBits: bits).decode
        } else {
            decodeFrame = try OriginalQuantumDecoder(windowBits: bits).decode
        }
        return try frames.map { frame in
            var result = [UInt8](repeating: 0, count: frame.size)
            try decodeFrame(frame.bytes, frame.size, &result)
            return result
        }
    }

    static func main() throws {
        print("file\tbytes\tpacked\tprobe\tmedianNS\trunsNS")
        for filename in CommandLine.arguments.dropFirst() {
            let path = URL(fileURLWithPath: filename)
            var input = try Data(contentsOf: path)
            if path.pathExtension == "b64" {
                input = Data(base64Encoded: input, options: .ignoreUnknownCharacters)!
            }
            func short(at index: Int) -> Int { Int(input[index]) + 256 * Int(input[index + 1]) }
            precondition(short(at: 26) == 1 && short(at: 30) == 0 && input[42] == 0x72)
            let bits = Int(input[43])
            var cursor = short(at: 36)
            var frames = [Frame]()
            for _ in 0..<short(at: 40) {
                let end = cursor + 8 + short(at: cursor + 4)
                frames.append(Frame(bytes: Array(input[(cursor + 8)..<end]), size: short(at: cursor + 6)))
                cursor = end
            }
            let expected = try decode(frames: frames, bits: bits, candidate: false)
            let size = frames.reduce(0) { $0 + $1.size }
            let iterations = frames.count == 2 ? 32 : 2
            var times = [[UInt64]](repeating: [], count: 2)
            for turn in 0...8 {
                for step in 0...1 {
                    let index = (turn + step) % 2
                    let start = DispatchTime.now().uptimeNanoseconds
                    var output = [[UInt8]]()
                    for _ in 0..<iterations {
                        output = try decode(frames: frames, bits: bits, candidate: index == 1)
                    }
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    precondition(output == expected, filename)
                    if turn > 0 { times[index].append(elapsed / UInt64(iterations)) }
                }
            }
            for (index, name) in ["base", "candidate"].enumerated() {
                let sorted = times[index].sorted()
                let runs = times[index].map(String.init).joined(separator: ",")
                let median = (sorted[3] + sorted[4]) / 2
                print("\(path.lastPathComponent)\t\(size)\t\(input.count)\t\(name)\t\(median)\t\(runs)")
            }
        }
    }
}
