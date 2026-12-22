import Darwin
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 読み出しの準備にかかる時間を測る。KAITOFINDER_PERFORMANCE_PROBES=1 に加えて、項目数を渡した probe だけが動く。
/// - KAITOFINDER_PROBE_READ_ENTRIES: 多数のフォルダの drag（promise の queue）と、フォルダごとの選択の解決。カンマで複数渡せる
/// - KAITOFINDER_PROBE_READ_FOLDERS: 上で drag するフォルダの数（既定 200）。一フォルダは 5 file
/// - KAITOFINDER_PROBE_ENCRYPTED_ENTRIES: 項目ごとに独立した AES の 7z の、パスワードの検証と全展開
/// - KAITOFINDER_PROBE_ITERATIONS: 繰り返す回数（既定 5）。先頭に暖機の 1 回（iteration 0）を足す
///
/// 出力は PROBE-READ の行（版、操作、段階、回、項目数、経過ミリ秒、process の CPU ミリ秒）。session は毎回開き直し、
/// 開く時間は含めない。変更前の tree へ単独で複写して比べるため、どちらの tree にもある API だけを使い、環境変数は
/// TestEnvironment の enum ではなく文字列で読む。
nonisolated final class ReadPathProbeTests: XCTestCase {
    private struct Sample {
        private let start = ContinuousClock.now
        private let cpu = Sample.processorTime()

        static func processorTime() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1_000
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000
        }

        func report(_ operation: String, stage: String, iteration: Int, entries: Int, until end: ContinuousClock.Instant? = nil) {
            let duration = start.duration(to: end ?? .now), used = end == nil ? Sample.processorTime() - cpu : nil
            let wall = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
            let locale = Locale(identifier: "en_US_POSIX")
            print(["PROBE-READ", "1", operation, stage, String(iteration), String(entries), String(format: "%.3f", locale: locale, wall),
                   used.map { String(format: "%.3f", locale: locale, $0) } ?? "-"].joined(separator: "\t"))
            fflush(stdout)
        }
    }

    private static func integers(_ key: String, default fallback: String? = nil) throws -> [Int] {
        let environment = ProcessInfo.processInfo.environment
        guard TestEnvironment.isEnabled(.performanceProbes), let text = environment[key] ?? fallback else {
            throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 and \(key) to run this probe")
        }
        let values = text.split(separator: ",").map { Int($0) ?? 0 }
        guard !values.isEmpty, values.allSatisfy({ $0 > 0 }) else {
            throw NSError(domain: "ReadPathProbeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(key)=\(text)"])
        }
        return values
    }

    private static func iterations() throws -> Int { try integers("KAITOFINDER_PROBE_ITERATIONS", default: "5")[0] }

    private static func header() { print("PROBE-READ-HEADER\tversion\toperation\tstage\titeration\tentries\twall_ms\tcpu_ms") }

    /// 先頭の folders 個のフォルダに 5 file ずつ、残りは 1,000 file ごとのフォルダに分ける。
    @concurrent private static func makeFolders(_ folders: Int, entries: Int, in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("entries-\(entries).zip")
        let writer = try ArchiveWriter.create(url: url, format: .zip, options: .init(compressionMethod: .stored, compressionThreads: 1))
        for index in 0..<entries {
            let name = index < folders * 5 ? "drag\(index / 5)/deep/item\(index % 5).txt"
                : String(format: "rest/group%04d/item-%07d.txt", index / 1_000, index)
            try writer.add(data: Data([UInt8(truncatingIfNeeded: index)]), as: name)
        }
        try writer.finish()
        return url
    }

    @MainActor func testFolderPromisesWhenEnabled() async throws {
        let counts = try Self.integers("KAITOFINDER_PROBE_READ_ENTRIES"), iterations = try Self.iterations()
        let folders = try Self.integers("KAITOFINDER_PROBE_READ_FOLDERS", default: "200")[0]
        Self.header()
        for count in counts {
            XCTAssertGreaterThanOrEqual(count, folders * 5)
            let directory = try ArchiveTestDirectory()
            let archive = try await Self.makeFolders(folders, entries: count, in: directory.url)
            for iteration in 0...iterations {
                // フォルダごとの解決。queue の worker と同じく、reader は最初の一回だけ複製する。
                let resolving = try ArchiveSession(url: archive)
                try await Self.resolveFolders(folders, in: resolving, iteration: iteration, entries: count)
                await resolving.close()

                let session = try ArchiveSession(url: archive), queue = ArchivePromiseExtractionQueue()
                let output = directory.url.appendingPathComponent("out-\(count)-\(iteration)", isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
                let first = Mutex<ContinuousClock.Instant?>(nil), completed = expectation(description: "Folder promises")
                completed.expectedFulfillmentCount = folders
                let sample = Sample()
                for index in 0..<folders {
                    queue.enqueue(.init(payload: Self.payload("drag\(index)", in: session), session: session,
                        url: output.appendingPathComponent("drag\(index)"), progress: Progress(),
                        didWrite: { _ in first.withLock { if $0 == nil { $0 = .now } } },
                        completion: { error in
                            XCTAssertNil(error)
                            completed.fulfill()
                        }))
                }
                await fulfillment(of: [completed], timeout: 7_200)
                sample.report("folder_promises", stage: "all_written", iteration: iteration, entries: count)
                sample.report("folder_promises", stage: "first_write", iteration: iteration, entries: count,
                              until: try XCTUnwrap(first.withLock { $0 }))
                await session.close()
                try FileManager.default.removeItem(at: output)
            }
        }
    }

    private static func payload(_ path: String, in session: ArchiveSession) -> ArchiveEntryPayload {
        .init(archiveURL: session.sourceURL, generation: session.generation, entryIndex: nil, path: path, isDirectory: true)
    }

    @concurrent private static func resolveFolders(_ folders: Int, in session: ArchiveSession, iteration: Int, entries: Int) async throws {
        var revision: ArchiveSession.ReadRevision?
        let sample = Sample()
        for index in 0..<folders {
            let resolved = try await session.resolveForPromiseExtraction([payload("drag\(index)", in: session)], reusing: revision)
            revision = resolved.revision
            XCTAssertEqual(resolved.selection.entries.count, 5)
        }
        sample.report("folder_resolve", stage: "total", iteration: iteration, entries: entries)
    }

    /// 1 KiB の項目が一つずつ独立した folder に入る 7z。鍵は書庫で一つなので、reader ごとの導出の重複が残りの差になる。
    @concurrent private static func makeEncrypted(_ entries: Int, in directory: URL) async throws -> URL {
        let url = directory.appendingPathComponent("encrypted.7z")
        let writer = try ArchiveWriter.create(url: url, format: .sevenZip, options: .init(sevenZipSolid: .off, password: "probe-password"))
        for index in 0..<entries {
            try writer.add(data: Data((0..<1_024).map { UInt8(truncatingIfNeeded: $0 &* index) }), as: "d\(index / 200)/item\(index).bin")
        }
        try writer.finish()
        return url
    }

    @MainActor func testEncryptedSevenZipWhenEnabled() async throws {
        let count = try Self.integers("KAITOFINDER_PROBE_ENCRYPTED_ENTRIES")[0], iterations = try Self.iterations()
        Self.header()
        let directory = try ArchiveTestDirectory(), archive = try await Self.makeEncrypted(count, in: directory.url)
        for iteration in 0...iterations {
            let session = try ArchiveSession(url: archive), entries = await session.snapshot().entries
            XCTAssertEqual(entries.count, count)
            XCTAssertTrue(entries.allSatisfy { $0.isEncrypted && $0.solidGroup < 0 })
            session.setPasswordPrompt(PasswordPrompts.fixed("probe-password"))
            let output = directory.url.appendingPathComponent("out-\(iteration)", isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let total = Sample(), unlock = Sample()
            let password = try await session.preparedPassword()
            unlock.report("encrypted_7z", stage: "verify", iteration: iteration, entries: count)
            XCTAssertEqual(password, "probe-password")
            let extraction = Sample()
            let result = try await ExtractionService.extract(ExtractionSelection(entries: entries), from: session, to: output)
            extraction.report("encrypted_7z", stage: "extract_all", iteration: iteration, entries: count)
            total.report("encrypted_7z", stage: "total", iteration: iteration, entries: count)
            XCTAssertTrue(result.failures.isEmpty)
            XCTAssertFalse(result.cancelled)
            await session.close()
            try FileManager.default.removeItem(at: output)
        }
    }
}
