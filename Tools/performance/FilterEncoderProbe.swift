import Foundation

@main
struct FilterEncoderProbe {
    static func main() throws {
        print("file\tmethod\tbytes\tchunk\tprobe\tmedianNS\trunsNS")
        for filename in CommandLine.arguments.dropFirst() {
            let path = URL(fileURLWithPath: filename)
            let bytes = try Data(contentsOf: path)
            for chunk in [4093, 131072] {
                let parts = stride(from: 0, to: bytes.count - 3, by: chunk).map { start in
                    bytes[start..<min(start + chunk, bytes.count - 3)]
                }
                for filter in [SevenZipWriteFilter.x86(0xfffffff0), .arm64(0xfffffff0), .delta(4)] {
                    var times = [[UInt64]](repeating: [], count: 2)
                    var reference: [Data] = []
                    for turn in 0...8 {
                        for index in [turn % 2, 1 - turn % 2] {
                            let push = index == 0 ? OriginalSevenZipFilterEncoder(filter).push : SevenZipFilterEncoder(filter).push
                            let start = DispatchTime.now().uptimeNanoseconds
                            var outputs = parts.map { push($0, false) }
                            outputs.append(push(Data(), true))
                            let duration = DispatchTime.now().uptimeNanoseconds - start
                            if reference.isEmpty { reference = outputs }
                            precondition(reference == outputs)
                            if turn > 0 { times[index].append(duration) }
                        }
                    }
                    for index in times.indices {
                        let sorted = times[index].sorted()
                        let median = (sorted[3] + sorted[4]) / 2
                        let raw = times[index].map(String.init).joined(separator: ",")
                        let label = index == 0 ? "base" : "candidate"
                        print("\(path.lastPathComponent)\t\(filter)\t\(bytes.count - 3)\t\(chunk)\t\(label)\t\(median)\t\(raw)")
                    }
                }
            }
        }
    }
}
