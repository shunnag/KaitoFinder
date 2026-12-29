import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

private nonisolated func check(_ succeeded: Bool) throws {
    guard succeeded else { throw VolumePublishError.system(errno) }
}

/// `VolumePublishTransaction.validateHashes` は巻を番号順に全文 hash で証明し、合わない最初の巻で止まる。
/// 巻の壊し方と番号の組み合わせごとに、報告する error、didHash の順、newProof に残る証拠を固定する。
nonisolated final class VolumeHashProofTests: XCTestCase {
    private static let chunk = Int(VolumePublishFS.hashChunkSize)
    /// 塊の境目の前後と複数の塊。後ろの巻ほど早く読み終わる。
    private static let mixed = [2 * chunk + 5, chunk + 1, chunk, chunk - 1, 100, 1]
    private static let small = [4096, 700, 1, 64, 5000]

    private enum Fault: CaseIterable { case content, length, missing, symlink, unreadable }
    /// validateHashes に渡す、配置したときの inode の表。
    private enum Inodes { case none, actual, changed(Int), absent(Int) }

    /// 書庫ではない byte 列の巻を staging/new に並べた、prepared の取引。
    private final class Volumes: Sendable {
        let directory: VolumePublishDirectory
        let transaction: VolumePublishTransaction
        private let fixture: ArchiveTestDirectory
        private let aside: URL

        init(_ lengths: [Int]) throws {
            fixture = try ArchiveTestDirectory()
            let parent = try VolumePublishDirectory(volumePublishTestURL(fixture.url))
            let staging = try parent.directory(VolumePublishFS.stagingPrefix + UUID().uuidString, create: true)
            let new = try staging.directory(.new, create: true)
            aside = try parent.directory("aside", create: true).url
            let stem = "proof.tar", scheme = ArchiveVolumeSet.Scheme.numbered(stem: stem, width: 3)
            let volumes = try lengths.enumerated().map { index, length in
                let name = scheme.fileName(forVolumeAt: index, count: lengths.count)
                let bytes = Data(repeating: UInt8(index + 1), count: length)
                try bytes.write(to: new.url.appendingPathComponent(name))
                return VolumePublishJournalRecord.NewVolume(name: name, length: UInt64(length), sha256: VolumePublishFS.digest(bytes))
            }
            let record = VolumePublishJournalRecord(phase: .prepared, schemeTag: "numbered", stagingName: staging.url.lastPathComponent,
                stem: stem, width: 3, volumeUUID: "test", hashesOldVolumes: false, usesExclusiveRenameFallback: false,
                oldVolumes: [], newVolumes: volumes, oldGate: nil, newGate: scheme.fileName(forVolumeAt: 0, count: 1), workName: stem,
                totalLength: UInt64(lengths.reduce(0, +)), createdAt: Date(), appVersion: "test", owner: nil)
            directory = new
            transaction = VolumePublishTransaction(parent: parent, staging: staging,
                journal: try VolumePublishJournal(staging: staging, create: true), renamer: .init(usesFallback: false),
                index: RecoverableWorkIndex(fileURL: parent.url.appendingPathComponent("support/index.json")), record: record)
        }

        var records: [VolumePublishJournalRecord.NewVolume] { transaction.record.newVolumes }
        var urls: [URL] { records.map { directory.url.appendingPathComponent($0.name) } }
        var next: URL { directory.url.appendingPathComponent(transaction.record.nextName) }

        func info(_ index: Int) throws -> stat { try XCTUnwrap(directory.info(records[index].name)) }
        func stamps() throws -> [String: VolumeFileStamp] {
            try Dictionary(uniqueKeysWithValues: records.indices.map { (records[$0].name, VolumeFileStamp(try info($0))) })
        }

        /// 最後の byte を書き直す。`flipping` なら内容も変わる。どちらも mtime が進む。
        func rewrite(_ index: Int, flipping: Bool) throws {
            let fd = open(urls[index].path, O_RDWR | O_NOFOLLOW), offset = off_t(records[index].length) - 1
            try check(fd >= 0)
            defer { close(fd) }
            var byte: UInt8 = 0
            try check(pread(fd, &byte, 1, offset) == 1)
            if flipping { byte ^= 0xff }
            try check(pwrite(fd, &byte, 1, offset) == 1)
        }

        /// error を投げられない hook の中で書き直す。
        func rewriteInHook(_ index: Int, flipping: Bool) {
            do { try rewrite(index, flipping: flipping) } catch { XCTFail("\(error)") }
        }

        /// 巻を壊す。`broken` が偽なら元に戻す。inode は変わらない。
        func apply(_ fault: Fault, at index: Int, broken: Bool) throws {
            let path = urls[index].path, kept = aside.appendingPathComponent(records[index].name).path
            switch fault {
            case .content: try rewrite(index, flipping: true)
            case .length: try check(truncate(path, off_t(records[index].length) + (broken ? 1 : 0)) == 0)
            case .unreadable: try check(chmod(path, broken ? 0 : 0o600) == 0)
            case .missing, .symlink:
                if broken {
                    try check(rename(path, kept) == 0)
                    if fault == .symlink { try check(symlink(kept, path) == 0) }
                } else {
                    if fault == .symlink { try check(unlink(path) == 0) }
                    try check(rename(kept, path) == 0)
                }
            }
        }
    }

    /// 一回の証明で外から見えるものすべて。
    private struct Outcome: Equatable {
        var error: String?
        var hashed: [URL] = []
        var proof: [String: VolumeFileStamp] = [:]
        var createdNext = false
    }

    /// 証明の前から newProof にある、もう実物と合わない証拠。証明した巻のものだけが置き換わる。
    private static func stale(_ volumes: Volumes) -> [String: VolumeFileStamp] {
        Dictionary(uniqueKeysWithValues: (volumes.records.map(\.name) + ["unrelated"]).map { ($0, VolumeFileStamp(stat())) })
    }

    /// `createsNextAfter` の巻の didHash で次の名前を作る。
    private func prove(_ volumes: Volumes, record: VolumePublishJournalRecord? = nil, inodes: [String: UInt64]? = nil,
                       createsNextAfter: Int? = nil) throws -> Outcome {
        var transaction = volumes.transaction, outcome = Outcome()
        if let record { transaction.record = record }
        transaction.newProof = Self.stale(volumes)
        let hashed = Mutex<[URL]>([]), next = volumes.next, trigger = createsNextAfter.map { volumes.urls[$0] }
        transaction.operations.didHash = { url in
            hashed.withLock { $0.append(url) }
            if url == trigger { XCTAssertTrue(FileManager.default.createFile(atPath: next.path, contents: Data("next".utf8))) }
        }
        do { try transaction.validateHashes(in: volumes.directory, inodes: inodes) }
        catch { outcome.error = String(describing: error) }
        outcome.hashed = hashed.withLock { $0 }
        outcome.proof = transaction.newProof
        if trigger != nil { outcome.createdNext = unlink(next.path) == 0 }
        return outcome
    }

    /// `faults` のように壊した巻の証明が、番号順に一つずつ調べた結果になることを確かめる。
    private func assertProof(_ volumes: Volumes, faults: [Int: Fault] = [:], inodes: Inodes = .none, createsNextAfter: Int? = nil,
                             file: StaticString = #filePath, line: UInt = #line) throws {
        let names = volumes.records.map(\.name), first = faults.keys.min() ?? names.count
        var table: [String: UInt64]? = try Dictionary(uniqueKeysWithValues: names.indices.map { (names[$0], try volumes.info($0).st_ino) })
        var identityChanged = false
        switch inodes {
        case .none: table = nil
        case .actual: break
        case .changed(let index): table?[names[index]]? += 1; identityChanged = true
        case .absent(let index): table?[names[index]] = nil; identityChanged = true
        }
        for (index, fault) in faults { try volumes.apply(fault, at: index, broken: true) }

        var expected = Outcome(hashed: Array(volumes.urls.prefix(first)), proof: Self.stale(volumes))
        for index in 0..<first { expected.proof[names[index]] = VolumeFileStamp(try volumes.info(index)) }
        expected.createdNext = createsNextAfter.map { $0 < first } ?? false
        let error: VolumePublishError? = if let fault = faults[first] {
            fault == .unreadable ? .system(EACCES) : .contentMismatch(names[first])
        } else if expected.createdNext { .nameOccupied(volumes.next.lastPathComponent) }
        else if identityChanged {
            .publishedVerificationPending(staging: volumes.transaction.staging.url,
                                          diagnostic: "Published and verified by hash; placed inode changed")
        } else { nil }
        expected.error = error.map { String(describing: $0) }

        XCTAssertEqual(try prove(volumes, inodes: table, createsNextAfter: createsNextAfter), expected,
                       "\(faults) \(inodes) \(String(describing: createsNextAfter))", file: file, line: line)
        for (index, fault) in faults { try volumes.apply(fault, at: index, broken: false) }
    }

    func testEveryVolumeIsProvenInOrder() throws {
        for lengths in [[1], [Self.chunk + 1], Self.small, Self.mixed, Array(repeating: 64, count: ReadLimits().maxVolumeCount)] {
            let volumes = try Volumes(lengths)
            try assertProof(volumes)
            try assertProof(volumes, inodes: .actual)
        }
    }

    func testTheProofStopsAtTheFirstBadVolume() throws {
        for lengths in [[100], Self.mixed] {
            let volumes = try Volumes(lengths)
            for index in lengths.indices {
                for fault in Fault.allCases { try assertProof(volumes, faults: [index: fault], inodes: .actual) }
            }
        }
    }

    /// 合わない巻と、開けずに error を投げる巻のどちらでも、番号の小さい方だけが報告される。
    func testTheLowerOfTwoBadVolumesIsReported() throws {
        let volumes = try Volumes(Self.small)
        for first in Self.small.indices {
            for second in Self.small.indices.dropFirst(first + 1) {
                for one in Fault.allCases {
                    for other in Fault.allCases { try assertProof(volumes, faults: [first: one, second: other]) }
                }
            }
        }
    }

    func testTheNextNameIsCheckedBeforeAndAfterTheHashes() throws {
        let volumes = try Volumes(Self.small), names = volumes.records.map(\.name)
        for created in Self.small.indices {
            try assertProof(volumes, inodes: .actual, createsNextAfter: created)
            // 巻が合わなければその error が先で、inode の変化より次の名前の占有が先。
            try assertProof(volumes, inodes: .changed(created), createsNextAfter: created)
            for bad in Self.small.indices { try assertProof(volumes, faults: [bad: .content], createsNextAfter: created) }
        }
        try volumes.apply(.content, at: 0, broken: true)
        try Data("next".utf8).write(to: volumes.next)
        XCTAssertEqual(try prove(volumes, inodes: [names[1]: 0]),
                       Outcome(error: String(describing: VolumePublishError.nameOccupied(volumes.next.lastPathComponent)),
                               proof: Self.stale(volumes)))
    }

    func testAChangedInodeIsReportedAfterEveryVolumeIsProven() throws {
        let volumes = try Volumes(Self.small)
        for index in Self.small.indices {
            try assertProof(volumes, inodes: .changed(index))
            try assertProof(volumes, inodes: .absent(index))
            for bad in Self.small.indices { try assertProof(volumes, faults: [bad: .unreadable], inodes: .changed(index)) }
        }
    }

    func testAnInvalidRecordOrDirectoryIsRejectedBeforeAnyHash() throws {
        let volumes = try Volumes(Self.small)
        func assertRejected(_ record: VolumePublishJournalRecord, _ error: VolumePublishError, line: UInt = #line) throws {
            XCTAssertEqual(try prove(volumes, record: record), Outcome(error: String(describing: error), proof: Self.stale(volumes)), line: line)
        }
        var record = volumes.transaction.record
        record.totalLength += 1
        try assertRejected(record, .journalUnreadable)
        record.newVolumes = []; record.totalLength = 0
        try assertRejected(record, .validationFailed)
        XCTAssertEqual(rename(volumes.directory.url.path, volumes.directory.url.path + "-moved"), 0)
        try assertRejected(volumes.transaction.record, .system(ENOENT))
    }

    /// hash した後に書かれた巻の証拠は hash した直後のもののままで、後の照合が書き込みに気付く。
    func testAVolumeWrittenAfterItsHashIsNotTrusted() throws {
        for index in Self.small.indices {
            for flipping in [false, true] {
                let volumes = try Volumes(Self.small), urls = volumes.urls
                let before = try volumes.stamps()
                var transaction = volumes.transaction
                transaction.operations.didHash = { url in
                    if url == urls[index] { volumes.rewriteInHook(index, flipping: flipping) }
                }
                try transaction.validateHashes(in: volumes.directory)
                try assertNotTrusted(transaction, volumes, index: index, flipping: flipping, before: before)
            }
        }
    }

    /// `transaction` は、証明の間に `index` の巻を書き直された直後のもの。`before` はその前に採った全巻の stamp。
    private func assertNotTrusted(_ transaction: VolumePublishTransaction, _ volumes: Volumes, index: Int, flipping: Bool,
                                  before: [String: VolumeFileStamp], file: StaticString = #filePath, line: UInt = #line) throws {
        let volume = volumes.records[index], urls = volumes.urls, after = try volumes.stamps()
        XCTAssertEqual(transaction.newProof, before, file: file, line: line)
        XCTAssertNotEqual(after[volume.name], before[volume.name], file: file, line: line)
        let hashed = Mutex<[URL]>([]), rechecked = Mutex<[URL]>([])
        var transaction = transaction
        transaction.operations.didHash = { url in hashed.withLock { $0.append(url) } }
        transaction.operations.didRecheckStamps = { url in rechecked.withLock { $0.append(url) } }

        var placing = transaction
        XCTAssertEqual(try placing.newMatches(volume, in: volumes.directory), !flipping, file: file, line: line)
        XCTAssertEqual(hashed.withLock { $0 }, [urls[index]], file: file, line: line)
        XCTAssertEqual(placing.newProof, flipping ? before : after, file: file, line: line)

        hashed.withLock { $0 = [] }
        var error: VolumePublishError?
        do { try transaction.recheckStamps(in: volumes.directory, beforeProof: before) } catch let caught as VolumePublishError { error = caught }
        XCTAssertEqual(error, flipping ? .contentMismatch(volume.name) : nil, file: file, line: line)
        XCTAssertEqual(rechecked.withLock { $0 }, Array(urls.prefix(index)), file: file, line: line)
        XCTAssertEqual(hashed.withLock { $0 }, flipping ? Array(urls.prefix(index)) : urls, "全巻を hash し直す", file: file, line: line)
        XCTAssertEqual(transaction.newProof, flipping ? before : after, file: file, line: line)
    }
}
