import CryptoKit
import Foundation
import GyoshukuKit
import KaitoKit

private enum ProbeError: Error {
    case usage, invalidCase, outputTooLarge, unexpectedOutput
}

private enum Workload {
    case archive(GyoshukuKit.ArchiveFormat, String)
    case single(SingleStreamFormat, String)

    var suffix: String {
        switch self {
        case let .archive(_, suffix), let .single(_, suffix): suffix
        }
    }

    func write(_ source: URL, additions: [ArchiveAddition]?, to destination: URL, options: WriterOptions) throws {
        switch self {
        case let .archive(format, _):
            let writer = try ArchiveWriter.create(url: destination, format: format, options: options)
            if let additions { try writer.add(additions, events: nil) }
            else { try writer.add(contentsOf: source, as: "payload.bin") }
            try writer.finish()
        case let .single(format, _):
            guard additions == nil else { throw ProbeError.invalidCase }
            try SingleStreamCompressor.compress(file: source, to: destination, format: format, options: options)
        }
    }
}

private struct Scenario {
    let workload: Workload
    var configure: (inout WriterOptions) -> Void = { _ in }

    static func catalog() -> [String: Scenario] {
        var result: [String: Scenario] = [
            "aar": Scenario(workload: .archive(.appleArchive, "aar")),
            "tar": Scenario(workload: .archive(.tar, "tar"))
        ]
        let wrappers: [(String, String, SingleStreamFormat, GyoshukuKit.ArchiveFormat)] = [
            ("gzip", "gz", .gzip, .tarGzip), ("bzip2", "bz2", .bzip2, .tarBzip2),
            ("xz", "xz", .xz, .tarXZ), ("zstd", "zst", .zstd, .tarZstd),
            ("lzma", "lzma", .lzma, .tarLZMA), ("lzip", "lz", .lzip, .tarLzip),
            ("lz4", "lz4", .lz4, .tarLZ4), ("brotli", "br", .brotli, .tarBrotli),
            ("lzfse", "lzfse", .lzfse, .tarLZFSE), ("compress", "Z", .compress, .tarCompress)
        ]
        for (name, suffix, single, wrapped) in wrappers {
            result[name] = Scenario(workload: .single(single, suffix))
            result["tar-" + name] = Scenario(workload: .archive(wrapped, "tar." + suffix))
        }
        for method: GyoshukuKit.CompressionMethod in [.stored, .deflate, .bzip2, .lzma, .xz, .zstd, .ppmd] {
            result["zip-\(method)"] = Scenario(workload: .archive(.zip, "zip")) { $0.compressionMethod = method }
        }
        for method: SevenZipCompressionMethod in [.copy, .deflate, .bzip2, .lzma, .lzma2, .ppmd] {
            result["7z-\(method)"] = Scenario(workload: .archive(.sevenZip, "7z")) { $0.sevenZipMethod = method }
        }
        for method: LHACompressionMethod in [.stored, .lh5, .lh6, .lh7] {
            result["lha-\(method)"] = Scenario(workload: .archive(.lha, "lha")) { $0.lhaMethod = method }
        }
        for name in ["xz", "tar-xz", "zip-xz", "7z-lzma2"] {
            let base = result[name]!
            result[name + "-level6"] = Scenario(workload: base.workload) {
                base.configure(&$0)
                $0.lzmaLevel = 6
            }
        }
        let filters: [(String, SevenZipFilterMode)] = [
            ("x86", .bcjX86), ("arm64", .arm64), ("delta4", .delta(distance: 4)), ("auto", .auto)
        ]
        for (name, filter) in filters {
            result["7z-solid-" + name] = Scenario(workload: .archive(.sevenZip, "7z")) {
                $0.sevenZipSolid = .on()
                $0.sevenZipFilter = filter
            }
        }
        return result
    }

    static func levels(from cases: [String: Scenario]) -> [String: Scenario] {
        var result: [String: Scenario] = [:]
        func register(_ names: [String], _ levels: ClosedRange<Int>, extreme: Bool = false,
                      setting: @escaping (inout WriterOptions, Int) -> Void) {
            for name in names {
                let base = cases[name]!
                for level in levels {
                    let key = name + "-level\(level)" + (extreme ? "-extreme" : "")
                    result[key] = Scenario(workload: base.workload) { options in
                        base.configure(&options)
                        setting(&options, level)
                    }
                }
            }
        }
        register(["gzip", "tar-gzip", "zip-deflate", "7z-deflate"], 0...9) { $0.deflateLevel = $1 }
        register(["bzip2", "tar-bzip2", "zip-bzip2", "7z-bzip2"], 1...9) { $0.bzip2Level = $1 }
        register(["zstd", "tar-zstd", "zip-zstd"], 1...19) { $0.zstdLevel = $1 }
        register(["lha-lh5", "lha-lh6", "lha-lh7"], 1...9) { $0.lhaLevel = $1 }
        register(["7z-ppmd", "zip-ppmd"], 1...9) { $0.ppmdLevel = $1 }
        let lzma = ["xz", "tar-xz", "zip-xz", "7z-lzma2", "lzma", "tar-lzma", "zip-lzma", "7z-lzma", "lzip", "tar-lzip"]
        for extreme in [false, true] {
            register(lzma, 0...9, extreme: extreme) {
                $0.lzmaLevel = $1
                $0.lzmaExtreme = extreme
            }
        }
        return result
    }
}

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

private struct Sample: Encodable {
    let scenario: String
    let format: String
    let methods: [String]
    let files: Int
    let bytes: Int
    let packedBytes: Int
    let sha256: String
    let packedSHA256: String
    let entrySHA256: String
    let writeNS: UInt64?
    let openNS: UInt64
    let streamNS: UInt64
}

private struct Originals {
    let additions: [ArchiveAddition]?
    let sizes: [Int]
    let contents: Data

    init(source: URL) throws {
        if source.hasDirectoryPath {
            let files = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            additions = files.map { ArchiveAddition(path: $0.lastPathComponent, source: .contents(of: $0)) }
            var payload = Data()
            sizes = try files.map { file in
                let bytes = try Data(contentsOf: file)
                payload.append(bytes)
                return bytes.count
            }
            contents = payload
        } else {
            additions = nil
            contents = try Data(contentsOf: source)
            sizes = [contents.count]
        }
    }
}

private func measure(name: String, scenario: Scenario?, source: URL, original: Originals?, threads: Int?,
                     directory: URL, buffer: inout Data) throws -> Sample {
    let archive = scenario.map { directory.appendingPathComponent("sample." + $0.workload.suffix) } ?? source
    var writeNS: UInt64?
    if let scenario {
        var options = WriterOptions(useCompressionHeuristic: false, compressionThreads: threads)
        scenario.configure(&options)
        let start = now()
        try scenario.workload.write(source, additions: original?.additions, to: archive, options: options)
        writeNS = now() - start
    }
    defer { if scenario != nil { try? FileManager.default.removeItem(at: archive) } }
    let options = ReaderOptions(decodeThreads: threads)
    let start = now()
    let reader = try ArchiveReader.open(url: archive, options: options)
    let opened = now()
    var sizes: [Int] = []
    let count = try buffer.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
        var total = 0
        for entry in reader.entries where entry.kind == .file {
            let stream = try reader.stream(entry)
            let offset = total
            while true {
                guard total < storage.count else { throw ProbeError.outputTooLarge }
                let end = min(storage.count, total + 128 * 1024)
                let bytes = try stream.read(into: UnsafeMutableRawBufferPointer(rebasing: storage[total..<end]))
                if bytes == 0 { break }
                total += bytes
            }
            sizes.append(total - offset)
        }
        return total
    }
    let done = now()
    let decoded = buffer.prefix(count)
    let files = reader.entries.filter { $0.kind == .file }
    if let original {
        guard sizes == original.sizes, decoded == original.contents else { throw ProbeError.unexpectedOutput }
        if let additions = original.additions, files.map(\.name) != additions.map(\.path) {
            throw ProbeError.unexpectedOutput
        }
    }
    let packed = try Data(contentsOf: archive, options: .mappedIfSafe)
    let methods = Set(files.map(\.methodDescription))
    let layout = try JSONEncoder().encode(zip(files, sizes).map { [$0.name, $0.methodDescription, String($1)] })
    return Sample(scenario: name, format: reader.format.rawValue, methods: methods.sorted(), files: sizes.count,
                  bytes: count, packedBytes: packed.count, sha256: digest(decoded), packedSHA256: digest(packed),
                  entrySHA256: digest(layout), writeNS: writeNS, openNS: opened - start, streamNS: done - opened)
}

private func run() throws {
    let arguments = CommandLine.arguments
    let cases = Scenario.catalog()
    if arguments.count == 2, ["--list", "--list-archives", "--list-levels", "--list-archive-levels"].contains(arguments[1]) {
        let listing = arguments[1]
        let catalog = listing.hasSuffix("-levels") ? Scenario.levels(from: cases) : cases
        let names = catalog.keys.filter { key in
            if case .archive = catalog[key]!.workload { return true }
            return !listing.contains("-archive")
        }
        print(names.sorted().joined(separator: "\n"))
        return
    }
    guard arguments.count == 5, let iterations = Int(arguments[3]), iterations > 0,
          let workers = Int(arguments[4]), workers >= 0 else { throw ProbeError.usage }
    let name = arguments[1]
    let speed = name.hasSuffix("-speed")
    let base = speed ? String(name.dropLast("-speed".count)) : name
    let selected = cases[base] ?? (name == "read" ? nil : Scenario.levels(from: cases)[base])
    let scenario = selected.map { preset in
        Scenario(workload: preset.workload) { options in
            preset.configure(&options)
            options.prefersSpeed = speed
        }
    }
    guard scenario != nil || name == "read" else { throw ProbeError.invalidCase }
    let source = URL(fileURLWithPath: arguments[2])
    let original = scenario == nil ? nil : try Originals(source: source)
    var buffer = Data(count: (original?.contents.count ?? (64 * 1024 * 1024)) + 1)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    for _ in 0..<iterations {
        let sample = try autoreleasepool {
            try measure(name: name, scenario: scenario, source: source, original: original,
                        threads: workers == 0 ? nil : workers, directory: directory, buffer: &buffer)
        }
        print(String(decoding: try encoder.encode(sample), as: UTF8.self))
    }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("CodecProbe: \(error)\n".utf8))
    exit(1)
}
