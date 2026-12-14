import Foundation
import CryptoKit

typealias Encoder = (Data, LHACompressionMethod, Int) throws -> Data
let variants: [(String, Encoder)] = [
    ("original", { try Original.encode($0, configuration: .init(method: $1, level: $2)) }),
    ("candidate", { try LH5Encoder.encode($0, configuration: .init(method: $1, level: $2)) }),
]
print("file\tmethod\tlevel\tbytes\tpacked\tpackedSHA256\tprobe\tmedianNS\trunsNS")
for filename in CommandLine.arguments.dropFirst() {
    let path = URL(fileURLWithPath: filename)
    let bytes = try Data(contentsOf: path)
    for method: LHACompressionMethod in [.lh5, .lh7, .lh6] {
        for level in [1, 6, 9] {
            let reference = try variants[0].1(bytes, method, level)
            let digest = SHA256.hash(data: reference).map { String(format: "%02x", $0) }.joined()
            var times = [[UInt64]](repeating: [], count: variants.count)
            for turn in 0...4 {
                for index in variants.indices {
                    let variant = (index + turn) % variants.count
                    let start = DispatchTime.now().uptimeNanoseconds
                    let result = try variants[variant].1(bytes, method, level)
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    precondition(result == reference)
                    if turn != 0 { times[variant].append(elapsed) }
                }
            }
            for index in variants.indices {
                let sorted = times[index].sorted()
                let median = (sorted[1] + sorted[2]) / 2
                let raw = times[index].map(String.init).joined(separator: ",")
                print("\(path.lastPathComponent)\t\(method)\t\(level)\t\(bytes.count)\t\(reference.count)\t\(digest)\t\(variants[index].0)\t\(median)\t\(raw)")
            }
        }
    }
}
