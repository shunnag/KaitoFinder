import Foundation
@testable import GyoshukuKit
@_spi(TarEditLayout) @_spi(SevenZipEditLayout) import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 読み取りの実行方針（電力の使用方針・並列数の指定・辞書上限）が、設定から ReaderOptions と展開の worker 数へ伝わることを確かめる。
/// Reference は、方針を一つの値にまとめる前の規則の写し。変更の前後を同じ表で比べる。
nonisolated final class ExecutionPolicyTests: XCTestCase {
    private typealias Key = ArchivePreferencesStore.Key

    private enum Reference {
        static func readerOptions(password: String?, scope: ArchiveKeyDerivationScope?, defaults: UserDefaults,
                                  hardware: ArchiveHardware, verification: Bool) -> ReaderOptions {
            var options = ReaderOptions(limits: ReadLimits(maxEntrySize: 1 << 40, maxTotalUncompressedSize: 4 << 40),
                                        password: password, appleDoublePolicy: .expose)
            options.keyDerivationScope = scope
            options.expansionLimit = ArchiveExpansionLimit(minimumAllowance: 1 << 30, maximumRatio: 1024)
            options.limits.maxDictionarySize = hardware.dictionarySize(for: ArchivePreferencesStore.storedDictionaryLimitGiB(defaults: defaults))
            options.decodePowerPolicy = ArchivePreferencesStore.storedPowerPolicy(defaults: defaults).decodePolicy
            options.recordsTarEditLayout = true
            options.recordsSevenZipEditLayout = true
            if verification { options.lazyLocalHeaders = false }
            return options
        }

        static func workerCount(_ execution: ExtractionExecution, entries: [ArchiveEntry], hasSources: Bool, automaticThreads: Int,
                                dictionarySize: UInt64) -> Int {
            if case .serial = execution { return 1 }
            guard dictionarySize <= 1 << 30, !hasSources, entries.allSatisfy({
                ($0.kind == .file || $0.kind == .directory) && $0.pendingID == nil && $0.uncompressedSize != nil
            }) else { return 1 }
            let files = entries.filter { $0.kind == .file }
            let buckets = files.filter { $0.solidGroup < 0 }.count + Set(files.map(\.solidGroup).filter { $0 >= 0 }).count
            switch execution {
            case .serial: return 1
            case .automatic:
                guard files.count >= 64, files.reduce(UInt64(0), { $0 + ($1.uncompressedSize ?? 0) }) >= 8 << 20 else { return 1 }
                return max(1, min(automaticThreads, buckets))
            case .parallel(let workers): return max(1, min(workers, buckets))
            }
        }
    }

    /// ReaderOptions は Equatable ではない。非公開の項目も含めて、すべての保存値を文字列で比べる。
    private func assertEqual(_ options: ReaderOptions, _ expected: ReaderOptions, _ message: String,
                             file: StaticString = #filePath, line: UInt = #line) {
        func fields(_ options: ReaderOptions) -> [String: String] {
            Dictionary(uniqueKeysWithValues: Mirror(reflecting: options).children.map { ($0.label ?? "", String(reflecting: $0.value)) })
        }
        XCTAssertEqual(fields(options), fields(expected), message, file: file, line: line)
        XCTAssertTrue(options.keyDerivationScope === expected.keyDerivationScope, message, file: file, line: line)
    }

    /// 保存値（nil は未設定）と物理メモリの組。使えない辞書上限と、辞書上限を下げる物理メモリも含む。
    private func forEachStoredPolicy(_ body: (ArchivePreferencesTestDefaults, ArchiveHardware, String) throws -> Void) throws {
        var powers: [ArchivePreferences.PowerPolicy?] = ArchivePreferences.PowerPolicy.allCases
        powers.append(nil)
        for power in powers {
            for (limit, threads) in [(nil, nil), (1, 3), (8, nil), (8, 5), (2, 1024)] as [(Int?, Int?)] {
                let suite = try ArchivePreferencesTestDefaults()
                if let power { suite.defaults.set(power.rawValue, forKey: Key.powerPolicy) }
                if let limit { suite.defaults.set(limit, forKey: Key.dictionaryLimit) }
                if let threads { suite.defaults.set(threads, forKey: Key.compressionThreads) }
                for memory in [16, 32, 128] as [UInt64] {
                    try body(suite, ArchiveHardware(processors: 8, memory: memory << 30, automaticThreads: 8),
                             "power=\(power?.rawValue ?? "nil") limit=\(limit ?? 0) threads=\(threads ?? 0) memory=\(memory)")
                }
            }
        }
    }

    func testReaderOptionsFollowTheStoredPreferences() throws {
        let scope = ArchiveKeyDerivationScope.kaitoFinder()
        try forEachStoredPolicy { suite, hardware, message in
            for (password, scope) in [(nil, nil), ("secret", scope)] as [(String?, ArchiveKeyDerivationScope?)] {
                let options = ReaderOptions.kaitoFinder(password: password, keyDerivationScope: scope,
                                                        defaults: suite.defaults, hardware: hardware)
                assertEqual(options, Reference.readerOptions(password: password, scope: scope, defaults: suite.defaults,
                                                             hardware: hardware, verification: false), message)
                // 並列数の指定は圧縮とパスワードの検証のためのもので、reader の復号には渡さない。
                XCTAssertNil(options.decodeThreads, message)
                let verification = ReaderOptions.kaitoFinderVerification(password: password, keyDerivationScope: scope,
                                                                         defaults: suite.defaults, hardware: hardware)
                assertEqual(verification, Reference.readerOptions(password: password, scope: scope, defaults: suite.defaults,
                                                                  hardware: hardware, verification: true), message)
            }
        }
        // 引数を省くと、標準の保存先と今の機械を使う。
        assertEqual(.kaitoFinder(), Reference.readerOptions(password: nil, scope: nil, defaults: .standard,
                                                            hardware: .current, verification: false), "defaults")
    }

    #if DEBUG
    func testEveryReaderOptionsFactoryCountsOneConstruction() throws {
        let suite = try ArchivePreferencesTestDefaults()
        func constructions(_ body: () -> Void) -> Int {
            let before = ReaderOptions.kaitoFinderOpenCount.withLock { $0 }
            body()
            return ReaderOptions.kaitoFinderOpenCount.withLock { $0 } - before
        }
        XCTAssertEqual(constructions { _ = ReaderOptions.kaitoFinder() }, 1)
        XCTAssertEqual(constructions { _ = ReaderOptions.kaitoFinder(password: "p", defaults: suite.defaults) }, 1)
        XCTAssertEqual(constructions { _ = ReaderOptions.kaitoFinderVerification() }, 1)
        let policy = ArchiveExecutionPolicy(preferences: .init())
        XCTAssertEqual(constructions { _ = ReaderOptions.kaitoFinder(policy: policy) }, 1)
    }
    #endif

    @MainActor func testPolicyFromPreferencesGivesTheReaderOptionsOfTheStoredPreferences() throws {
        let scope = ArchiveKeyDerivationScope.kaitoFinder()
        try forEachStoredPolicy { suite, hardware, message in
            let preferences = ArchivePreferencesStore(defaults: suite.defaults).preferences
            let policy = ArchiveExecutionPolicy(preferences: preferences, hardware: hardware)
            XCTAssertEqual(policy.powerPolicy, preferences.powerPolicy, message)
            XCTAssertEqual(policy.explicitThreads ?? 0, preferences.compressionThreads, message)
            XCTAssertEqual(policy.explicitThreads, (suite.defaults.object(forKey: Key.compressionThreads) as? NSNumber)?.intValue, message)
            for (password, scope) in [(nil, nil), ("secret", scope)] as [(String?, ArchiveKeyDerivationScope?)] {
                let options = ReaderOptions.kaitoFinder(password: password, keyDerivationScope: scope, policy: policy)
                assertEqual(options, Reference.readerOptions(password: password, scope: scope, defaults: suite.defaults,
                                                             hardware: hardware, verification: false), message)
                XCTAssertNil(options.decodeThreads, message)
            }
        }
    }

    /// 一回の drag で使う thread の数は、固定の上限を持たない。1 GiB より大きい辞書を許すときは、物理メモリに収まる数に減らす。
    func testPromiseThreadsFollowTheHardwareAndTheDictionaryLimit() {
        for (automatic, memory, limit, expected) in [
            (1, 16, 1, 1), (4, 16, 1, 4), (10, 16, 1, 10), (36, 128, 1, 36), (128, 512, 1, 128), (0, 16, 1, 1),
            // 物理メモリの 1/4 に収まらない 8 GiB の設定は、1 GiB に下がる。
            (10, 16, 8, 10), (10, 32, 8, 4), (3, 32, 8, 3), (36, 128, 8, 16), (128, 512, 8, 64)
        ] {
            let hardware = ArchiveHardware(processors: 8, memory: UInt64(memory) << 30, automaticThreads: automatic)
            let policy = ArchiveExecutionPolicy(preferences: .init(compressionThreads: 7, dictionaryLimitGiB: limit), hardware: hardware)
            XCTAssertEqual(policy.promiseThreads(on: hardware), expected, "\(automatic) threads, \(memory) GiB, limit \(limit)")
        }
        for power in ArchivePreferences.PowerPolicy.allCases {
            let asked = Mutex<[CompressionPowerPolicy]>([])
            WriterOptions.$testingAutomaticThreads.withValue({ actual in
                asked.withLock { $0.append(actual) }
                return 5
            }) {
                XCTAssertEqual(ArchiveExecutionPolicy(preferences: .init(powerPolicy: power)).promiseThreads(), 5)
            }
            XCTAssertEqual(asked.withLock { $0 }, [power.writerPolicy])
        }
    }

    /// 開いた後の設定の変更は、次の展開から使う。辞書上限は、reader を開いたときの値のまま。
    @MainActor func testSessionPolicyFollowsTheCurrentDocumentPreferences() async throws {
        let archives = [try ScenarioFixture(script: ScenarioFixture.zipScript(count: 1, size: 1)),
                        try ScenarioFixture(script: "with tarfile.open(p, 'w') as t: t.addfile(tarfile.TarInfo('empty'))", suffix: "tar")]
        for fixture in archives {
            let current = Mutex(ArchivePreferences())
            let session = try ArchiveSession(url: fixture.archive, writerOptions: { format in current.withLock { $0.writerOptions(for: format) } })
            for power in ArchivePreferences.PowerPolicy.allCases {
                for threads in [0, 1, 7] {
                    let preferences = ArchivePreferences(compressionThreads: threads, powerPolicy: power, dictionaryLimitGiB: 8)
                    current.withLock { $0 = preferences }
                    XCTAssertEqual(session.executionPolicy, ArchiveExecutionPolicy(
                        powerPolicy: power, explicitThreads: threads == 0 ? nil : threads, dictionarySize: session.dictionarySizeLimit))
                    let environment = ExtractionEnvironment(session: session)
                    XCTAssertEqual(environment.powerPolicy, session.writerOptions(session.passwordFormat ?? .zip).powerPolicy)
                    XCTAssertEqual(environment.powerPolicy, power.writerPolicy)
                    XCTAssertEqual(environment.dictionarySize, session.dictionarySizeLimit)
                }
            }
            await session.close()
        }
    }

    func testExtractionWorkerCountsMatchTheReferenceRule() {
        func files(_ count: Int, size: UInt64?, group: (Int) -> Int = { _ in -1 }) -> [ArchiveEntry] {
            (0..<count).map { archiveColumnEntry("d/f\($0)", index: $0, size: size, solidGroup: group($0)) }
        }
        let large = files(80, size: 131_072)
        func adding(_ entry: ArchiveEntry) -> [ArchiveEntry] { large + [entry] }
        let selections: [(String, [ArchiveEntry])] = [
            ("empty", []), ("large", large), ("63 files", files(63, size: 1 << 20)),
            ("64 files at 8 MiB", files(64, size: 131_072)), ("64 files below 8 MiB", files(64, size: 131_071)),
            ("tiny", files(80, size: 1)), ("unknown size", adding(archiveColumnEntry("u", index: 80, size: nil))),
            ("one group", files(80, size: 131_072) { _ in 0 }), ("three groups", files(80, size: 131_072) { $0 % 3 }),
            ("groups and independent files", files(80, size: 131_072) { $0 < 70 ? $0 % 2 : -1 }),
            ("with folder", adding(archiveColumnEntry("d/", index: 80, kind: .directory, size: 0))),
            ("symlink", adding(archiveColumnEntry("s", index: 80, kind: .symlink))),
            ("hard link", adding(archiveColumnEntry("h", index: 80, kind: .hardlink))),
            ("other", adding(archiveColumnEntry("o", index: 80, kind: .other))),
            ("pending", adding(archiveColumnEntry("p", index: 80, formatSpecific: ["kaitofinder.pending": UUID().uuidString])))
        ]
        let executions: [ExtractionExecution] = [.automatic, .serial, .parallel(workers: 0), .parallel(workers: 1),
                                                 .parallel(workers: 4), .parallel(workers: 1_000)]
        for (name, entries) in selections {
            for execution in executions {
                for threads in [1, 4, 36, 128] {
                    for (hasSources, gib) in [(false, 1), (false, 8), (true, 1)] as [(Bool, UInt64)] {
                        let hardware = ArchiveHardware(processors: threads, memory: 128 << 30, automaticThreads: threads)
                        XCTAssertEqual(
                            execution.workerCount(entries: entries, hasSources: hasSources, hardware: hardware, dictionarySize: gib << 30),
                            Reference.workerCount(execution, entries: entries, hasSources: hasSources, automaticThreads: threads,
                                                  dictionarySize: gib << 30),
                            "\(name) \(execution) threads=\(threads) sources=\(hasSources) dictionary=\(gib)")
                    }
                }
            }
        }
    }

    private enum Route: CaseIterable { case selection, payloads, pending }

    /// 選択・payload・保存前の投影のどの入口も、文書の設定の電力方針で自動の並列数を一度だけ求め、その数の worker で書く。
    /// 並列数の指定は展開では使わない。保存前の投影は直列で、並列数を求めない。
    @MainActor func testEveryExtractionRouteUsesThePowerPolicyOfItsSession() async throws {
        let fixture = try ScenarioFixture(script: ScenarioFixture.zipScript(count: 80, size: 131_072))
        for route in Route.allCases {
            for (policy, threads) in zip(ArchivePreferences.PowerPolicy.allCases, [0, 2, 7]) {
                let preferences = ArchivePreferences(compressionThreads: threads, powerPolicy: policy)
                let session = try ArchiveSession(url: fixture.archive, writerOptions: { preferences.writerOptions(for: $0) })
                let entries = await session.snapshot().entries
                if route == .pending {
                    session.setPendingReadSnapshot(try .init(base: entries, generation: session.generation, changes: .init(),
                                                             staging: nil, nameSyntax: .portable))
                }
                let output = try fixture.folder("\(route)-\(policy)")
                let asked = Mutex<[CompressionPowerPolicy]>([]), meter = ExtractionThreadMeter()
                defer { meter.release() }
                let payload = ArchiveEntryPayload(archiveURL: fixture.archive, generation: session.generation, entryIndex: 0,
                                                  path: "root/", isDirectory: true)
                let operation = WriterOptions.$testingAutomaticThreads.withValue({ actual in
                    asked.withLock { $0.append(actual) }
                    return 3
                }) {
                    Task { () async throws -> ExtractionResult in
                        if route == .payloads {
                            return try await ExtractionService.extract([payload], from: session, to: output, progress: Progress(),
                                                                       didWrite: { _ in meter.enter() })
                        }
                        return try await ExtractionService.extract(ExtractionSelection(entries: entries), from: session, to: output,
                                                                   didWrite: { _ in meter.enter() })
                    }
                }
                let expected = route == .pending ? 1 : 3
                try await waitUntil { meter.active == expected }
                try await assertStays({ meter.active == expected }, for: .milliseconds(100), "\(route) \(policy)")
                meter.release()
                let result = try await operation.value
                XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
                XCTAssertEqual(result.written.count, entries.count)
                XCTAssertEqual(asked.withLock { $0 }, route == .pending ? [] : [policy.writerPolicy], "\(route)")
                await session.close()
            }
        }
    }

    /// 大きなフォルダを一つだけ drag すると、今の機械の自動の並列数をすべて使う。
    @MainActor func testOnePromisedFolderUsesEveryAutomaticThread() async throws {
        let fixture = try ScenarioFixture(script: ScenarioFixture.zipScript(count: 80, size: 131_072))
        let session = try ArchiveSession(url: fixture.archive), queue = ArchivePromiseExtractionQueue()
        let meter = ExtractionThreadMeter(), completed = expectation(description: "Folder promise")
        defer { meter.release() }
        let output = try fixture.folder("out").appendingPathComponent("root")
        queue.enqueue(.init(payload: .init(archiveURL: fixture.archive, generation: session.generation, entryIndex: 0,
                                           path: "root/", isDirectory: true),
            session: session, url: output, progress: Progress(), didWrite: { _ in meter.enter() }, completion: { error in
                XCTAssertNil(error)
                completed.fulfill()
            }))
        let expected = min(80, ArchiveHardware.current.automaticCompressionThreads())
        try await waitUntil { meter.active == expected }
        try await assertStays({ meter.active == expected }, for: .milliseconds(100))
        meter.release()
        await fulfillment(of: [completed], timeout: 30)
        XCTAssertEqual(try ScenarioFixture.files(under: output).count, 80)
        await session.close()
    }
}

/// 展開の didWrite で thread を止めて数える。実装の計数器に頼らずに、同時に本文を書いている thread の数を測る。
nonisolated final class ExtractionThreadMeter: @unchecked Sendable {
    private let condition = NSCondition()
    private var current = 0, peak = 0, released = false

    /// 今 enter() の中にいる thread の数。
    var active: Int { condition.withLock { current } }
    /// これまでに同時に enter() の中にいた thread の最大数。
    var maximum: Int { condition.withLock { peak } }

    /// release() まで呼び出した thread を止める。release() の後は、数えるだけで戻る。
    func enter() {
        condition.lock()
        defer { condition.unlock() }
        current += 1
        peak = max(peak, current)
        let deadline = Date(timeIntervalSinceNow: 30)
        while !released, condition.wait(until: deadline) {}
        if !released { XCTFail("展開の解除待ちが時間切れ") }
        current -= 1
    }

    func release() {
        condition.withLock {
            released = true
            condition.broadcast()
        }
    }
}
