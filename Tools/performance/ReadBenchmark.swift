import Foundation

typealias DecoderFactory = (String, DataByteSource, UInt64) throws -> any Decompressor

func measureLegacyLHA(directory: String, methods: [String], factories: [(String, DecoderFactory)]) throws {
    print("file\tmethod\tbytes\tpacked\tchunk\tprobe\tmedianNS\trunsNS")
    for filename in CommandLine.arguments.dropFirst() {
        let path = URL(fileURLWithPath: filename)
        let bytes = try Data(contentsOf: path)
        let root = path.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(directory)
        for method in methods {
            let name = "\(path.deletingPathExtension().lastPathComponent)-\(method).lzh"
            let archive = try Data(contentsOf: root.appendingPathComponent(name))
            precondition(archive[20] == 0 && archive.last == 0)
            precondition(archive[2..<7].elementsEqual("-\(method)-".utf8))
            let source = DataByteSource(Data(archive.dropFirst(Int(archive[0]) + 2).dropLast()))
            try measureReads(path: path, method: method, bytes: bytes, source: source, factories: factories)
        }
    }
}

func measureReads(
    path: URL, method: String, bytes: Data, source: DataByteSource, factories: [(String, DecoderFactory)]
) throws {
    for chunk in [4096, 131072] {
        var times = [[UInt64]](repeating: [], count: factories.count)
        var result = Data(count: bytes.count + 1)
        for turn in 0...8 {
            for index in factories.indices {
                let variant = (index + turn) % factories.count
                let decoder = try factories[variant].1("-\(method)-", source, UInt64(bytes.count))
                result.resetBytes(in: 0..<result.count)
                let start = DispatchTime.now().uptimeNanoseconds
                let count = try result.withUnsafeMutableBytes { output -> Int in
                    var position = 0
                    while position < output.count {
                        let part = UnsafeMutableRawBufferPointer(rebasing: output[position..<min(position + chunk, output.count)])
                        let written = try decoder.read(into: part)
                        if written == 0 { break }
                        position += written
                    }
                    return position
                }
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                precondition(count == bytes.count && decoder.isFinished && result.prefix(count) == bytes)
                if turn != 0 { times[variant].append(elapsed) }
            }
        }
        for index in factories.indices {
            let sorted = times[index].sorted()
            let median = (sorted[3] + sorted[4]) / 2
            let raw = times[index].map(String.init).joined(separator: ",")
            print("\(path.lastPathComponent)\t\(method)\t\(bytes.count)\t\(source.length)\t\(chunk)\t\(factories[index].0)\t\(median)\t\(raw)")
        }
    }
}
