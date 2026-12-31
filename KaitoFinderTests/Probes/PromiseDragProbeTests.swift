import Darwin
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 一回の drag の promise をすべて書き終えるまでの時間と、その間の process の thread 数・メモリの最大値を測る。
/// KAITOFINDER_PERFORMANCE_PROBES=1 に加えて KAITOFINDER_PROBE_PROMISE_SHAPES を渡したときだけ動く。
/// - KAITOFINDER_PROBE_PROMISE_SHAPES: カンマ区切りの形。files は独立した file を一行ずつ、folders は大きいフォルダを数行、
///   mixed は大きいフォルダ一つと小さい file 一つを、behind は小さい file の行と、書庫でその後ろにある大きいフォルダ一つを、
///   solid は solid block に分けた 7z の file を一行ずつ、一度に drag する。ほかの形の書庫は zip
/// - KAITOFINDER_PROBE_PROMISE_FILES: files の行の数（既定 2000）
/// - KAITOFINDER_PROBE_PROMISE_FOLDERS: folders の行の数（既定 4）
/// - KAITOFINDER_PROBE_PROMISE_FOLDER_FILES: フォルダごとの file の数（既定 5000）
/// - KAITOFINDER_PROBE_PROMISE_SMALL_ROWS: behind の小さい file の行の数（既定は自動の並列数の 2 倍）
/// - KAITOFINDER_PROBE_PROMISE_SOLID_ROWS: solid の行の数（既定 2000）
/// - KAITOFINDER_PROBE_PROMISE_SOLID_BLOCK: solid の一つの block に入れる本文の byte 数（既定 4194304）
/// - KAITOFINDER_PROBE_PROMISE_BYTES: 一つの file の byte 数（既定 16384）。カンマで複数渡せる
/// - KAITOFINDER_PROBE_ITERATIONS: 繰り返す回数（既定 5）。先頭に暖機の 1 回（iteration 0）を足す
///
/// 出力は PROBE-PROMISE の行。session は毎回開き直し、開く時間は含めない。thread 数とメモリは 1 ms ごとに調べた最大値で、
/// 開始前の値を引かない。solid では、書庫の solid group の数も PROBE-PROMISE-GROUPS の行に出す。変更前の tree へ単独で複写して
/// 比べるため、どちらの tree にもある API だけを使い、環境変数は TestEnvironment の enum ではなく文字列で読む。
nonisolated final class PromiseDragProbeTests: XCTestCase {
    private enum Shape: String { case files, folders, mixed, behind, solid }

    private struct Configuration {
        let shapes: [Shape]
        let files: Int
        let folders: Int
        let folderFiles: Int
        let smallRows: Int
        let solidRows: Int
        let solidBlock: Int
        let bytes: [Int]
        let iterations: Int

        init() throws {
            let environment = ProcessInfo.processInfo.environment
            guard environment["KAITOFINDER_PERFORMANCE_PROBES"] == "1", let names = environment["KAITOFINDER_PROBE_PROMISE_SHAPES"] else {
                throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 and KAITOFINDER_PROBE_PROMISE_SHAPES to run this probe")
            }
            func integers(_ key: String, default fallback: Int) throws -> [Int] {
                let text = environment[key] ?? String(fallback), values = text.split(separator: ",").map { Int($0) ?? 0 }
                guard !values.isEmpty, values.allSatisfy({ $0 > 0 }) else { throw Self.invalid("\(key)=\(text)") }
                return values
            }
            shapes = try names.split(separator: ",").map {
                guard let shape = Shape(rawValue: String($0)) else { throw Self.invalid("KAITOFINDER_PROBE_PROMISE_SHAPES=\(names)") }
                return shape
            }
            files = try integers("KAITOFINDER_PROBE_PROMISE_FILES", default: 2_000)[0]
            folders = try integers("KAITOFINDER_PROBE_PROMISE_FOLDERS", default: 4)[0]
            folderFiles = try integers("KAITOFINDER_PROBE_PROMISE_FOLDER_FILES", default: 5_000)[0]
            smallRows = try integers("KAITOFINDER_PROBE_PROMISE_SMALL_ROWS",
                                     default: 2 * ArchiveHardware.current.automaticCompressionThreads())[0]
            solidRows = try integers("KAITOFINDER_PROBE_PROMISE_SOLID_ROWS", default: 2_000)[0]
            solidBlock = try integers("KAITOFINDER_PROBE_PROMISE_SOLID_BLOCK", default: 4 << 20)[0]
            bytes = try integers("KAITOFINDER_PROBE_PROMISE_BYTES", default: 16_384)
            iterations = try integers("KAITOFINDER_PROBE_ITERATIONS", default: 5)[0]
        }

        private static func invalid(_ message: String) -> NSError {
            NSError(domain: "PromiseDragProbeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }

        /// 行の名前と、その行に入る file の数。file そのものの行は 0。書庫にもこの順番で入れる。
        func rows(_ shape: Shape) -> [(name: String, files: Int)] {
            switch shape {
            case .files: (0..<files).map { (String(format: "item-%06d.bin", $0), 0) }
            case .solid: (0..<solidRows).map { (String(format: "item-%06d.bin", $0), 0) }
            case .folders: (0..<folders).map { ("folder\($0)", folderFiles) }
            case .mixed: [("folder", folderFiles), ("readme.txt", 0)]
            case .behind: (0..<smallRows).map { (name: String(format: "item-%06d.bin", $0), files: 0) } + [(name: "folder", files: folderFiles)]
            }
        }
    }

    /// process の thread 数とメモリを別の thread で調べ続け、最大値を残す。
    private final class Sampler: Sendable {
        struct Peak {
            var threads = 0, running = 0, resident = 0, footprint = 0
        }
        private let peak = Mutex(Peak())
        private let stopped = Mutex(false)
        private let finished = DispatchSemaphore(value: 0)

        init() {
            Thread.detachNewThread { [self] in
                while !stopped.withLock({ $0 }) {
                    sample()
                    usleep(1_000)
                }
                finished.signal()
            }
        }

        private func sample() {
            var task = proc_taskinfo(), info = task_vm_info_data_t()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            guard proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &task, size) == size else { return }
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            let footprint = status == KERN_SUCCESS ? Int(info.phys_footprint) : 0
            peak.withLock {
                $0.threads = max($0.threads, Int(task.pti_threadnum))
                $0.running = max($0.running, Int(task.pti_numrunning))
                $0.resident = max($0.resident, Int(task.pti_resident_size))
                $0.footprint = max($0.footprint, footprint)
            }
        }

        func stop() -> Peak {
            stopped.withLock { $0 = true }
            finished.wait()
            return peak.withLock { $0 }
        }
    }

    private static func processorTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000
    }

    /// 一割ほど縮む本文。file ごとに違う内容にする。
    private static func payload(_ index: Int, count: Int) -> Data {
        var state = UInt32(truncatingIfNeeded: index) &* 2_654_435_761 | 1
        return Data((0..<count).map { _ in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state) & 0x7f
        })
    }

    /// `solidBlock` を渡すと、その byte 数ごとの solid block に分けた 7z を作る。
    @concurrent private static func makeArchive(_ rows: [(name: String, files: Int)], bytes: Int, solidBlock: Int?,
                                                in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent(solidBlock == nil ? "drag.zip" : "drag.7z")
        let options = WriterOptions(sevenZipSolid: solidBlock.map { SevenZipSolidMode.on(blockSize: UInt64($0)) } ?? .off)
        let writer = try ArchiveWriter.create(url: url, format: solidBlock == nil ? .zip : .sevenZip, options: options)
        // 本文を作る時間を抑えるため、内容は 64 種類を繰り返す。
        let payloads = (0..<64).map { payload($0, count: bytes) }
        var index = 0
        for row in rows {
            let names = row.files == 0 ? [row.name] : (0..<row.files).map { String(format: "%@/d%02d/item-%06d.bin", row.name, $0 / 200, $0) }
            for name in names {
                try writer.add(data: payloads[index % payloads.count], as: name)
                index += 1
            }
        }
        try writer.finish()
        return url
    }

    @MainActor func testDragWhenEnabled() async throws {
        let configuration = try Configuration()
        print("PROBE-PROMISE-HEADER\tversion\tshape\titeration\trows\tfiles\tbytes\twall_ms\tcpu_ms\tpeak_threads\tpeak_running\tpeak_rss_mib\tpeak_footprint_mib")
        for shape in configuration.shapes {
            for bytes in configuration.bytes {
                let rows = configuration.rows(shape), files = rows.reduce(0) { $0 + max(1, $1.files) }
                let directory = try ArchiveTestDirectory()
                let archive = try await Self.makeArchive(rows, bytes: bytes, solidBlock: shape == .solid ? configuration.solidBlock : nil,
                                                         in: directory.url)
                for iteration in 0...configuration.iterations {
                    let output = directory.url.appendingPathComponent("out-\(iteration)", isDirectory: true)
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                    let session = try ArchiveSession(url: archive)
                    let entries = await session.snapshot().entries
                    if shape == .solid, iteration == 0 {
                        print("PROBE-PROMISE-GROUPS", rows.count, bytes, Set(entries.map(\.solidGroup)).count, separator: "\t")
                    }
                    let positions = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0.index) })
                    try await drag(rows, positions: positions, from: session, to: output, columns: { wall, cpu, peak in
                        func mebibytes(_ value: Int) -> String { String(format: "%.1f", Double(value) / 1_048_576) }
                        print(["PROBE-PROMISE", "1", shape.rawValue, String(iteration), String(rows.count), String(files), String(bytes),
                               String(format: "%.3f", wall), String(format: "%.3f", cpu), String(peak.threads), String(peak.running),
                               mebibytes(peak.resident), mebibytes(peak.footprint)].joined(separator: "\t"))
                        fflush(stdout)
                    })
                    await session.close()
                    XCTAssertEqual(try Self.fileCount(output), files)
                    try FileManager.default.removeItem(at: output)
                }
            }
        }
    }

    private static func fileCount(_ root: URL) throws -> Int {
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]))
        var count = 0
        for case let url as URL in enumerator {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { count += 1 }
        }
        return count
    }

    /// Finder が行ごとに書き出しを頼むのと同じく、すべての行を続けて queue へ積む。
    @MainActor private func drag(_ rows: [(name: String, files: Int)], positions: [String: Int], from session: ArchiveSession,
                                 to output: URL, columns: (Double, Double, Sampler.Peak) -> Void) async throws {
        let queue = ArchivePromiseExtractionQueue(), completed = expectation(description: "Promises")
        completed.expectedFulfillmentCount = rows.count
        let jobs = rows.map { row in
            ArchivePromiseExtractionQueue.Job(
                payload: .init(archiveURL: session.sourceURL, generation: session.generation,
                               entryIndex: positions[row.name], path: row.name, isDirectory: row.files > 0),
                session: session, url: output.appendingPathComponent(row.name), progress: Progress(), didWrite: nil,
                completion: { error in
                    XCTAssertNil(error)
                    completed.fulfill()
                })
        }
        let sampler = Sampler(), cpu = Self.processorTime(), start = ContinuousClock.now
        for job in jobs { queue.enqueue(job) }
        await fulfillment(of: [completed], timeout: 3_600)
        let duration = start.duration(to: .now), used = Self.processorTime() - cpu, peak = sampler.stop()
        columns(Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15, used, peak)
    }
}
