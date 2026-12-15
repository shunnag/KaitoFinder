import Foundation
import CryptoKit

@main
struct LZMAThreadProbe {
    static func main() throws {
        let arguments = CommandLine.arguments
        let runs = Int(arguments[1])!
        let levels = arguments[2].split(separator: ",")
        precondition(runs > 0 && arguments.count > 3)
        print("file\tmethod\tlevel\tbytes\tpacked\tsha256\tthreads\tmedianNS\trunsNS")
        for filename in arguments.dropFirst(3) {
            let url = URL(fileURLWithPath: filename)
            let input = try Data(contentsOf: url)
            for level in levels {
                let properties = LZMAEncoderProperties.preset(Int(level.prefix(1))!, extreme: level.hasSuffix("e"))
                for method in ["lzma", "lzma2"] {
                    func encode(_ threads: Int) throws -> Data {
                        if method == "lzma" {
                            return try LZMAEncoder.encode(input, properties: properties, finderThreads: threads)
                        }
                        let encoder = try LZMA2Encoder(properties: properties, expectedSize: UInt64(input.count), finderThreads: threads)
                        return try encoder.push(input) + encoder.finish()
                    }
                    let expected = try encode(1)
                    let digest = SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined()
                    var timings = [[UInt64](), [UInt64](), [UInt64]()]
                    for round in 0...runs {
                        for threads in round.isMultiple(of: 2) ? [1, 2] : [2, 1] {
                            let start = DispatchTime.now().uptimeNanoseconds
                            let output = try encode(threads)
                            let elapsed = DispatchTime.now().uptimeNanoseconds - start
                            precondition(output == expected, "\(filename): \(method) \(level) \(threads)")
                            if round != 0 { timings[threads].append(elapsed) }
                        }
                    }
                    for threads in 1...2 {
                        let samples = timings[threads].sorted()
                        let median = (samples[(runs - 1) / 2] + samples[runs / 2]) / 2
                        let times = timings[threads].map(String.init).joined(separator: ",")
                        print("\(url.lastPathComponent)\t\(method)\t\(level)\t\(input.count)\t\(expected.count)\t\(digest)\t\(threads)\t\(median)\t\(times)")
                    }
                }
            }
        }
    }
}
