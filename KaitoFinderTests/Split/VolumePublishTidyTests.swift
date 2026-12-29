import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 分割巻の公開と回復の部品を整理しても変えてはいけない順序・名前・判定を固定する。
nonisolated final class VolumePublishTidyTests: XCTestCase {
    // MARK: recoverAll の結果の順序

    /// 巻を staging に揃えたまま所有者がいなくなった保存を作る。
    private func strandedStaging(_ fixture: VolumePublishFixture) throws -> URL {
        let transaction = try fixture.stagedTransaction()
        transaction.journal.release()
        return transaction.staging.url
    }

    /// 索引に載っていない staging を `root` に足す。
    private func unindexedStaging(in root: URL) throws -> URL {
        let fixture = try VolumePublishFixture(), staging = try strandedStaging(fixture)
        // fixture が解放されると、移す前の staging も消える。
        defer { withExtendedLifetime(fixture) {} }
        let moved = root.appendingPathComponent(staging.lastPathComponent, isDirectory: true)
        try FileManager.default.moveItem(at: staging, to: moved)
        return moved
    }

    private func describe(_ result: VolumePublishRecovery.Result) -> String {
        switch result {
        case .recovered(let url, let direction, let disposal): "recovered \(url.path) \(direction) \(disposal)"
        case .held(let url, let reason, let disposal): "held \(url.path) \(reason) \(String(describing: disposal))"
        case .owned(let url): "owned \(url.path)"
        }
    }

    private func discarded(_ staging: URL) -> String { "recovered \(staging.path) discardedPreparation removed" }
    private func held(_ url: URL, _ reason: String) -> String { "held \(url.path) \(reason) nil" }

    func testLaunchRecoveryReportsStoredPathsThenResolvedVolumesThenParents() throws {
        let main = try VolumePublishFixture(), stale = try VolumePublishFixture(), mismatched = try VolumePublishFixture()
        let owned = try VolumePublishFixture(), ready = try VolumePublishFixture(), scanned = try VolumePublishFixture()
        defer { withExtendedLifetime([mismatched, owned]) {} }
        let index = main.index, gate = main.plan.gateName
        let parent = try VolumePublishDirectory(main.root)
        let uuid = try VolumePublishFS.volumeInfo(parent).uuid, root = try VolumePublishFS.volumeRoot(parent)

        // 索引の順と結果の順が違うことを確かめるため、後の段階で片付く項目を先に登録する。
        let staleStaging = try strandedStaging(stale)
        try index.register(staleStaging, volumeUUID: uuid, gateName: gate)
        try index.rebase(XCTUnwrap(index.entries().first),
                         to: main.root.appendingPathComponent("old-mount").appendingPathComponent(staleStaging.lastPathComponent))
        let mismatchedStaging = try strandedStaging(mismatched)
        try index.register(mismatchedStaging, volumeUUID: "unknown-volume", gateName: "another.tar.001")
        let ownedStaging = try strandedStaging(owned)
        try index.register(ownedStaging, volumeUUID: uuid, gateName: gate)
        let owner = try VolumePublishLock.stagingLock(ownedStaging.lastPathComponent, directory: index.stagingLocksURL)
        defer { owner.release() }
        let readyStaging = try strandedStaging(ready)
        try index.register(readyStaging, volumeUUID: uuid, gateName: gate)
        let missing = main.root.appendingPathComponent(VolumePublishFS.stagingPrefix + UUID().uuidString, isDirectory: true)
        try index.register(missing, volumeUUID: "unknown-volume", gateName: gate)

        // 索引から見つけた親と、引数で渡した親にある、索引に無い staging は最後に片付く。
        let beside = try unindexedStaging(in: ready.root), scannedStaging = try strandedStaging(scanned)
        let absent = ["absent-1", "absent-2"].map { main.root.appendingPathComponent($0, isDirectory: true) }
        let bad = main.root.appendingPathComponent("bad-mount", isDirectory: true)
        var operations = VolumePublishOperations.refusingTrash()
        operations.mountedVolumes = { _ in
            var scan: VolumePublishFS.MountScan = [.init(root: root, uuid: uuid)]
            scan.failures = [.init(root: bad, reason: "system(13)")]
            return scan
        }
        let results = VolumePublishRecovery(index: index, operations: operations)
            .recoverAll(parents: [absent[0], scanned.root, absent[1]]).map(describe)

        XCTAssertEqual(Array(results.prefix(7)), [
            "owned \(ownedStaging.path)",
            discarded(readyStaging),
            held(bad, "Mount probe skipped: system(13)"),
            discarded(staleStaging),
            held(mismatchedStaging, "Volume UUID is unavailable or ambiguous; stored-path probe: setChanged"),
            held(missing, "Volume UUID is unavailable or ambiguous"),
            held(absent[0], "Parent unavailable: system(2)")
        ])
        XCTAssertEqual(results.dropFirst(7).first, held(absent[1], "Parent unavailable: system(2)"))
        // 親の走査は Dictionary と readdir の順なので、最後の組は順序を問わない。
        XCTAssertEqual(results.dropFirst(8).sorted(), [discarded(beside), discarded(scannedStaging)].sorted())
        XCTAssertEqual(try index.entries().map(\.stagingPath), [mismatchedStaging, ownedStaging, missing].map(\.path))
        for fixture in [stale, ready, scanned] { try fixture.assertOld() }
    }

    func testDiscoveryFailureKeepsEarlierResultsAndStillScansParents() throws {
        let main = try VolumePublishFixture(), stale = try VolumePublishFixture(), ready = try VolumePublishFixture()
        let index = main.index, gate = main.plan.gateName
        let uuid = try VolumePublishFS.volumeInfo(VolumePublishDirectory(main.root)).uuid
        try index.register(main.root.appendingPathComponent(VolumePublishFS.stagingPrefix + UUID().uuidString, isDirectory: true),
                           volumeUUID: uuid, gateName: gate)
        let readyStaging = try strandedStaging(ready)
        try index.register(readyStaging, volumeUUID: uuid, gateName: gate)
        let scanned = try strandedStaging(stale)
        var operations = VolumePublishOperations.refusingTrash()
        operations.mountedVolumes = { _ in throw VolumePublishTestFault.io }
        let results = VolumePublishRecovery(index: index, operations: operations).recoverAll(parents: [stale.root])
        XCTAssertEqual(results.map(describe),
                       [discarded(readyStaging), held(index.fileURL, "Recovery discovery: io"), discarded(scanned)])
        XCTAssertEqual(try index.entries().count, 1)
    }

    func testMountNotificationReportsOnlyItsVolumeInIndexOrder() throws {
        let directory = try ArchiveTestDirectory(), main = try VolumePublishFixture(), elsewhere = try VolumePublishFixture()
        let mount = try volumePublishTestURL(directory.url), index = main.index, gate = main.plan.gateName
        let mismatched = try VolumePublishFixture(parent: mount), ready = try VolumePublishFixture(parent: mount)
        defer { withExtendedLifetime((directory, elsewhere, mismatched)) {} }
        let uuid = try VolumePublishFS.volumeInfo(VolumePublishDirectory(mount)).uuid
        try index.register(strandedStaging(elsewhere), volumeUUID: "other-volume", gateName: gate)
        let mismatchedStaging = try strandedStaging(mismatched)
        try index.register(mismatchedStaging, volumeUUID: uuid, gateName: "another.tar.001")
        let readyStaging = try strandedStaging(ready)
        try index.register(readyStaging, volumeUUID: uuid, gateName: gate)
        let beside = try unindexedStaging(in: ready.root)
        var operations = VolumePublishOperations.refusingTrash()
        operations.mountedVolumes = { _ in XCTFail("mount の通知では他のマウントを列挙しない"); return [] }
        let results = VolumePublishRecovery(index: index, operations: operations).recoverAll(mountedVolume: mount)
        XCTAssertEqual(results.map(describe),
                       [held(mismatchedStaging, "Volume unavailable: setChanged"), discarded(readyStaging), discarded(beside)])
        XCTAssertEqual(try index.entries().count, 2)
    }

    // MARK: 終わっていない発見への合流

    /// 起動時の回復を staging の発見の途中で時間切れにし、`change` の後、その発見が終わらないうちに `recover` を始める。
    /// 止まっていた発見は 0.3 秒後に戻るので、同じ staging を調べる `recover` はその結果を受け取る。
    /// 返す回数は volume の情報を読んだ回数。止めた一回と、合流しなかった読み取りを数える。
    private func recoverJoiningPendingDiscovery(
        of staging: URL, index: RecoverableWorkIndex, operations: VolumePublishOperations = .refusingTrash(),
        pendingVolume: @escaping @Sendable (VolumePublishFS.VolumeInfo) -> VolumePublishFS.VolumeInfo = { $0 },
        change: () throws -> Void = {}, recover: (VolumePublishRecovery) -> [VolumePublishRecovery.Result]
    ) throws -> (results: [VolumePublishRecovery.Result], volumeReads: Int) {
        let reads = Mutex(0), unblock = DispatchSemaphore(value: 0)
        defer { unblock.signal() }
        var operations = operations
        operations.mountedVolumes = { _ in [] }
        operations.volumeInfo = { directory in
            let info = try VolumePublishFS.volumeInfo(directory)
            guard reads.withLock({ $0 += 1; return $0 == 1 }) else { return info }
            _ = unblock.wait(timeout: .now() + 10)
            return pendingVolume(info)
        }
        let recovery = VolumePublishRecovery(index: index, operations: operations)
        XCTAssertEqual(recovery.recoverAll().map(describe),
                       [held(staging, "Volume UUID is unavailable or ambiguous; stored-path probe: system(60)")])
        try change()
        Thread.detachNewThread { Thread.sleep(forTimeInterval: 0.3); unblock.signal() }
        return (recover(recovery), reads.withLock { $0 })
    }

    func testRecoveryReadsItsOwnIndexEntryWhenJoiningAPendingDiscovery() throws {
        let passes: [(name: String, recover: (VolumePublishRecovery, URL) -> [VolumePublishRecovery.Result])] = [
            ("起動時", { recovery, _ in recovery.recoverAll() }),
            ("mount の通知", { recovery, staging in recovery.recoverAll(mountedVolume: staging.deletingLastPathComponent()) }),
            ("staging の指定", { recovery, staging in [recovery.recover(staging: staging)] })
        ]
        for pass in passes {
            let fixture = try VolumePublishFixture(), index = fixture.index
            let staging = URL(fileURLWithPath: try strandedStaging(fixture).path, isDirectory: true)
            // 止まっている発見は、片付けを許可する前の索引の項目で始まっている。
            let (results, reads) = try recoverJoiningPendingDiscovery(of: staging, index: index,
                change: { try index.authorizeCleanup(staging) }, recover: { pass.recover($0, staging) })
            // 片付けの許可の後は、巻の残る staging を捨てずに残す。許可の前の項目を使うと、準備だけの staging として消える。
            let label = "\(pass.name): \(results), volume の読み取り \(reads) 回"
            if results.count == 1, case .recovered(let url, .cleanup, .kept(let kept)) = results[0] {
                XCTAssertEqual([url.path, kept.path], [staging.path, staging.path], label)
            } else { XCTFail(label) }
            XCTAssertEqual(try? VolumePublishDirectory(staging.appendingPathComponent("new", isDirectory: true)).names().sorted(),
                           fixture.plan.volumes.map(\.name), label)
            XCTAssertEqual(try index.entries().map(\.cleanupAuthorized), [true], label)
            try fixture.assertOld()
        }
    }

    func testMountNotificationUsesItsOwnVolumeWhenJoiningAPendingDiscovery() throws {
        let fixture = try VolumePublishFixture(), staging = try strandedStaging(fixture)
        var operations = VolumePublishOperations.refusingTrash()
        operations.renameStaging = { _, _, _, _ in errno = EBUSY; return -1 }
        // 止まっている発見だけが network の volume と答える。その場での削除に切り替えてよいのは network の volume だけ。
        let (results, reads) = try recoverJoiningPendingDiscovery(of: staging, index: fixture.index, operations: operations, pendingVolume: {
            .init(uuid: $0.uuid, cacheIdentity: $0.cacheIdentity, fileSystem: $0.fileSystem, available: $0.available, hazard: "non-local")
        }, recover: { $0.recoverAll(mountedVolume: fixture.root) })
        XCTAssertEqual(results.map(describe), [held(staging, "system(16)")], "volume の読み取り \(reads) 回")
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))
        try fixture.assertOld()
    }

    // MARK: ディスク上の名前

    func testStagingAreasAndTombstoneKeepTheirNamesOnDisk() throws {
        let fixture = try VolumePublishFixture(), publication = try fixture.begin()
        XCTAssertEqual(try VolumePublishDirectory(publication.stagingURL).names().sorted(), ["journal", "new", "old", "work"])
        XCTAssertEqual(publication.workURL.path, publication.stagingURL.path + "/work/archive.tar")
        publication.cancel()

        var transaction = try fixture.stagedTransaction()
        try transaction.retireOld(hook: { _ in }); _ = try transaction.placeNew(hook: { _ in })
        XCTAssertEqual(try transaction.staging.directory("old").names().sorted(), fixture.layout?.volumes.map(\.url.lastPathComponent))
        try transaction.rollback()
        XCTAssertEqual(try transaction.staging.names().sorted(), ["abandoned", "journal", "old", "work"])
        XCTAssertEqual(try transaction.staging.directory("abandoned").names().sorted(), fixture.plan.volumes.map(\.name))

        let renames = Mutex<[[String]]>([]), name = transaction.staging.url.lastPathComponent
        transaction.operations = .refusingTrash()
        transaction.operations.renameStaging = { fd, from, to, flags in
            renames.withLock { $0.append([from, to]) }
            return renameatx_np(fd, from, fd, to, flags)
        }
        _ = try transaction.discardPrepared()
        XCTAssertEqual(renames.withLock { $0 }, [[name, name + ".discard"]])
        try fixture.assertOld(); try fixture.assertRemoved(transaction.staging.url)
    }

    func testAreaAndTombstoneNamesMatchStagingsLeftByEarlierVersions() throws {
        XCTAssertEqual([VolumePublishArea.work, .new, .old, .abandoned].map(\.rawValue), ["work", "new", "old", "abandoned"])
        let fixture = try VolumePublishFixture(), transaction = try fixture.stagedTransaction(), record = transaction.record
        XCTAssertEqual(VolumePublishArea.old.volumeNames(in: record), fixture.layout?.volumes.map(\.url.lastPathComponent))
        XCTAssertEqual(VolumePublishArea.new.volumeNames(in: record), fixture.plan.volumes.map(\.name))
        XCTAssertEqual(VolumePublishArea.abandoned.volumeNames(in: record), fixture.plan.volumes.map(\.name))
        XCTAssertEqual(VolumePublishArea.work.volumeNames(in: record), ["archive.tar"])

        let name = VolumePublishFS.stagingPrefix + UUID().uuidString, tombstone = name + ".discard"
        XCTAssertEqual(VolumePublishRemoval.tombstoneName(name), tombstone)
        XCTAssertEqual(VolumePublishRemoval.stagingName(name), name)
        XCTAssertEqual(VolumePublishRemoval.stagingName(tombstone), name)
        XCTAssertNil(VolumePublishRemoval.stagingName(tombstone + ".discard"))
        XCTAssertFalse(try transaction.parent.hasStagingOrTombstone(name))
        for present in [name, tombstone] {
            let url = fixture.root.appendingPathComponent(present, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            XCTAssertTrue(try transaction.parent.hasStagingOrTombstone(name))
            try FileManager.default.removeItem(at: url)
        }
    }

    // MARK: 巻名の付け方

    func testNextFileNameMatchesTheFormerDerivationsIncludingWidthOverflow() throws {
        let numbered = ArchiveVolumeSet.Scheme.numbered(stem: "archive.tar", width: 3)
        for scheme in [numbered, .numbered(stem: "a.7z", width: 4),
                       .zipSpanned(stem: "a", volumePrefix: "z", lastExtension: "zip"),
                       .zipSpanned(stem: "a", volumePrefix: "ZX", lastExtension: "ZIPX")] as [ArchiveVolumeSet.Scheme] {
            for count in [0, 1, 2, 3, 9, 10, 98, 99, 100, 998, 999, 1000, 9999] {
                XCTAssertEqual(scheme.nextFileName(after: count), scheme.fileName(forVolumeAt: count, count: count + 1))
            }
        }
        XCTAssertEqual([0, 3, 998, 999].map(numbered.nextFileName(after:)),
                       ["archive.tar.001", "archive.tar.004", "archive.tar.999", "archive.tar.1000"])
        XCTAssertEqual(try VolumePlan(totalLength: 25, schedule: .uniform(size: 10), scheme: numbered).nextVolumeName, "archive.tar.004")

        let fixture = try VolumePublishFixture()
        var record = try fixture.stagedTransaction().record
        XCTAssertEqual(record.nextName, "archive.tar.006")
        XCTAssertEqual(record.nextName, fixture.plan.nextVolumeName)
        record.newVolumes = []
        XCTAssertEqual(record.nextName, "archive.tar.001")
        XCTAssertEqual(fixture.layout?.nextVolumeName, numbered.nextFileName(after: fixture.oldParts.count))
    }

    func testPlanAndJournalAcceptTheSameNumberedSchemes() throws {
        let transaction = try VolumePublishFixture().stagedTransaction()
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(transaction.record)) as? [String: Any])
        // 巻名が 255 byte に収まる境界は、stem 251 byte + "." + 3 桁。
        let cases: [(stem: String, width: Int, valid: Bool)] = [
            ("a", 3, true), ("a", 253, true), ("a", 254, false), ("a", 2, false), ("a", 256, false),
            (String(repeating: "a", count: 251), 3, true), (String(repeating: "a", count: 252), 3, false),
            (String(repeating: "あ", count: 84), 3, false), ("", 3, false), ("..", 3, false), ("a/b", 3, false), ("a\0", 3, false)
        ]
        for (stem, width, valid) in cases {
            let label = "\(stem.utf8.count) byte, width \(width)"
            let scheme = ArchiveVolumeSet.Scheme.numbered(stem: stem, width: width)
            XCTAssertEqual(ArchiveVolumeSet.Scheme.isValidNumberedScheme(stem: stem, width: width), valid, label)
            let plan = Result { try VolumePlan(totalLength: 1, schedule: .single, scheme: scheme) }
            if valid { XCTAssertNoThrow(try plan.get(), label) }
            else { XCTAssertThrowsError(try plan.get(), label) { XCTAssertEqual($0 as? VolumePublishError, .invalidPlan, label) } }

            // journal の検査は巻名も照合するので、巻の無い記録で scheme の判定だけを比べる。
            var fields = json
            fields["stem"] = stem; fields["width"] = width
            fields["oldVolumes"] = [Any](); fields["newVolumes"] = [Any](); fields["oldGate"] = nil; fields["totalLength"] = 0
            fields["newGate"] = scheme.fileName(forVolumeAt: 0, count: 1)
            let record = try JSONDecoder().decode(VolumePublishJournalRecord.self, from: JSONSerialization.data(withJSONObject: fields))
            let journal = Result { try record.validate(stagingName: record.stagingName) }
            if valid { XCTAssertNoThrow(try journal.get(), label) }
            else { XCTAssertThrowsError(try journal.get(), label) { XCTAssertEqual($0 as? VolumePublishError, .journalUnreadable, label) } }
        }
    }

    // MARK: 組み立てた入力の照合

    func testAssembledSetIsRequiredExceptForSingleVolumeInput() throws {
        let another = try VolumePublishFixture(), other = try XCTUnwrap(ArchiveReader.open(url: another.gate).volumeSet)
        func assertChanged(_ body: () throws -> Void, line: UInt = #line) {
            XCTAssertThrowsError(try body(), line: line) { XCTAssertEqual($0 as? VolumePublishError, .setChanged, line: line) }
        }
        for count in [3, 1] {
            let fixture = try VolumePublishFixture(oldCount: count), publication = try fixture.begin()
            defer { publication.cancel() }
            let input = try XCTUnwrap(publication.input), assembled = try ArchiveReader.open(url: fixture.gate).volumeSet
            XCTAssertEqual(assembled?.volumes.count ?? 1, count)
            XCTAssertNoThrow(try publication.verifyAssembledInput(assembled))
            XCTAssertNoThrow(try input.verify(assembled))
            XCTAssertNoThrow(try input.verify(nil, requiresAssembledSet: false))
            if count == 1 {
                XCTAssertNoThrow(try publication.verifyAssembledInput(nil))
                XCTAssertNoThrow(try input.verify(nil))
            } else {
                assertChanged { try publication.verifyAssembledInput(nil) }
                assertChanged { try input.verify(nil) }
            }
            assertChanged { try publication.verifyAssembledInput(other) }
            assertChanged { try input.verify(other) }
            assertChanged { try input.verify(other, requiresAssembledSet: false) }
            // 取り消しは照合より先に見る。
            let progress = Progress(); progress.cancel()
            XCTAssertThrowsError(try publication.verifyAssembledInput(other, progress: progress)) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertThrowsError(try input.verify(other, checkCancellation: { throw CancellationError() })) {
                XCTAssertTrue($0 is CancellationError)
            }
        }
        let created = try VolumePublishFixture(oldCount: 0), publication = try created.begin()
        defer { publication.cancel() }
        XCTAssertNoThrow(try publication.verifyAssembledInput(nil))
        assertChanged { try publication.verifyAssembledInput(other) }
    }

    // MARK: マウントの確認の上限

    /// 実在しない root。probe は root に触れないので、要求の鍵としてだけ使う。
    private func probeRoots(_ count: Int) -> [URL] {
        (0..<count).map { URL(fileURLWithPath: "/KaitoFinder-probe-\($0)-" + UUID().uuidString, isDirectory: true) }
    }

    func testTimedOutProbesUseUpTheWorkerLimitUntilTheyReturn() throws {
        var unblock = DispatchSemaphore(value: 0), started = 0
        // 前のテストの止まった worker が残っていると枠が足りないので、四つとも始められるまでやり直す。
        let settled = ContinuousClock.now.advanced(by: .seconds(10))
        while started != 4, .now < settled {
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            for root in probeRoots(4) {
                XCTAssertThrowsError(try VolumePublishMountProbe.run(root: root, timeout: 0.05) {
                    entered.signal()
                    _ = resume.wait(timeout: .now() + 10)
                    return 0
                }) { XCTAssertEqual($0 as? VolumePublishError, .system(ETIMEDOUT)) }
            }
            started = 0
            while entered.wait(timeout: .now() + 0.2) == .success { started += 1 }
            unblock = resume
            if started != 4 {
                // 数え終わった後に始まる worker も、待ったまま枠を塞がないように、いつも四つ分を戻す。
                for _ in 0..<4 { resume.signal() }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        XCTAssertEqual(started, 4)

        let root = probeRoots(1)[0], probed = Mutex(false)
        XCTAssertThrowsError(try VolumePublishMountProbe.run(root: root) { probed.withLock { $0 = true }; return 1 }) {
            XCTAssertEqual($0 as? VolumePublishError, .system(ETIMEDOUT))
        }
        XCTAssertFalse(probed.withLock { $0 }, "上限に達したら新しい worker を作らない")
        for _ in 0..<4 { unblock.signal() }
        // 止まっていた worker が戻れば枠が空く。
        var value: Int?
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while value == nil, .now < deadline {
            value = try? VolumePublishMountProbe.run(root: root) { 5 }
            if value == nil { Thread.sleep(forTimeInterval: 0.01) }
        }
        XCTAssertEqual(value, 5)
    }

    func testConcurrentHealthyProbesDoNotUseUpTheWorkerLimit() throws {
        let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0), finished = DispatchSemaphore(value: 0)
        let outcomes = Mutex<[String]>([]), roots = probeRoots(5)
        for (index, root) in roots.enumerated() {
            Thread.detachNewThread {
                let outcome: String
                do {
                    outcome = String(try VolumePublishMountProbe.run(root: root, timeout: 10) {
                        entered.signal()
                        _ = unblock.wait(timeout: .now() + 10)
                        return index
                    })
                } catch { outcome = String(describing: error) }
                outcomes.withLock { $0.append(outcome) }
                finished.signal()
            }
        }
        let started = roots.filter { _ in entered.wait(timeout: .now() + 2) == .success }.count
        for _ in roots { unblock.signal() }
        for _ in roots { XCTAssertEqual(finished.wait(timeout: .now() + 5), .success) }
        XCTAssertEqual(started, 5, "まだ時間切れになっていない確認は上限に数えない")
        XCTAssertEqual(outcomes.withLock { $0.sorted() }, ["0", "1", "2", "3", "4"])
    }
}
