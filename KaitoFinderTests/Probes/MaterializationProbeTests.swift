import Darwin
import Foundation
import GyoshukuKit
@testable import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 一つの文書の項目を続けて実体化する時間（クイックルックの矢印キー、サムネイル、「開く」）と、そのために開いた reader の数を測る。
/// KAITOFINDER_PERFORMANCE_PROBES=1 に加えて KAITOFINDER_PROBE_MATERIALIZE_SHAPES を渡したときだけ動く。
/// - KAITOFINDER_PROBE_MATERIALIZE_SHAPES: カンマ区切りの書庫の形。zip は項目ごとの deflate、solid7z は一つの solid folder の
///   7z、reset7z は同じ内容で LZMA2 が 1 MiB ごとに復号を始め直せる 7z（7zz が要る）、iso は多数の file の ISO 9660（hdiutil）、
///   sit は無圧縮の StuffIt。sit の reader は複製できず、開くたびに一覧を読み直す。tarxz と tarbz2 は複数の block に分けて圧縮した
///   tar、rar5 は solid の RAR5 で、どれも KaitoKit が並列に復号する。rar4 は solid の RAR4 で、直列に復号する。rar5 には
///   ~/.local/bin/rar、rar4 には RAR4 を書ける最後の系列の ~/.local/bin/rar6 が要る
/// - KAITOFINDER_PROBE_MATERIALIZE_ORDERS: カンマ区切りの読む順番（既定は forward、backward、pingpong、scattered）。forward は中央から
///   次へ、backward は前へ、pingpong は隣の項目との往復、scattered は離れた項目への移動、same は中央の項目の繰り返し、first は先頭から
///   次へ、last は末尾から前へ。READS=1 なら、first、forward、last が先頭、中央、末尾の項目の最初のプレビューになる
/// - KAITOFINDER_PROBE_MATERIALIZE_ENTRIES: 書庫の項目数（既定 2000）
/// - KAITOFINDER_PROBE_MATERIALIZE_BYTES: 一つの項目の byte 数（既定 16384）
/// - KAITOFINDER_PROBE_MATERIALIZE_MIDDLE_BYTES: 中央の項目だけの byte 数（既定はほかの項目と同じ）
/// - KAITOFINDER_PROBE_MATERIALIZE_READS: 続けて読む項目の数（既定 50、項目数の半分まで）
/// - KAITOFINDER_PROBE_ITERATIONS: 繰り返す回数（既定 5）。先頭に暖機の 1 回（iteration 0）を足す
///
/// 出力は PROBE-MATERIALIZE の行。session と EntryMaterializer は毎回作り直し、書庫を開く時間と、書き出したコピーの確認と
/// 後片付けの時間は含めない。footprint_mib は読み終えて閉じる前の process の値で、残っている reader と復号の状態を含む。
///
/// さらに KAITOFINDER_PROBE_MATERIALIZE_EXTRACT=1 を渡すと、先頭の項目をプレビューした 1 秒後に書庫のすべてを展開する時間も測り、
/// PROBE-MATERIALIZE-EXTRACT の行に出す。retained は文書を開いたまま、released は EntryMaterializer を閉じてから展開を始める。
/// 残っている reader が復号のメモリの予約を持ち続けて展開を遅くすれば、二つの差に出る。
///
/// KAITOFINDER_PROBE_MATERIALIZE_MEMORY=文書の数x同時に読む数（1x1、1x2、3x2 など）を渡すと、同じ書庫を開いた文書で交互にプレビューした後の
/// メモリを PROBE-MATERIALIZE-MEMORY の行に出す。parked は最後のプレビューの 10 秒後で、reader が残っている間。released は 20 秒後で、
/// reader を手放した後。footprint は増えた後に戻りにくいので、値ごとに process を分ける。
nonisolated final class MaterializationProbeTests: XCTestCase {
    private enum Shape: String { case zip, solid7z, reset7z, iso, sit, tarxz, tarbz2, rar4, rar5 }
    private enum Order: String {
        case forward, backward, pingpong, scattered, same, first, last

        func position(_ read: Int, entries: Int) -> Int {
            switch self {
            case .forward: entries / 2 + read
            case .backward: entries / 2 - read
            case .pingpong: entries / 2 + read % 2
            case .scattered: (entries / 2 + read * (entries * 2 / 5 + 1)) % entries
            case .same: entries / 2
            case .first: read
            case .last: entries - 1 - read
            }
        }
    }

    private struct Configuration {
        let shapes: [Shape]
        let orders: [Order]
        let entries: Int
        let bytes: Int
        let middleBytes: Int
        let reads: Int
        let iterations: Int

        /// index 番目の項目の byte 数。
        func size(_ index: Int) -> Int { index == entries / 2 ? middleBytes : bytes }

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard TestEnvironment.isEnabled(.performanceProbes), let shapeNames = environment["KAITOFINDER_PROBE_MATERIALIZE_SHAPES"] else {
                throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 and KAITOFINDER_PROBE_MATERIALIZE_SHAPES to run this probe")
            }
            func values<Value: RawRepresentable<String>>(_ names: String) throws -> [Value] {
                try names.split(separator: ",").map {
                    guard let value = Value(rawValue: String($0)) else { throw Self.invalid(names) }
                    return value
                }
            }
            func integer(_ key: String, default fallback: Int) throws -> Int {
                let value = environment[key].map { Int($0) ?? 0 } ?? fallback
                guard value > 0 else { throw Self.invalid(key) }
                return value
            }
            shapes = try values(shapeNames)
            orders = try environment["KAITOFINDER_PROBE_MATERIALIZE_ORDERS"].map { try values($0) } ?? [.forward, .backward, .pingpong, .scattered]
            entries = try integer("KAITOFINDER_PROBE_MATERIALIZE_ENTRIES", default: 2_000)
            bytes = try integer("KAITOFINDER_PROBE_MATERIALIZE_BYTES", default: 16_384)
            middleBytes = try integer("KAITOFINDER_PROBE_MATERIALIZE_MIDDLE_BYTES", default: bytes)
            reads = min(try integer("KAITOFINDER_PROBE_MATERIALIZE_READS", default: 50), max(1, entries / 2))
            iterations = try integer("KAITOFINDER_PROBE_ITERATIONS", default: 5)
        }

        static func invalid(_ message: String) -> NSError {
            NSError(domain: "MaterializationProbeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    private static func processorTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now).components
        return Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
    }

    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return status == KERN_SUCCESS ? Double(info.phys_footprint) / Double(1 << 20) : -1
    }

    // MARK: - 書庫

    private static func name(_ index: Int) -> String { String(format: "item%05d.bin", index) }

    /// 一割ほど縮む本文。項目ごとに違う内容にする。
    private static func data(_ index: Int, count: Int) -> Data {
        var state = UInt32(truncatingIfNeeded: index &+ 1) &* 2_654_435_761 | 1
        return Data((0..<count).map { _ in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state) & 0x7f
        })
    }

    @concurrent private static func makeArchive(_ shape: Shape, configuration: Configuration, in directory: ArchiveTestDirectory) async throws -> URL {
        let fileExtension = switch shape {
        case .zip: "zip"
        case .solid7z, .reset7z: "7z"
        case .iso: "iso"
        case .sit: "sit"
        case .tarxz: "tar.xz"
        case .tarbz2: "tar.bz2"
        case .rar4, .rar5: "rar"
        }
        let archive = directory.url.appendingPathComponent("probe").appendingPathExtension(fileExtension)
        switch shape {
        case .zip, .solid7z, .tarxz, .tarbz2:
            let format: GyoshukuKit.ArchiveFormat = switch shape {
            case .solid7z: .sevenZip
            case .tarxz: .tarXZ
            case .tarbz2: .tarBzip2
            default: .zip
            }
            let writer = try ArchiveWriter.create(url: archive, format: format, options: .init(sevenZipSolid: .on()))
            for index in 0..<configuration.entries { try writer.add(data: data(index, count: configuration.size(index)), as: name(index)) }
            try writer.finish()
        case .reset7z, .iso, .rar4, .rar5:
            let files = directory.url.appendingPathComponent("files", isDirectory: true)
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
            for index in 0..<configuration.entries {
                try data(index, count: configuration.size(index)).write(to: files.appendingPathComponent(name(index)))
            }
            switch shape {
            case .iso:
                try directory.run(ExternalTool.hdiutil, ["makehybrid", "-quiet", "-iso", "-joliet", "-o", archive.path, files.path])
            case .rar4, .rar5:
                // 中央の項目だけ大きさを変えても書庫の中央にあるように、名前の順に入れる。
                try ArchiveTestDirectory.run(NSHomeDirectory() + (shape == .rar4 ? "/.local/bin/rar6" : "/.local/bin/rar"),
                    ["a", "-idq", shape == .rar4 ? "-ma4" : "-ma5", "-s", "-ds", archive.path] + (0..<configuration.entries).map(name), in: files)
            default:
                try ArchiveTestDirectory.run(ExternalTool.sevenZip, ["a", "-bso0", "-ms=on", "-m0=lzma2:d=1m:c=1m", "-mmt=4", archive.path, "*"], in: files)
            }
            try FileManager.default.removeItem(at: files)
        case .sit:
            try stuffIt(configuration).write(to: archive)
        }
        return archive
    }

    /// 無圧縮の項目だけの StuffIt。22 byte の先頭の後に、112 byte の項目の header と本文が続く。
    private static func stuffIt(_ configuration: Configuration) -> Data {
        let entries = configuration.entries
        func bigEndian(_ value: Int, count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * (count - 1 - $0))) } }
        func checksum(_ bytes: some Sequence<UInt8>) -> Int {
            Int(bytes.reduce(UInt16(0)) { value, byte in
                (0..<8).reduce(value ^ UInt16(byte)) { crc, _ in (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xa001) }
            })
        }
        var archive = Data("SIT!".utf8)
        archive += bigEndian(entries, count: 2)
        archive += bigEndian(22 + (0..<entries).reduce(0) { $0 + 112 + configuration.size($1) }, count: 4)
        archive += Data("rLau".utf8)
        archive += [UInt8](repeating: 0, count: 8)
        for index in 0..<entries {
            let title = Array(name(index).utf8), bytes = configuration.size(index), body = data(index, count: bytes)
            var header = [UInt8](repeating: 0, count: 110)
            header[2] = UInt8(title.count)
            header.replaceSubrange(3..<3 + title.count, with: title)
            header.replaceSubrange(88..<92, with: bigEndian(bytes, count: 4))
            header.replaceSubrange(96..<100, with: bigEndian(bytes, count: 4))
            header.replaceSubrange(102..<104, with: bigEndian(checksum(body), count: 2))
            header += bigEndian(checksum(header), count: 2)
            archive += header
            archive += body
        }
        return archive
    }

    // MARK: - 計測

    @MainActor func testConsecutiveMaterializationsWhenEnabled() async throws {
        let configuration = try Configuration()
        print("PROBE-MATERIALIZE-HEADER\tversion\tshape\torder\titeration\tentries\tbytes\treads\twall_ms\tcpu_ms\treader_opens\tfootprint_mib")
        for shape in configuration.shapes {
            let directory = try ArchiveTestDirectory()
            let archive = try await Self.makeArchive(shape, configuration: configuration, in: directory)
            for order in configuration.orders {
                for iteration in 0...configuration.iterations {
                    try await Self.measure(shape, order: order, iteration: iteration, configuration: configuration, archive: archive, in: directory)
                }
            }
        }
    }

    @concurrent private static func measure(_ shape: Shape, order: Order, iteration: Int, configuration: Configuration, archive: URL,
                                            in directory: ArchiveTestDirectory) async throws {
        let session = try ArchiveSession(url: archive), snapshot = await session.snapshot()
        let materializer = EntryMaterializer(session: session,
            temporaryDirectory: .init(root: directory.url.appendingPathComponent("preview", isDirectory: true)))
        let entries = snapshot.entries.filter { $0.kind == .file }.sorted { $0.index < $1.index }
        XCTAssertEqual(entries.count, configuration.entries)
        let payloads = (0..<configuration.reads).map {
            let entry = entries[order.position($0, entries: entries.count)]
            return ArchiveEntryPayload(archiveURL: session.sourceURL, generation: snapshot.generation,
                                       entryIndex: entry.index, path: entry.name, isDirectory: false)
        }
        let start = ContinuousClock.now, cpu = processorTime()
        var copies: [URL] = []
        for payload in payloads { copies.append(try await materializer.materialize(payload, progress: Progress())) }
        let wall = milliseconds(since: start), used = processorTime() - cpu, memory = footprint()
        for (payload, copy) in zip(payloads, copies) {
            let index = Int(payload.path.filter(\.isNumber)) ?? -1
            XCTAssertEqual(try Data(contentsOf: copy), data(index, count: configuration.size(index)), payload.path)
        }
        let locale = Locale(identifier: "en_US_POSIX")
        print(["PROBE-MATERIALIZE", "1", shape.rawValue, order.rawValue, String(iteration), String(configuration.entries),
               String(configuration.bytes), String(configuration.reads), String(format: "%.3f", locale: locale, wall),
               String(format: "%.3f", locale: locale, used), String(materializer.readerOpenCount.withLock { $0 }),
               String(format: "%.1f", locale: locale, memory)].joined(separator: "\t"))
        fflush(stdout)
        await materializer.close()
        await session.close()
    }

    @MainActor func testExtractionAfterAPreviewWhenEnabled() async throws {
        let configuration = try Configuration()
        guard ProcessInfo.processInfo.environment["KAITOFINDER_PROBE_MATERIALIZE_EXTRACT"] == "1" else {
            throw XCTSkip("Set KAITOFINDER_PROBE_MATERIALIZE_EXTRACT=1 to run this probe")
        }
        print("PROBE-MATERIALIZE-EXTRACT-HEADER\tversion\tshape\treader\titeration\tentries\tbytes\twall_ms\tcpu_ms")
        for shape in configuration.shapes {
            let directory = try ArchiveTestDirectory()
            let archive = try await Self.makeArchive(shape, configuration: configuration, in: directory)
            for iteration in 0...configuration.iterations {
                for retains in [true, false] {
                    try await Self.measureExtraction(shape, retainsReader: retains, iteration: iteration, configuration: configuration,
                                                     archive: archive, in: directory)
                }
            }
        }
    }

    @concurrent private static func measureExtraction(_ shape: Shape, retainsReader: Bool, iteration: Int, configuration: Configuration,
                                                      archive: URL, in directory: ArchiveTestDirectory) async throws {
        let session = try ArchiveSession(url: archive), snapshot = await session.snapshot()
        let materializer = EntryMaterializer(session: session,
            temporaryDirectory: .init(root: directory.url.appendingPathComponent("preview", isDirectory: true)))
        let entries = snapshot.entries.filter { $0.kind == .file }.sorted { $0.index < $1.index }
        let first = try XCTUnwrap(entries.first)
        _ = try await materializer.materialize(ArchiveEntryPayload(archiveURL: session.sourceURL, generation: snapshot.generation,
            entryIndex: first.index, path: first.name, isDirectory: false), progress: Progress())
        if !retainsReader { await materializer.close() }
        // 手放した reader の予約は、始まっていた先読みの復号が止まるまで返らない。その待ちを二つの差に混ぜない。
        try await Task.sleep(for: .seconds(1))
        let output = directory.url.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let start = ContinuousClock.now, cpu = processorTime()
        let result = try await ExtractionService.extract(ExtractionSelection(entries: entries), from: session, to: output)
        let wall = milliseconds(since: start), used = processorTime() - cpu
        try ArchiveCopyOut.check(result)
        XCTAssertEqual(result.written.count, configuration.entries)
        for index in [0, configuration.entries - 1] {
            let copy = try Data(contentsOf: output.appendingPathComponent(entries[index].name))
            let number = Int(entries[index].name.filter(\.isNumber)) ?? -1
            XCTAssertEqual(copy, data(number, count: configuration.size(number)), entries[index].name)
        }
        let locale = Locale(identifier: "en_US_POSIX")
        print(["PROBE-MATERIALIZE-EXTRACT", "1", shape.rawValue, retainsReader ? "retained" : "released", String(iteration),
               String(configuration.entries), String(configuration.bytes), String(format: "%.3f", locale: locale, wall),
               String(format: "%.3f", locale: locale, used)].joined(separator: "\t"))
        fflush(stdout)
        try FileManager.default.removeItem(at: output)
        await materializer.close()
        await session.close()
    }

    @MainActor func testMemoryAfterPreviewsWhenEnabled() async throws {
        let configuration = try Configuration()
        guard let value = ProcessInfo.processInfo.environment["KAITOFINDER_PROBE_MATERIALIZE_MEMORY"] else {
            throw XCTSkip("Set KAITOFINDER_PROBE_MATERIALIZE_MEMORY to run this probe")
        }
        let counts = value.split(separator: "x").map { Int($0) ?? 0 }
        guard counts.count == 2, counts.allSatisfy({ $0 > 0 }) else { throw Configuration.invalid(value) }
        print("PROBE-MATERIALIZE-MEMORY-HEADER\tversion\tshape\torder\tdocuments\tparallel\tstage\treader_opens\tfootprint_mib\tmalloc_mib\tdecode_mib")
        for shape in configuration.shapes {
            let directory = try ArchiveTestDirectory()
            let archive = try await Self.makeArchive(shape, configuration: configuration, in: directory)
            for order in configuration.orders {
                try await Self.measureMemory(shape, order: order, documents: counts[0], parallel: counts[1], configuration: configuration,
                                             archive: archive, in: directory)
            }
        }
    }

    @concurrent private static func measureMemory(_ shape: Shape, order: Order, documents: Int, parallel: Int, configuration: Configuration,
                                                  archive: URL, in directory: ArchiveTestDirectory) async throws {
        var opened: [(session: ArchiveSession, materializer: EntryMaterializer, payloads: [ArchiveEntryPayload])] = []
        for document in 0..<documents {
            let session = try ArchiveSession(url: archive), snapshot = await session.snapshot()
            let entries = snapshot.entries.filter { $0.kind == .file }.sorted { $0.index < $1.index }
            opened.append((session, EntryMaterializer(session: session,
                temporaryDirectory: .init(root: directory.url.appendingPathComponent("preview\(document)", isDirectory: true))),
                (0..<configuration.reads).map {
                    let entry = entries[order.position($0, entries: entries.count)]
                    return ArchiveEntryPayload(archiveURL: session.sourceURL, generation: snapshot.generation,
                                               entryIndex: entry.index, path: entry.name, isDirectory: false)
                }))
        }
        func report(_ stage: String) {
            var statistics = malloc_statistics_t()
            malloc_zone_statistics(nil, &statistics)
            let budget = FinderArchiveLimits.decodeMemory, locale = Locale(identifier: "en_US_POSIX")
            print((["PROBE-MATERIALIZE-MEMORY", "1", shape.rawValue, order.rawValue, String(documents), String(parallel), stage,
                    String(opened.reduce(0) { $0 + $1.materializer.readerOpenCount.withLock { $0 } })]
                + [footprint(), Double(statistics.size_in_use) / Double(1 << 20), Double(budget.capacity - budget.availableBytes) / Double(1 << 20)]
                    .map { String(format: "%.1f", locale: locale, $0) }).joined(separator: "\t"))
            fflush(stdout)
        }
        report("opened")
        // 文書ごとに最後まで読まず、交互に読む。どの文書の reader も、最後のプレビューの頃まで使っている。
        for start in stride(from: 0, to: configuration.reads, by: parallel) {
            for (_, materializer, payloads) in opened {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    for payload in payloads[start..<min(start + parallel, payloads.count)] {
                        group.addTask { await EntryMaterializer.discard(try await materializer.materialize(payload, progress: Progress())) }
                    }
                    try await group.waitForAll()
                }
            }
        }
        report("read")
        try await Task.sleep(for: .seconds(10))
        report("parked")
        try await Task.sleep(for: .seconds(10))
        report("released")
        for (session, materializer, _) in opened {
            await materializer.close()
            await session.close()
        }
    }
}
