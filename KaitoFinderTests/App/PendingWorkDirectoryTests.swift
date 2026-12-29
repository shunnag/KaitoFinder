import Darwin
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 書庫の隣に作る作業領域の一生（台帳への記録 → mkdir → 同一性の記録 → 削除と記録の取り消し）を、取り込み・新規作成・
/// 即時編集の退避の 3 か所で固定する。段階の間で失敗したときに台帳とディスクに残るものと、次回起動時の回収も確かめる。
/// 製品に hook を足さず、記録は台帳の flock で待たせ、mkdir は親の書き込み権を外し、同一性の記録は lstat を拒む ACL を
/// 作業領域に継承させて、それぞれの段階だけを止める。
nonisolated final class PendingWorkDirectoryTests: XCTestCase {
    private enum Site: CaseIterable {
        case importing, creating, staging

        var prefix: String {
            switch self {
            case .importing: ".KaitoFinder-add-"
            case .creating: ".KaitoFinder-new-"
            case .staging: ".KaitoFinder-staging-"
            }
        }
    }

    private enum Failure: Error { case injected }

    /// 台帳の 1 項目。同一性を記録する前は device と inode がない。
    private struct Record: Equatable {
        var path: String
        var device: Int64? = nil
        var inode: UInt64? = nil
        var processID: Int32? = getpid()
    }

    private final class Fixture: Sendable {
        let directory: ArchiveTestDirectory
        /// 書庫と作業領域の親。権限と ACL はここだけで変える。
        let work: URL
        let archive: URL
        let created: URL
        let source: URL
        let ledger: URL
        /// 動作中の別の作業の記録。どの段階でも残らなければならない。
        let other: Record

        init() throws {
            directory = try ArchiveTestDirectory()
            work = directory.url.appendingPathComponent("work", isDirectory: true)
            archive = work.appendingPathComponent("archive.zip")
            created = work.appendingPathComponent("created.zip")
            source = directory.url.appendingPathComponent("added.txt")
            ledger = directory.url.appendingPathComponent("pending.json")
            other = Record(path: work.appendingPathComponent(".KaitoFinder-add-other").path)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
            let writer = try ArchiveWriter.create(url: archive, format: .zip)
            try writer.add(data: Data("original".utf8), as: "original.txt")
            try writer.finish()
            try Data("added".utf8).write(to: source)
            let entry: [String: Any] = ["path": other.path, "processID": Int(getpid())]
            try JSONSerialization.data(withJSONObject: [entry]).write(to: ledger)
        }

        /// 権限と ACL を戻し、ArchiveTestDirectory が消せるようにする。
        deinit {
            chmod(work.path, 0o700)
            for directory in (try? workDirectories()) ?? [] { try? allowStat(of: directory) }
        }

        func workDirectories() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(atPath: work.path).filter { $0.hasPrefix(".KaitoFinder-") }
                .map { work.appendingPathComponent($0, isDirectory: true) }
        }

        func records() throws -> [Record] {
            try PendingWorkRegistryTests.entries(in: ledger).map { entry in
                Record(path: try XCTUnwrap(entry["path"] as? String), device: (entry["device"] as? NSNumber)?.int64Value,
                       inode: (entry["inode"] as? NSNumber)?.uint64Value, processID: (entry["processID"] as? NSNumber)?.int32Value)
            }
        }

        /// これから作る作業領域に、所有者にも lstat を拒む ACL を継承させる。親と通常ファイルには効かない。
        func denyStatOfNewDirectories() throws {
            try directory.run(ExternalTool.chmod, ["+a", "everyone deny readattr,directory_inherit,only_inherit", work.path])
        }

        func allowStat(of url: URL) throws { try directory.run(ExternalTool.chmod, ["-N", url.path]) }

        /// 次回起動時の回収。作業領域を記録したプロセスは終了したことにする。
        func sweepAfterExit() throws -> [String] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try process.run()
            process.waitUntilExit()
            var entries = try PendingWorkRegistryTests.entries(in: ledger)
            for index in entries.indices where entries[index]["path"] as? String != other.path {
                entries[index]["processID"] = Int(process.processIdentifier)
            }
            try JSONSerialization.data(withJSONObject: entries).write(to: ledger, options: .atomic)
            return try PendingWorkRegistry(fileURL: ledger).sweep().map(\.path)
        }
    }

    private static func identity(of url: URL) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw ExtractionFailure.system(errno) }
        return info
    }

    /// site の作業領域を作り、使っている間に whileInUse を一度呼び、終えて片付けるまでを行う。
    private static func exercise(_ site: Site, _ fixture: Fixture, registry: PendingWorkRegistry,
                                 whileInUse: @escaping @Sendable () throws -> Void) throws {
        switch site {
        case .importing:
            let entries = try ArchiveReader.open(url: fixture.archive).entries
            try ArchiveImportTransaction.publish(archive: fixture.archive, mode: .inPlace, options: .init(), progress: Progress(),
                ledger: .forTesting(plan: .init(counted: 0, additions: [5], itemCount: 1,
                    carriedBytes: ArchiveWriteProgress.carriedBytes(entries), changesExisting: false)),
                willOpenUpdater: whileInUse, willPublish: nil, registry: registry,
                expectedOutput: .init(existing: entries, additions: [.init(adding: "added.txt", kind: .file)], mode: .inPlace)) { updater in
                    try updater.add(contentsOf: fixture.source, as: "added.txt")
                }
        case .creating:
            _ = try ArchiveCreationTransaction.run(plan: .init(sources: [fixture.source], destination: fixture.created, format: .zip),
                                                   progress: Progress(), willPublish: whileInUse, registry: registry)
        case .staging:
            let temporary = try StagingRegistry.temporary(beside: fixture.archive, pendingWork: registry)
            defer { temporary.remove() }
            XCTAssertEqual(try fixture.workDirectories().map(\.path), [temporary.registry.root.path])
            try whileInUse()
        }
    }

    private func failure(_ body: () throws -> Void) -> (any Error)? {
        do { try body() } catch { return error }
        return nil
    }

    /// 取り込みと新規作成が公開したことを確かめる。退避は書庫を変えない。
    private func assertFinished(_ site: Site, _ fixture: Fixture, line: UInt = #line) throws {
        let names: (URL) throws -> [String] = { try ArchiveOracle.contents($0).keys.sorted() }
        XCTAssertEqual(try names(fixture.archive), site == .importing ? ["added.txt", "original.txt"] : ["original.txt"], "\(site)", line: line)
        if site == .creating { XCTAssertEqual(try names(fixture.created), ["added.txt"], "\(site)", line: line) }
        else { XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.created.path), "\(site)", line: line) }
    }

    private func assertUnchanged(_ fixture: Fixture, _ site: Site, line: UInt = #line) throws {
        XCTAssertEqual(try ArchiveOracle.contents(fixture.archive).keys.sorted(), ["original.txt"], "\(site)", line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.created.path), "\(site)", line: line)
    }

    // MARK: 正常な順序

    func testRecordNamesTheDirectoryWhileInUseAndIsWithdrawnAfterItIsRemoved() throws {
        for site in Site.allCases {
            for fails in [false, true] {
                let fixture = try Fixture(), calls = Mutex(0)
                let error = failure {
                    try Self.exercise(site, fixture, registry: PendingWorkRegistry(fileURL: fixture.ledger)) {
                        calls.withLock { $0 += 1 }
                        let directories = try fixture.workDirectories(), directory = try XCTUnwrap(directories.first)
                        XCTAssertEqual(directories.count, 1, "\(site)")
                        XCTAssertTrue(directory.lastPathComponent.hasPrefix(site.prefix), directory.path)
                        XCTAssertNotNil(UUID(uuidString: String(directory.lastPathComponent.dropFirst(site.prefix.count))), directory.path)
                        let info = try Self.identity(of: directory)
                        XCTAssertEqual(info.st_mode, S_IFDIR | 0o700, "\(site)")
                        XCTAssertEqual(try fixture.records(), [fixture.other,
                            Record(path: directory.path, device: Int64(info.st_dev), inode: info.st_ino)], "\(site)")
                        if fails { throw Failure.injected }
                    }
                }
                XCTAssertEqual(calls.withLock { $0 }, 1, "\(site)")
                XCTAssertEqual(try fixture.workDirectories(), [], "\(site) \(fails)")
                XCTAssertEqual(try fixture.records(), [fixture.other], "\(site) \(fails)")
                if fails {
                    XCTAssertTrue(error is Failure, "\(site): \(String(describing: error))")
                    try assertUnchanged(fixture, site)
                } else {
                    XCTAssertNil(error, "\(site)")
                    try assertFinished(site, fixture)
                }
            }
        }
    }

    /// file を開いている自プロセスの記述子の数。
    private static func openDescriptors(of file: stat) throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count(where: { name in
            var info = stat()
            guard let descriptor = Int32(name), fstat(descriptor, &info) == 0 else { return false }
            return info.st_dev == file.st_dev && info.st_ino == file.st_ino
        })
    }

    /// 途中で終了しても回収できるように、記録を済ませるまで作業領域を作らない。
    func testDirectoryIsNotCreatedUntilTheLedgerCanBeWritten() throws {
        for site in Site.allCases {
            let fixture = try Fixture(), registry = PendingWorkRegistry(fileURL: fixture.ledger)
            let descriptor = open(fixture.ledger.appendingPathExtension("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            guard descriptor >= 0 else { throw ExtractionFailure.system(errno) }
            var file = stat()
            XCTAssertEqual(fstat(descriptor, &file), 0)
            XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
            let finished = DispatchSemaphore(value: 0), outcome = Mutex<(any Error)?>(nil)
            Thread.detachNewThread {
                do { try Self.exercise(site, fixture, registry: registry) {} }
                catch { outcome.withLock { $0 = error } }
                finished.signal()
            }
            // 二つ目の記述子は、記録のために台帳のロックを待っている処理のもの。
            let deadline = ContinuousClock.now + .seconds(20)
            while try Self.openDescriptors(of: file) < 2, ContinuousClock.now < deadline { usleep(1_000) }
            XCTAssertEqual(try Self.openDescriptors(of: file), 2, "\(site)")
            XCTAssertEqual(try fixture.workDirectories(), [], "\(site)")
            XCTAssertEqual(try fixture.records(), [fixture.other], "\(site)")
            XCTAssertEqual(close(descriptor), 0)
            XCTAssertEqual(finished.wait(timeout: .now() + 20), .success, "\(site)")
            XCTAssertNil(outcome.withLock { $0 }, "\(site)")
            XCTAssertEqual(try fixture.workDirectories(), [], "\(site)")
            XCTAssertEqual(try fixture.records(), [fixture.other], "\(site)")
            try assertFinished(site, fixture)
        }
    }

    // MARK: 記録の失敗

    /// 作業コピーは作り直せるので、記録できなくても続ける。退避物は記録がなければ回収できないので、作らずに失敗させる。
    func testRegistrationFailureStopsOnlyStaging() throws {
        for site in Site.allCases {
            let fixture = try Fixture(), calls = Mutex(0)
            // 台帳の親が通常ファイルなので、どの読み書きも失敗する。
            let registry = PendingWorkRegistry(fileURL: fixture.source.appendingPathComponent("pending.json"))
            let refusal = try XCTUnwrap(failure { try registry.register(fixture.work.appendingPathComponent("probe")) }) as NSError
            let error = failure {
                try Self.exercise(site, fixture, registry: registry) {
                    calls.withLock { $0 += 1 }
                    XCTAssertEqual(try fixture.workDirectories().count, 1, "\(site)")
                }
            }
            if site == .staging {
                let error = try XCTUnwrap(error) as NSError
                XCTAssertEqual(error.domain, refusal.domain)
                XCTAssertEqual(error.code, refusal.code)
                XCTAssertEqual(calls.withLock { $0 }, 0)
            } else {
                XCTAssertNil(error, "\(site)")
                XCTAssertEqual(calls.withLock { $0 }, 1, "\(site)")
            }
            try assertFinished(site, fixture)
            XCTAssertEqual(try fixture.workDirectories(), [], "\(site)")
        }
    }

    // MARK: mkdir の失敗

    func testDirectoryCreationFailureWithdrawsTheRecord() throws {
        for site in Site.allCases {
            let fixture = try Fixture()
            XCTAssertEqual(chmod(fixture.work.path, 0o500), 0)
            let error = failure {
                try Self.exercise(site, fixture, registry: PendingWorkRegistry(fileURL: fixture.ledger)) { XCTFail("\(site)") }
            }
            XCTAssertEqual(chmod(fixture.work.path, 0o700), 0)
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission, "\(site): \(String(describing: error))")
            XCTAssertEqual(try fixture.records(), [fixture.other], "\(site)")
            XCTAssertEqual(try fixture.workDirectories(), [], "\(site)")
            try assertUnchanged(fixture, site)
        }
    }

    /// 親を辿れなくなると、作業領域がないことも確かめられない。退避はその記録を残して次の回収に任せ、新規作成は取り消す。
    /// 取り込みは、作業領域を作る前に原本を読めずに失敗する。
    func testDirectoryCreationFailureInAnUnreachableParentKeepsOnlyTheStagingRecord() throws {
        for site in [Site.creating, .staging] {
            let fixture = try Fixture()
            XCTAssertEqual(chmod(fixture.work.path, 0), 0)
            let error = failure {
                try Self.exercise(site, fixture, registry: PendingWorkRegistry(fileURL: fixture.ledger)) { XCTFail("\(site)") }
            }
            XCTAssertEqual(chmod(fixture.work.path, 0o700), 0)
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteNoPermission, "\(site): \(String(describing: error))")
            XCTAssertEqual(try fixture.workDirectories(), [], "\(site)")
            let records = try fixture.records()
            XCTAssertEqual(records.first, fixture.other, "\(site)")
            if site == .staging {
                XCTAssertEqual(records.count, 2)
                let record = try XCTUnwrap(records.last)
                XCTAssertTrue(record.path.hasPrefix(fixture.work.path + "/" + site.prefix), record.path)
                XCTAssertEqual(record, Record(path: record.path))
                XCTAssertEqual(try fixture.sweepAfterExit(), [])
                XCTAssertEqual(try fixture.records(), [fixture.other])
            } else { XCTAssertEqual(records.count, 1, "\(site)") }
            try assertUnchanged(fixture, site)
        }
    }

    // MARK: 同一性の記録の失敗

    /// 作業コピーは、同一性を記録できなくても公開まで進む。
    func testIdentityFailureDoesNotStopImportOrCreation() throws {
        for site in [Site.importing, .creating] {
            let fixture = try Fixture(), calls = Mutex(0)
            try fixture.denyStatOfNewDirectories()
            let error = failure {
                try Self.exercise(site, fixture, registry: PendingWorkRegistry(fileURL: fixture.ledger)) {
                    calls.withLock { $0 += 1 }
                    let directory = try XCTUnwrap(fixture.workDirectories().first)
                    XCTAssertThrowsError(try Self.identity(of: directory), "\(site)")
                    XCTAssertEqual(try fixture.records(), [fixture.other, Record(path: directory.path)], "\(site)")
                    try fixture.allowStat(of: directory)
                }
            }
            XCTAssertNil(error, "\(site)")
            XCTAssertEqual(calls.withLock { $0 }, 1, "\(site)")
            XCTAssertEqual(try fixture.workDirectories(), [], "\(site)")
            XCTAssertEqual(try fixture.records(), [fixture.other], "\(site)")
            try assertFinished(site, fixture)
        }
    }

    /// 同一性を記録する前に中断し、作業領域も消せなかったときは、記録が残って次回起動時に回収できる。
    /// 退避は、同一性を記録できなければそこで失敗する。
    func testWorkLeftBeforeItsIdentityWasRecordedIsRecoveredByTheNextSweep() throws {
        for site in Site.allCases {
            let fixture = try Fixture(), calls = Mutex(0), registry = PendingWorkRegistry(fileURL: fixture.ledger)
            try fixture.denyStatOfNewDirectories()
            let error = failure {
                try Self.exercise(site, fixture, registry: registry) {
                    calls.withLock { $0 += 1 }
                    throw Failure.injected
                }
            }
            if site == .staging {
                guard case ExtractionFailure.system(EACCES)? = error else { return XCTFail(String(describing: error)) }
                XCTAssertEqual(calls.withLock { $0 }, 0)
            } else {
                XCTAssertTrue(error is Failure, "\(site): \(String(describing: error))")
                XCTAssertEqual(calls.withLock { $0 }, 1, "\(site)")
            }
            let directories = try fixture.workDirectories(), directory = try XCTUnwrap(directories.first)
            XCTAssertEqual(directories.count, 1, "\(site)")
            XCTAssertEqual(try fixture.records(), [fixture.other, Record(path: directory.path)], "\(site)")
            try fixture.allowStat(of: directory)
            XCTAssertEqual(try registry.sweep(), [], "\(site)")
            XCTAssertEqual(try fixture.sweepAfterExit(), [directory.path], "\(site)")
            XCTAssertEqual(try fixture.workDirectories(), [], "\(site)")
            XCTAssertEqual(try fixture.records(), [fixture.other], "\(site)")
            try assertUnchanged(fixture, site)
        }
    }

    // MARK: 削除の失敗

    /// 消せなかった作業領域の記録は外さず、同一性の一致を確かめて次回起動時に回収する。
    func testRecordSurvivesARemovalFailureUntilTheNextSweep() throws {
        for site in Site.allCases {
            let fixture = try Fixture(), registry = PendingWorkRegistry(fileURL: fixture.ledger)
            let error = failure {
                try Self.exercise(site, fixture, registry: registry) {
                    XCTAssertEqual(chmod(fixture.work.path, 0o500), 0)
                    throw Failure.injected
                }
            }
            XCTAssertEqual(chmod(fixture.work.path, 0o700), 0)
            XCTAssertTrue(error is Failure, "\(site): \(String(describing: error))")
            let directories = try fixture.workDirectories(), directory = try XCTUnwrap(directories.first)
            XCTAssertEqual(directories.count, 1, "\(site)")
            let info = try Self.identity(of: directory)
            XCTAssertEqual(try fixture.records(), [fixture.other,
                Record(path: directory.path, device: Int64(info.st_dev), inode: info.st_ino)], "\(site)")
            XCTAssertEqual(try registry.sweep(), [], "\(site)")
            XCTAssertEqual(try fixture.sweepAfterExit(), [directory.path], "\(site)")
            XCTAssertEqual(try fixture.workDirectories(), [], "\(site)")
            XCTAssertEqual(try fixture.records(), [fixture.other], "\(site)")
            try assertUnchanged(fixture, site)
        }
    }
}
