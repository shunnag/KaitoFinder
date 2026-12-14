import Foundation

@main
enum WIMProbe {
    @inline(never)
    static func decode(_ input: [UInt8], size: Int, xpress: Bool, candidate: Bool) throws -> [UInt8] {
        if xpress {
            if candidate { return try XpressHuffmanDecoder.decode(input, outputSize: size) }
            return try OriginalXpressHuffmanDecoder.decode(input, outputSize: size)
        }
        if candidate {
            return try LZXDecoder(
                windowBits: 15, outputSize: UInt64(size), dictionarySizeLimit: 32768,
                intelHeader: false, fixedTranslationSize: 12_000_000, wimVariant: true
            ).decodeFrame(input: input, outputSize: size)
        }
        return try OriginalLZXDecoder(
            windowBits: 15, outputSize: UInt64(size), dictionarySizeLimit: 32768,
            intelHeader: false, fixedTranslationSize: 12_000_000, wimVariant: true
        ).decodeFrame(input: input, outputSize: size)
    }

    static func checkChanges(_ input: [UInt8], size: Int, xpress: Bool, file: String) throws {
        var successes = 0
        var failures = 0
        func result(_ bytes: [UInt8], candidate: Bool) throws -> Result<[UInt8], KaitoError> {
            do {
                return .success(try decode(bytes, size: size, xpress: xpress, candidate: candidate))
            } catch let error as KaitoError {
                return .failure(error)
            }
        }
        func check(_ bytes: [UInt8], trial: String) throws {
            let expected = try result(bytes, candidate: false)
            let actual = try result(bytes, candidate: true)
            precondition(expected == actual, "\(file) \(trial)")
            if case .success = actual { successes += 1 } else { failures += 1 }
        }
        for step in 0..<128 {
            try check(Array(input.prefix(step * input.count / 128)), trial: "cut \(step)")
            try check(Array(input.dropLast(step)), trial: "tail \(step)")
        }
        for step in 0..<512 {
            let offset = step * 7919 % input.count
            var changed = input
            changed[offset] ^= 1 << ((step / 3) % 8)
            try check(changed, trial: "flip \(step)")
        }
        print("\(file)\t\(successes)\t\(failures)")
    }

    static func main() throws {
        let check = CommandLine.arguments.dropFirst().first == "--check"
        print(check ? "file\tsameBytes\tsameErrors" : "file\tbytes\tpacked\tprobe\tmedianNS\trunsNS")
        for filename in CommandLine.arguments.dropFirst(check ? 2 : 1) {
            let path = URL(fileURLWithPath: filename)
            let input = try Array(Data(contentsOf: path))
            let bytes = try Array(Data(contentsOf: path.deletingPathExtension().appendingPathExtension("bin")))
            let xpress = path.pathExtension == "xpress"
            if check {
                try checkChanges(input, size: bytes.count, xpress: xpress, file: path.lastPathComponent)
                continue
            }
            var times = [[UInt64]](repeating: [], count: 2)
            for turn in 0...8 {
                for step in 0...1 {
                    let index = (turn + step) % 2
                    let start = DispatchTime.now().uptimeNanoseconds
                    var output = [UInt8]()
                    for _ in 0..<32 {
                        output = try decode(input, size: bytes.count, xpress: xpress, candidate: index == 1)
                    }
                    let elapsed = DispatchTime.now().uptimeNanoseconds - start
                    precondition(output == bytes, filename)
                    if turn > 0 { times[index].append(elapsed / 32) }
                }
            }
            for (index, name) in ["base", "candidate"].enumerated() {
                let sorted = times[index].sorted()
                let runs = times[index].map(String.init).joined(separator: ",")
                let median = (sorted[3] + sorted[4]) / 2
                print("\(path.lastPathComponent)\t\(bytes.count)\t\(input.count)\t\(name)\t\(median)\t\(runs)")
            }
        }
    }
}
