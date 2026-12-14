import Foundation
import CryptoKit

@main
struct ZstdFrameProbe {
    static func main() throws {
        let args = CommandLine.arguments
        let name = URL(fileURLWithPath: args[0]).lastPathComponent
        let count = Int(args[1])!
        precondition(count > 0 && args.count >= 4)
        for filename in args.dropFirst(3) {
            let url = URL(fileURLWithPath: filename)
            let input = try Data(contentsOf: url)
            for level in args[2].split(separator: ",").map({ Int($0)! }) {
                let expected = try ZstdFrameEncoder.encode(input, level: level)
                let digest = SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined()
                var times: [UInt64] = []
                for _ in 0..<count {
                    let start = DispatchTime.now().uptimeNanoseconds
                    let packed = try ZstdFrameEncoder.encode(input, level: level)
                    times.append(DispatchTime.now().uptimeNanoseconds - start)
                    precondition(packed == expected)
                }
                let sorted = times.sorted()
                let median = (sorted[(count - 1) / 2] + sorted[count / 2]) / 2
                let raw = times.map(String.init).joined(separator: ",")
                print("\(name)\t\(url.lastPathComponent)\t\(level)\t\(input.count)\t\(expected.count)\t\(digest)\t\(median)\t\(raw)")
            }
        }
    }
}
