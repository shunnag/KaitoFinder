import Darwin
import Foundation
import KaitoKit
import XCTest
@testable import KaitoFinder

/// 多数の小さい file の展開を、直列と並列で測る。KAITOFINDER_PERFORMANCE_PROBES=1 のときだけ動く。
/// - KAITOFINDER_PROBE_EXTRACT_FILES: file の数（既定 50000）
/// - KAITOFINDER_PROBE_EXTRACT_BYTES: 一つの file の byte 数（既定 256）
/// - KAITOFINDER_PROBE_EXTRACT_ITERATIONS: 直列と並列の組を繰り返す回数（既定 1）
///
/// 壁時計は他の作業で揺れるので、process の CPU 時間（user と sys）も出す。reader を開く時間は含めない。
nonisolated final class ExtractionPerformanceProbeTests: XCTestCase {
    private static func integer(_ key: String, default fallback: Int) throws -> Int {
        guard let text = ProcessInfo.processInfo.environment[key] else { return fallback }
        guard let value = Int(text), value > 0 else {
            throw NSError(domain: "ExtractionPerformanceProbeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(key)=\(text)"])
        }
        return value
    }

    private static func processorTimes() -> (user: Double, system: Double) {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ value: timeval) -> Double { Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000 }
        return (seconds(usage.ru_utime), seconds(usage.ru_stime))
    }

    func testFiftyThousandFileZIPSerialVersusParallel() throws {
        guard TestEnvironment.isEnabled(.performanceProbes) else {
            throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 to run extraction throughput probes")
        }
        let count = try Self.integer("KAITOFINDER_PROBE_EXTRACT_FILES", default: 50_000)
        let bytes = try Self.integer("KAITOFINDER_PROBE_EXTRACT_BYTES", default: 256)
        let iterations = try Self.integer("KAITOFINDER_PROBE_EXTRACT_ITERATIONS", default: 1)
        let fixture = try ScenarioFixture(script: ScenarioFixture.zipScript(count: count, size: bytes))
        let workers = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8))
        print("PROBE-EXTRACT-HEADER\tversion\tmode\titeration\tworkers\tfiles\tbytes\twall_s\tuser_s\tsys_s")
        for iteration in 1...iterations {
            var durations: [Double] = []
            for (name, execution) in [("serial", ExtractionExecution.serial), ("parallel", .parallel(workers: workers))] {
                let destination = fixture.root.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
                let reader = try ArchiveReader.open(url: fixture.archive), progress = Progress()
                let start = Date(), before = Self.processorTimes()
                let result = try ExtractionService.extractResolved(reader.entries, reader: reader, to: destination, progress: progress,
                    request: .init(quarantine: nil, execution: execution), environment: .testing)
                let elapsed = Date().timeIntervalSince(start), after = Self.processorTimes()
                durations.append(elapsed)
                XCTAssertFalse(result.cancelled)
                XCTAssertTrue(result.failures.isEmpty)
                XCTAssertEqual(result.written.count, count + 21)
                XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
                print(["PROBE-EXTRACT", "1", name, String(iteration), String(name == "serial" ? 1 : workers), String(count), String(bytes),
                       String(format: "%.3f", elapsed), String(format: "%.3f", after.user - before.user),
                       String(format: "%.3f", after.system - before.system)].joined(separator: "\t"))
                try FileManager.default.removeItem(at: destination)
            }
            print(String(format: "ZIP speedup: %.2fx", durations[0] / durations[1]))
        }
    }
}
