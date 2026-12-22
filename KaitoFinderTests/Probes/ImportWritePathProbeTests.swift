import Darwin
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 多数の小さな file を足すときの、書き込みに入る前の時間を測る。KAITOFINDER_PERFORMANCE_PROBES=1 に加えて file 数を渡したときだけ動く。
/// - KAITOFINDER_PROBE_IMPORT_FILES: 追加計画（確認なし・確認つき）、session への追加、作成前の検査
/// - KAITOFINDER_PROBE_STAGING_FILES: xattr を 3 つ持つ file の予約（退避）
/// - KAITOFINDER_PROBE_ITERATIONS: 繰り返す回数（既定 5）。先頭に暖機の 1 回（iteration 0）を足す
///
/// 出力は `PROBE-IMPORT` の行（版、操作、段階、回、file 数、ミリ秒）。変更前の tree へ単独で複写して比べるため、
/// どちらの tree にもある API だけを使い、上の三つは TestEnvironment の enum ではなく文字列で読む。
nonisolated final class ImportWritePathProbeTests: XCTestCase {
    #if DEBUG
    private final class Stages: Sendable {
        private let durations = Mutex<[ArchiveStageDiagnostics.Stage: Duration]>([:])

        func record(_ event: ArchiveStageDiagnostics.Event) {
            if case .ended(_, let stage, let duration) = event { durations.withLock { $0[stage, default: .zero] += duration } }
        }

        func print(_ stages: [ArchiveStageDiagnostics.Stage], operation: String, iteration: Int, files: Int) {
            let measured = durations.withLock { $0 }
            for stage in stages {
                guard let duration = measured[stage] else { XCTFail("Missing stage: \(operation)/\(stage.rawValue)"); continue }
                ImportWritePathProbeTests.line(operation, stage: stage.rawValue, iteration: iteration, files: files, duration: duration)
            }
        }
    }

    private static func line(_ operation: String, stage: String, iteration: Int, files: Int, duration: Duration) {
        let ms = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
        ArchiveProbeTrace.line(["PROBE-IMPORT", "1", operation, stage, String(iteration), String(files),
                                String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), ms)].joined(separator: "\t"))
    }

    private static func configuration(_ key: String) throws -> (files: Int, iterations: Int) {
        let environment = ProcessInfo.processInfo.environment
        guard TestEnvironment.isEnabled(.performanceProbes), let text = environment[key] else {
            throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 and \(key) to run this probe")
        }
        let iterations = environment["KAITOFINDER_PROBE_ITERATIONS"] ?? "5"
        guard let files = Int(text), files > 0, let count = Int(iterations), count > 0 else {
            throw NSError(domain: "ImportWritePathProbeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(key)=\(text) iterations=\(iterations)"])
        }
        ArchiveProbeTrace.line("PROBE-IMPORT-HEADER\tversion\toperation\tstage\titeration\tfiles\tduration_ms")
        return (files, count)
    }

    /// 1,000 file ごとのフォルダに分けた小さな file。列挙の順が名前の順にならないよう、番号を並べ替えて名付ける。
    @concurrent private static func makeFiles(_ count: Int, in root: URL, attributes: [String: Data] = [:]) async throws {
        // GyoshukuKit の入力の同一性の検査は atime >= mtime を求めるので、2 つの時刻を一緒に設定する。
        func setTimes(_ url: URL) throws {
            var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000, tv_nsec: 0)]
            guard utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW) == 0 else { throw ExtractionFailure.system(errno) }
        }
        var folders = [root]
        for index in 0..<count {
            let folder = root.appendingPathComponent(String(format: "d%04d", index / 1_000), isDirectory: true)
            if index % 1_000 == 0 {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                folders.append(folder)
            }
            let url = folder.appendingPathComponent(String(format: "item-%03d-%07d.txt", index &* 617 % 1_000, index))
            try Data("contents \(index)".utf8).write(to: url)
            for (name, value) in attributes {
                let status = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
                guard status == 0 else { throw ExtractionFailure.system(errno) }
            }
            try setTimes(url)
        }
        for folder in folders { try setTimes(folder) }
    }

    private static func seedArchive(in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("seed.zip")
        let writer = try ArchiveWriter.create(url: url, format: .zip)
        try writer.add(data: Data([42]), as: "seed.txt")
        try writer.finish()
        return url
    }

    /// 作成の開始から最初の file を足す直前まで。保存先が既にあるので、作成元の一件ごとの同一性の検査も含む。
    @concurrent private static func creationPreparation(source: URL, destination: URL) async throws -> Duration {
        let first = Mutex<ContinuousClock.Instant?>(nil), progress = Progress(), start = ContinuousClock.now
        do {
            _ = try ArchiveImportTransaction.willAddFileForTesting.withValue({ _ in
                first.withLock { if $0 == nil { $0 = .now } }
                progress.cancel()
            }) {
                try ArchiveCreationTransaction.run(plan: .init(sources: [source], destination: destination, format: .zip), progress: progress)
            }
            XCTFail("Creation must stop at the first file")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        return start.duration(to: try XCTUnwrap(first.withLock { $0 }))
    }

    @concurrent private static func directPlan(_ source: URL, existing: [ArchiveEntry], stages: Stages) async throws -> ArchiveImportPlan {
        try ArchiveStageDiagnostics.observer.withValue({ stages.record($0) }) {
            try ArchiveStageDiagnostics.measure(.planBuild) {
                try ArchiveImportPlan.build(urls: [source], folder: "", existing: existing, progress: Progress())
            }
        }
    }
    #endif

    @MainActor func testImportPlanningWhenEnabled() async throws {
        #if DEBUG
        let (files, iterations) = try Self.configuration("KAITOFINDER_PROBE_IMPORT_FILES")
        let directory = try ArchiveTestDirectory(), source = directory.url.appendingPathComponent("source", isDirectory: true)
        try await Self.makeFiles(files, in: source)
        let seed = try Self.seedArchive(in: directory.url), existing = try ArchiveReader.open(url: seed).entries
        let resolver: ArchiveImportConflict.Resolver = { conflict in
            XCTFail("Unexpected conflict: \(conflict.path)")
            return .init(choice: .skip)
        }
        for iteration in 0...iterations {
            let direct = Stages()
            let built = try await Self.directPlan(source, existing: existing, stages: direct)
            direct.print([.planBuild], operation: "plan_direct", iteration: iteration, files: files)

            let resolving = Stages()
            let resolved = try await ArchiveStageDiagnostics.observer.withValue({ resolving.record($0) }) {
                try await ArchiveImportPlan.resolving(urls: [source], folder: "", existing: existing, archive: seed, generation: 0,
                    progress: Progress(), options: .init(), resolver: resolver)
            }
            resolving.print([.planBuild], operation: "plan_resolver", iteration: iteration, files: files)
            XCTAssertTrue(built.failures.isEmpty && resolved.failures.isEmpty)
            XCTAssertEqual(built.items.filter { !$0.isDirectory }.count, files)
            XCTAssertEqual(resolved.items.count, built.items.count)

            let preparation = try await Self.creationPreparation(source: source, destination: seed)
            Self.line("creation_prepare", stage: "total", iteration: iteration, files: files, duration: preparation)
        }
        for (operation, resolver) in [("append_direct", nil), ("append_resolver", resolver)] as [(String, ArchiveImportConflict.Resolver?)] {
            for iteration in 0...iterations {
                let archive = directory.url.appendingPathComponent("import.zip"), stages = Stages()
                try FileManager.default.copyItem(at: seed, to: archive)
                let session = try ArchiveSession(url: archive)
                let result = try await ArchiveStageDiagnostics.observer.withValue({ stages.record($0) }) {
                    let total = ArchiveStageDiagnostics.begin(.total)
                    defer { total?.end() }
                    return try await session.append(urls: [source], to: "", progress: Progress(), resolveConflict: resolver)
                }
                XCTAssertTrue(result.failures.isEmpty)
                XCTAssertNil(result.reloadFailure)
                stages.print([.planBuild, .planValidation, .mutate, .commit, .entryComparison, .total],
                             operation: operation, iteration: iteration, files: files)
                await session.close()
                try FileManager.default.removeItem(at: archive)
            }
        }
        #else
        throw XCTSkip("Stage probes require DEBUG")
        #endif
    }

    @MainActor func testStagingWhenEnabled() async throws {
        #if DEBUG
        let (files, iterations) = try Self.configuration("KAITOFINDER_PROBE_STAGING_FILES")
        let directory = try ArchiveTestDirectory(), source = directory.url.appendingPathComponent("source", isDirectory: true)
        let tags = try PropertyListSerialization.data(fromPropertyList: ["Blue\n4"], format: .binary, options: 0)
        let origins = try PropertyListSerialization.data(fromPropertyList: ["https://example.com/file", "https://example.com/"], format: .binary, options: 0)
        try await Self.makeFiles(files, in: source, attributes: [
            "com.apple.metadata:_kMDItemUserTags": tags, "com.apple.metadata:kMDItemWhereFroms": origins,
            ExtractionQuarantine.name: Data("0081;12345678;ImportWritePathProbeTests;".utf8)
        ])
        let plan = try ArchiveImportPlan.build(urls: [source], folder: "", existing: [], progress: Progress())
        XCTAssertEqual(plan.items.filter { !$0.isDirectory }.count, files)
        let editor = ArchivePendingEditor(registry: StagingRegistry(root: directory.url.appendingPathComponent("Staging"))), copies = Mutex(0)
        editor.didCopyStagingBytes = { _ in copies.withLock { $0 += 1 } }
        for iteration in 0...iterations {
            let start = ContinuousClock.now
            let additions = try await editor.stage(plan.items, progress: Progress())
            let duration = start.duration(to: .now)
            Self.line("reserve_with_xattrs", stage: "stage", iteration: iteration, files: files, duration: duration)
            XCTAssertEqual(additions.count, plan.items.count)
            await editor.reset()?.removeWhenUnused()
        }
        XCTAssertEqual(copies.withLock { $0 }, 0, "The probe must measure cloned files")
        #else
        throw XCTSkip("Stage probes require DEBUG")
        #endif
    }
}
