import Foundation
@testable import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 取り込み（ArchiveImportTransaction.run）と新規作成（ArchiveCreationTransaction.run）が、一括追加の通知と失敗をどう扱うかを
/// 固定する。通知は willAddFileForTesting（willStart）・didCreditForTesting（progress）・didProcess（didFinish）で観測し、
/// 追加の失敗は GyoshukuKit の testingBeforeLstat で原因を選んで起こす。
nonisolated final class ArchiveAdditionBatchTests: XCTestCase {
    private final class Marker: Error, @unchecked Sendable {}

    /// 追加元は a.txt・Docs（フォルダ）・Docs/b.txt・c.txt の順に並ぶ。取り込みは既存の target フォルダに加える。
    private final class Fixture {
        static let items = ["a.txt", "Docs", "Docs/b.txt", "c.txt"]
        static let files = ["a.txt", "b.txt", "c.txt"]
        static let contents = ["a.txt": Data("first".utf8), "Docs/b.txt": Data("second".utf8), "c.txt": Data("third".utf8)]
        let directory: ArchiveTestDirectory
        let format: GyoshukuKit.ArchiveFormat
        let sources: [URL]
        let original: URL
        let output: URL
        private let before: Data

        init(_ format: GyoshukuKit.ArchiveFormat = .zip) throws {
            directory = try ArchiveTestDirectory()
            self.format = format
            let inputs = directory.url.appendingPathComponent("inputs", isDirectory: true)
            try FileManager.default.createDirectory(at: inputs.appendingPathComponent("Docs", isDirectory: true),
                                                    withIntermediateDirectories: true)
            for (path, bytes) in Self.contents { try bytes.write(to: inputs.appendingPathComponent(path)) }
            sources = ["a.txt", "Docs", "c.txt"].map { inputs.appendingPathComponent($0) }
            let suffix = "." + ArchiveCreationPlan.filenameExtension(for: format)
            original = directory.url.appendingPathComponent("original" + suffix)
            output = directory.url.appendingPathComponent("created" + suffix)
            let writer = try ArchiveWriter.create(url: original, format: format)
            try writer.add(data: Data("original".utf8), as: "original.txt")
            try writer.addDirectory("target")
            try writer.finish()
            before = try ArchiveOracle.digest(original)
        }

        /// 追加元を target フォルダに取り込み、加えた項目のパスを返す。
        @discardableResult func importSources(_ mode: ArchiveCapabilities.Mode, options: WriterOptions = WriterOptions(),
                                              progress: Progress = Progress(),
                                              didProcess: (@Sendable (Int) throws -> Void)? = nil) throws -> [String] {
            let entries = try ArchiveReader.open(url: original).entries
            let plan = try ArchiveImportPlan.build(urls: sources, folder: "target", existing: entries, progress: Progress(), format: format)
            XCTAssertTrue(plan.failures.isEmpty)
            return try ArchiveImportTransaction.run(plan: plan, archive: original, mode: mode, options: options, progress: progress,
                                                    didProcess: didProcess).addedPaths
        }

        /// 追加元から output を作る。existing を渡せば、その書庫の変換に追加元を加える。
        func create(options: WriterOptions = WriterOptions(), existing: ArchiveCreationPlan.Existing? = nil,
                    progress: Progress = Progress()) throws {
            _ = try ArchiveCreationTransaction.run(plan: .init(sources: sources, destination: output, format: format, options: options,
                                                               existing: existing), progress: progress)
        }

        /// 新規作成、または ZIP への取り込みを行う。
        func run(creating: Bool, options: WriterOptions, progress: Progress = Progress()) throws {
            if creating { try create(options: options, progress: progress) }
            else { try importSources(.inPlace, options: options, progress: progress) }
        }

        func assertNothingPublished(_ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
            XCTAssertEqual(try ArchiveOracle.digest(original), before, label, file: file, line: line)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path), label, file: file, line: line)
            try ArchiveOracle.assertNoWorkFiles(in: directory.url, file: file, line: line)
        }
    }

    /// 追加の通知が届いた先を、届いた順に記録する。
    private final class EventLog: Sendable {
        private struct Values { var started: [String] = [], slots: [Int] = [], finished: [Int] = [] }
        private let values = Mutex(Values())
        /// willStart で hook に渡ったファイルの名前。
        var started: [String] { values.withLock { $0.started } }
        /// progress を計上した進捗の枠。同じ枠が続く分は一つにまとめる。
        var slots: [Int] { values.withLock { $0.slots } }
        /// didFinish で呼び出し側へ渡った項目の位置。
        var finished: [Int] { values.withLock { $0.finished } }

        func didProcess(_ index: Int) { values.withLock { $0.finished.append(index) } }

        func observe(_ body: () throws -> Void) throws {
            try ArchiveImportTransaction.willAddFileForTesting.withValue({ url in
                self.values.withLock { $0.started.append(url.lastPathComponent) }
            }) {
                try ArchiveWriteProgress.didCreditForTesting.withValue({ slot, _, _ in
                    guard case .addition(let index) = slot else { return }
                    self.values.withLock { if $0.slots.last != index { $0.slots.append(index) } }
                }) { try body() }
            }
        }
    }

    private static let threadCounts = [1, 8]
    private static let importRoutes: [(GyoshukuKit.ArchiveFormat, ArchiveCapabilities.Mode)] = [
        (.zip, .inPlace), (.tar, .update(.tar)), (.sevenZip, .update(.sevenZip)), (.lha, .update(.lha)),
        (.zip, .rewrite(.zip)), (.tarGzip, .rewrite(.tarGzip))
    ]
    private static let creationFormats: [GyoshukuKit.ArchiveFormat] = [.zip, .tar, .tarGzip, .sevenZip, .lha]

    private func writerOptions(threads: Int, placement: AdditionPlacement = .end) -> WriterOptions {
        var options = WriterOptions(compressionThreads: threads)
        options.additionPlacement = placement
        return options
    }

    /// name のファイルを調べる直前に cause を投げ、その項目の追加を失敗させる。
    private func failing(_ name: String, with cause: any Error, _ body: () throws -> Void) throws {
        try ArchiveWriter.$testingBeforeLstat.withValue({ _, url in
            if url.lastPathComponent == name { throw cause }
        }) { try body() }
    }

    private func failure(_ body: () throws -> Void) -> (any Error)? {
        do { try body() } catch { return error }
        return nil
    }

    private func assertRefused(_ error: (any Error)?, _ text: String, _ label: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case ExtractionFailure.refused(let reason)? = error else {
            return XCTFail("\(label): \(String(describing: error))", file: file, line: line)
        }
        XCTAssertEqual(reason, text, label, file: file, line: line)
    }

    private func assertComplete(_ progress: Progress, items: Int, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount, label, file: file, line: line)
        XCTAssertEqual(progress.userInfo[.fileTotalCountKey] as? Int, items, label, file: file, line: line)
        XCTAssertEqual(progress.userInfo[.fileCompletedCountKey] as? Int, items, label, file: file, line: line)
    }

    private func assertPublished(_ url: URL, under folder: String, _ label: String,
                                 file: StaticString = #filePath, line: UInt = #line) throws {
        let contents = try ArchiveOracle.contents(url), kinds = try ArchiveOracle.inventory(url)
        for (path, bytes) in Fixture.contents { XCTAssertEqual(contents[folder + path], bytes, "\(label): \(path)", file: file, line: line) }
        XCTAssertTrue(kinds.contains { $0.key.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == folder + "Docs" && $0.value == .directory },
                      "\(label): \(kinds)", file: file, line: line)
    }

    // MARK: 通知

    func testImportEventsReachTheHookLedgerAndCallerInItemOrder() throws {
        for (format, mode) in Self.importRoutes {
            for threads in Self.threadCounts {
                let label = "\(mode) \(threads)", fixture = try Fixture(format), log = EventLog(), progress = Progress()
                try log.observe {
                    XCTAssertEqual(try fixture.importSources(mode, options: writerOptions(threads: threads), progress: progress,
                                                             didProcess: { log.didProcess($0) }),
                                   Fixture.items.map { "target/" + $0 }, label)
                }
                XCTAssertEqual(log.started, Fixture.files, label)
                XCTAssertEqual(log.slots, [0, 1, 2, 3], label)
                XCTAssertEqual(log.finished, [0, 1, 2, 3], label)
                assertComplete(progress, items: 4, label)
                try assertPublished(fixture.original, under: "target/", label)
            }
        }
    }

    func testCreationEventsReachTheHookAndLedgerInItemOrder() throws {
        for format in Self.creationFormats {
            for threads in Self.threadCounts {
                let label = "\(format) \(threads)", fixture = try Fixture(format), log = EventLog(), progress = Progress()
                try log.observe { try fixture.create(options: writerOptions(threads: threads), progress: progress) }
                XCTAssertEqual(log.started, Fixture.files, label)
                XCTAssertEqual(log.slots, [0, 1, 2, 3], label)
                assertComplete(progress, items: 4, label)
                try assertPublished(fixture.output, under: "", label)
            }
        }
    }

    /// 書庫と、保存前の追加 staged-a・staged-b を持つ変換元。
    private func existingWithPendingAdditions(_ fixture: Fixture) throws -> ArchiveCreationPlan.Existing {
        let entries = try ArchiveReader.open(url: fixture.original).entries
        var pending = ArchivePendingChanges()
        pending.additions = try ["staged-a", "staged-b"].map { name in
            let url = fixture.directory.url.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            let stamp = try ArchiveImportSourceStamp(url)
            return .init(id: UUID(), path: name, stagedURL: url, sourceStamp: stamp, stagedStamp: stamp)
        }
        let replay = try ArchiveSaveReplayPlan(base: entries, generation: 0, pending: pending)
        return .init(url: fixture.original, password: nil, entries: entries, pending: replay)
    }

    func testCreationSourcesUseTheLedgerSlotsAfterPendingAdditions() throws {
        for placement: AdditionPlacement in [.end, .beginning] {
            for threads in Self.threadCounts {
                let label = "\(placement) \(threads)", fixture = try Fixture(), log = EventLog(), progress = Progress()
                let existing = try existingWithPendingAdditions(fixture)
                try log.observe {
                    try fixture.create(options: writerOptions(threads: threads, placement: placement), existing: existing, progress: progress)
                }
                // 保存前の追加は保存の再生が渡すので、hook には届かない。
                XCTAssertEqual(log.started, Fixture.files, label)
                XCTAssertEqual(log.slots, [0, 1, 2, 3, 4, 5], label)
                assertComplete(progress, items: 8, label)
                try assertPublished(fixture.output, under: "", label)
            }
        }
    }

    // MARK: 追加の失敗

    /// RewriterError 以外の原因。取り込みも新規作成も、項目のパスを添えた ExtractionFailure にする。
    private static let causes: [any Error] = [
        WriterError.invalidOption("option"), WriterError.unsupportedOption("option"), WriterError.invalidPath("path"),
        WriterError.duplicatePath("path"), WriterError.unsupportedFileType("path"), WriterError.sourceChanged("path"),
        WriterError.invalidDate, WriterError.invalidState, WriterError.io(operation: "open", code: EACCES),
        WriterError.compression(-1), WriterError.sizeOverflow, UpdaterError.sourceChanged, UpdaterError.invalidState,
        KaitoError.truncated, KaitoError.passwordRequired, ExtractionFailure.refused("reason"), ExtractionFailure.system(EIO),
        CocoaError(.fileNoSuchFile)
    ]
    private static let rewriterCauses: [RewriterError] = [
        .unsupportedFormat(reason: "reason"), .unrepresentable(entry: "entry", reason: "reason"), .invalidArchive("reason"), .invalidState
    ]
    private static let passwordCauses: [RewriterError] = [.password(entry: "entry"), .password(entry: nil)]

    func testImportNamesTheFailedItemForEveryCause() throws {
        var causes = Self.causes
        causes += Self.rewriterCauses as [any Error]
        causes += Self.passwordCauses as [any Error]
        for threads in Self.threadCounts {
            for cause in causes {
                let label = "\(cause) \(threads)", fixture = try Fixture(), log = EventLog(), progress = Progress()
                let error = failure {
                    try failing("b.txt", with: cause) {
                        try fixture.importSources(.inPlace, options: writerOptions(threads: threads), progress: progress,
                                                  didProcess: { log.didProcess($0) })
                    }
                }
                assertRefused(error, "target/Docs/b.txt: " + ArchiveErrorText.describe(cause), label)
                XCTAssertEqual(log.finished, [0, 1], label)
                XCTAssertEqual(progress.userInfo[.fileCompletedCountKey] as? Int, 2, label)
                try fixture.assertNothingPublished(label)
            }
        }
    }

    func testCreationNamesTheFailedItemUnlessTheCauseIsARewriterError() throws {
        for threads in Self.threadCounts {
            let options = writerOptions(threads: threads)
            for cause in Self.causes {
                let label = "\(cause) \(threads)", fixture = try Fixture(), progress = Progress()
                let error = failure { try failing("b.txt", with: cause) { try fixture.create(options: options, progress: progress) } }
                assertRefused(error, "Docs/b.txt: " + ArchiveErrorText.describe(cause), label)
                XCTAssertEqual(progress.userInfo[.fileCompletedCountKey] as? Int, 2, label)
                try fixture.assertNothingPublished(label)
            }
            for cause in Self.rewriterCauses {
                let label = "\(cause) \(threads)", fixture = try Fixture()
                let error = failure { try failing("b.txt", with: cause) { try fixture.create(options: options) } }
                XCTAssertEqual(error as? RewriterError, cause, label)
                try fixture.assertNothingPublished(label)
            }
        }
    }

    /// 新規作成は、RewriterError のうち認証の失敗だけを、入力した鍵の有無に合わせた KaitoError に直す。
    func testCreationTurnsAPasswordCauseIntoThePasswordErrorOfItsInput() throws {
        for threads in Self.threadCounts {
            for cause in Self.passwordCauses {
                let fixture = try Fixture()
                let error = failure { try failing("b.txt", with: cause) { try fixture.create(options: writerOptions(threads: threads)) } }
                XCTAssertEqual(error as? KaitoError, .passwordRequired, "\(cause) \(threads)")
                try fixture.assertNothingPublished("\(cause) \(threads)")
                for (password, expected): (String?, KaitoError) in [(nil, .passwordRequired), ("secret", .wrongPassword)] {
                    let label = "\(cause) \(threads) \(password ?? "-")", fixture = try Fixture()
                    let entries = try ArchiveReader.open(url: fixture.original).entries
                    let error = failure {
                        try failing("b.txt", with: cause) {
                            try fixture.create(options: writerOptions(threads: threads, placement: .beginning),
                                               existing: .init(url: fixture.original, password: password, entries: entries))
                        }
                    }
                    XCTAssertEqual(error as? KaitoError, expected, label)
                    try fixture.assertNothingPublished(label)
                }
            }
        }
    }

    /// 失敗した位置は、保存前の追加を含めた進捗の枠ではなく、追加元の中の位置として読む。
    func testVanishedSourceIsNamedByItsPositionAmongTheSources() throws {
        let cause = WriterError.io(operation: "lstat", code: ENOENT)
        for threads in Self.threadCounts {
            let options = writerOptions(threads: threads), removing: @Sendable (URL) -> Void = { url in
                if url.lastPathComponent == "c.txt" { XCTAssertEqual(unlink(url.path), 0) }
            }
            let importing = try Fixture()
            assertRefused(failure {
                try ArchiveImportTransaction.willAddFileForTesting.withValue(removing) {
                    try importing.importSources(.rewrite(.zip), options: options)
                }
            }, "target/c.txt: " + ArchiveErrorText.describe(cause), "import \(threads)")
            try importing.assertNothingPublished("import \(threads)")
            let creating = try Fixture(), existing = try existingWithPendingAdditions(creating)
            assertRefused(failure {
                try ArchiveImportTransaction.willAddFileForTesting.withValue(removing) {
                    try creating.create(options: options, existing: existing)
                }
            }, "c.txt: " + ArchiveErrorText.describe(cause), "creation \(threads)")
            try creating.assertNothingPublished("creation \(threads)")
        }
    }

    // MARK: 取消し

    func testCancellationIsNeverAttributedToAnItem() throws {
        for creating in [false, true] {
            for threads in Self.threadCounts {
                let options = writerOptions(threads: threads)
                // 追加が投げた取消し。
                let thrown = try Fixture()
                let error = failure {
                    try failing("b.txt", with: CancellationError()) { try thrown.run(creating: creating, options: options) }
                }
                XCTAssertTrue(error is CancellationError, "\(creating) \(threads): \(String(describing: error))")
                try thrown.assertNothingPublished("thrown \(creating) \(threads)")
                // progress の通知の中で取り消された操作。
                let observed = try Fixture(), progress = Progress()
                let cancelled = failure {
                    try ArchiveWriteProgress.didCreditForTesting.withValue({ slot, _, _ in
                        if slot == .addition(1) { progress.cancel() }
                    }) { try observed.run(creating: creating, options: options, progress: progress) }
                }
                XCTAssertTrue(cancelled is CancellationError, "\(creating) \(threads): \(String(describing: cancelled))")
                try observed.assertNothingPublished("observed \(creating) \(threads)")
            }
        }
    }

    func testCancellationWhileProcessingAnItemStopsBeforeTheNextOne() throws {
        for threads in Self.threadCounts {
            let fixture = try Fixture(), log = EventLog(), progress = Progress()
            let error = failure {
                try fixture.importSources(.inPlace, options: writerOptions(threads: threads), progress: progress, didProcess: { index in
                    log.didProcess(index)
                    if index == 1 { progress.cancel() }
                })
            }
            XCTAssertTrue(error is CancellationError, "\(threads): \(String(describing: error))")
            XCTAssertEqual(log.finished, [0, 1], "\(threads)")
            try fixture.assertNothingPublished("\(threads)")
        }
    }

    // MARK: didProcess の失敗

    /// 別の書庫への追加で起きた失敗。位置とパスは、この取り込みのどの項目も指さない。
    private func foreignFailure(in fixture: Fixture) throws -> ArchiveAdditionError {
        let writer = try ArchiveWriter.create(url: fixture.directory.url.appendingPathComponent("foreign.zip"), format: .zip)
        let missing = fixture.directory.url.appendingPathComponent("missing")
        let additions = (0..<8).map { ArchiveAddition(path: "folder\($0)", source: .directory(modificationDate: nil)) }
            + [ArchiveAddition(path: "foreign/missing", source: .contents(of: missing))]
        let error = failure { try writer.add(additions, events: nil) }
        return try XCTUnwrap(error as? ArchiveAdditionError)
    }

    /// didProcess が投げたエラーは、追加の失敗と同じ型でも、後の項目が失敗していても、そのまま返る。
    func testCallerErrorIsReturnedUnchangedAndWinsOverALaterItem() throws {
        for threads in Self.threadCounts {
            for laterItemFails in [false, true] {
                let label = "\(threads) \(laterItemFails)", options = writerOptions(threads: threads)
                func run(_ fixture: Fixture, throwing error: any Error, log: EventLog) -> (any Error)? {
                    failure {
                        try failing(laterItemFails ? "b.txt" : "", with: WriterError.invalidState) {
                            try fixture.importSources(.inPlace, options: options, didProcess: { index in
                                log.didProcess(index)
                                throw error
                            })
                        }
                    }
                }
                let marked = try Fixture(), marker = Marker(), markedLog = EventLog()
                XCTAssertTrue((run(marked, throwing: marker, log: markedLog) as? Marker) === marker, label)
                XCTAssertEqual(markedLog.finished, [0], label)
                try marked.assertNothingPublished(label)

                let fixture = try Fixture(), foreign = try foreignFailure(in: fixture), log = EventLog()
                XCTAssertEqual(foreign.index, 8)
                let returned = run(fixture, throwing: foreign, log: log) as? ArchiveAdditionError
                XCTAssertEqual(returned?.index, foreign.index, label)
                XCTAssertEqual(returned?.path, "foreign/missing", label)
                XCTAssertEqual(returned?.sourceURL, foreign.sourceURL, label)
                XCTAssertEqual(returned?.underlying as? WriterError, foreign.underlying as? WriterError, label)
                XCTAssertEqual(log.finished, [0], label)
                try fixture.assertNothingPublished(label)
            }
        }
    }

    func testItemFailureIsReportedWhenTheCallerWouldFailLater() throws {
        for threads in Self.threadCounts {
            let fixture = try Fixture(), log = EventLog(), marker = Marker()
            let error = failure {
                try failing("b.txt", with: WriterError.invalidState) {
                    try fixture.importSources(.inPlace, options: writerOptions(threads: threads), didProcess: { index in
                        log.didProcess(index)
                        if index == 3 { throw marker }
                    })
                }
            }
            assertRefused(error, "target/Docs/b.txt: " + ArchiveErrorText.describe(WriterError.invalidState), "\(threads)")
            XCTAssertEqual(log.finished, [0, 1], "\(threads)")
            try fixture.assertNothingPublished("\(threads)")
        }
    }
}
