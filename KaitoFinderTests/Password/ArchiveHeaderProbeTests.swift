import Darwin
import Foundation
import GyoshukuKit
import KaitoKit
import XCTest
@testable import KaitoFinder

/// ArchiveSession の header 暗号化プローブの失敗と、再読込後の暗号化方針の維持を確かめる（6 テスト）。
/// プローブは編集用の header の形を持たない分割セットだけが使うので、開く・読み直す・保存した後の失敗は分割セットで確かめる。
/// 単一の 7z は開いた reader から読むので、同じ hook が一度も呼ばれずに方針を保つことを確かめる。
/// 書庫は SevenZipUpdateFixture と ArchiveWriter で作る。観測点は willProbeEncryptedHeadersForTesting とその回数・
/// encryptionSettings・isInvalidated・reloadFailure と、保存後の ArchiveReader のパスワード要求。
nonisolated final class ArchiveHeaderProbeTests: XCTestCase {
    private final class Presenter: NSObject, NSFilePresenter, @unchecked Sendable {
        let presentedItemURL: URL?
        let presentedItemOperationQueue = OperationQueue()
        init(_ url: URL) { presentedItemURL = url; super.init() }
    }

    func testUnknownProbeErrorsPreventOpeningSession() throws {
        let directory = try ArchiveTestDirectory()
        let url = try SplitArchiveFixture.split(SevenZipUpdateFixture.frozen("z_aesonlyh", at: directory.url))
        for failure: KaitoError in [.io(EIO), .io(EMFILE), .limitExceeded("header probe")] {
            try ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({ throw failure }) {
                XCTAssertThrowsError(try ArchiveSession(url: url, password: "secret")) {
                    XCTAssertEqual($0 as? KaitoError, failure)
                }
            }
        }
    }

    func testCancelledProbePreventsOpeningSession() async throws {
        let directory = try ArchiveTestDirectory()
        let url = try SplitArchiveFixture.split(SevenZipUpdateFixture.make(directory.url, password: "secret"))
        let task = Task {
            try ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({
                // 最初の open は通し、パスワードなしのプローブだけを取消済み Task で開く。
                withUnsafeCurrentTask { $0?.cancel() }
            }) { try ArchiveSession(url: url, password: "secret") }
        }
        do {
            let session = try await task.value
            await session.close()
            XCTFail("取消されたプローブで session を開いてはいけない")
        } catch is CancellationError { }
        XCTAssertTrue(task.isCancelled)
    }

    /// 単一の 7z の再読込はプローブを使わない。header だけの暗号化も、開いた reader から読んで次の書き込みへ引き継ぐ。
    func testReloadOfSingleFileKeepsHeaderOnlyEncryptionAndNextWriteWithoutProbing() async throws {
        let directory = try ArchiveTestDirectory()
        let url = directory.url.appendingPathComponent("headers-only.7z")
        let writer = try ArchiveWriter.create(url: url, format: .sevenZip,
            options: .init(password: "secret", encryptsSevenZipHeaders: true))
        try writer.addDirectory("private")
        try writer.finish()
        let session = try ArchiveSession(url: url, password: "secret"), probes = ArchiveTestCounter()
        XCTAssertFalse(session.hasEncryptedEntries)
        try await ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({ probes.increment(); throw KaitoError.io(EMFILE) }) {
            try await session.reloadAfterMutation()
        }
        XCTAssertEqual(probes.value, 0)
        let settings = await session.encryptionSettings()
        XCTAssertTrue(settings.encryptsSevenZipHeaders)
        XCTAssertEqual(settings.password, "secret")
        XCTAssertFalse(session.isInvalidated)
        _ = try await session.createFolder(in: "", progress: Progress())
        XCTAssertThrowsError(try ArchiveReader.open(url: url)) {
            XCTAssertEqual($0 as? KaitoError, .passwordRequired)
        }
        _ = try ArchiveReader.open(url: url, options: .kaitoFinder(password: "secret"))
        await session.close()
    }

    func testReloadProbeFailureOfSplitSetPreservesHeaderEncryption() async throws {
        for (fixture, encrypted) in [("z_aesonlyh", true), ("z_aesh", true), ("z_aes", false)] {
            let directory = try ArchiveTestDirectory()
            let url = try SplitArchiveFixture.split(SevenZipUpdateFixture.frozen(fixture, at: directory.url))
            let session = try ArchiveSession(url: url, password: "secret"), probes = ArchiveTestCounter()
            try await ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({ probes.increment(); throw KaitoError.io(EMFILE) }) {
                try await session.reloadAfterMutation()
            }
            XCTAssertEqual(probes.value, 1, fixture)
            XCTAssertFalse(session.isInvalidated, fixture)
            let settings = await session.encryptionSettings()
            XCTAssertEqual(settings.encryptsSevenZipHeaders, encrypted, fixture)
            XCTAssertEqual(settings.password, "secret", fixture)
            await session.close()
        }
    }

    /// 公開した直後の再読込でプローブが失敗しても、その保存で新しく決めたパスワードと header の方針を保つ。
    func testReloadProbeFailureAfterSplitSaveKeepsNewPasswordSettings() async throws {
        let directory = try ArchiveTestDirectory(), local = try volumePublishTestURL(directory.url)
        let root = local.appendingPathComponent("set", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let gate = try SplitArchiveFixture.split(SevenZipUpdateFixture.make(root)), probes = ArchiveTestCounter()
        let session = try ArchiveSession(url: gate, splitEditing: .onSave,
            volumeMetadataStore: ArchiveVolumeMetadataStore(fileURL: local.appendingPathComponent("support/metadata.json")))
        XCTAssertTrue(session.capabilities.splitSave)
        let before = await session.encryptionSettings()
        XCTAssertNil(before.password)
        XCTAssertFalse(before.encryptsSevenZipHeaders)

        let settings = ArchiveEncryptionSettings(password: "new-key", encryptsSevenZipHeaders: true)
        var pending = ArchivePendingChanges()
        pending.outputEncryption = settings
        let layout = try XCTUnwrap(session.volumeLayout).publicationLayout(), snapshot = try await session.deferredSnapshot()
        let target = VolumeSetTarget(parent: root, layout: layout, expected: await session.sourceIdentity,
            schedule: .uniform(size: layout.volumes[0].length), filePresenter: Presenter(gate))
        var hooks = ArchiveSplitSaveHooks()
        hooks.operations.trash = { _ in throw CocoaError(.fileWriteUnknown) }
        hooks.operations.coordinate = { _, _, queue, acquired in queue.addOperation { acquired(nil) } }
        let publication = ArchiveSavePublication(); defer { publication.finish() }
        let result = try await ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({ probes.increment(); throw KaitoError.io(EIO) }) {
            try await session.savePendingSplit(pending, baseGeneration: snapshot.generation, target: target,
                estimatedLength: layout.volumes.reduce(0) { $0 + $1.length }, progress: Progress(), publication: publication,
                index: RecoverableWorkIndex(fileURL: local.appendingPathComponent("support/index.json")), hooks: hooks,
                willPublish: nil, willReload: nil)
        }
        XCTAssertEqual(probes.value, 1)
        XCTAssertNil(result.reloadFailure)
        XCTAssertFalse(session.isInvalidated)
        XCTAssertGreaterThan(try XCTUnwrap(session.volumeLayout).volumes.count, 1)
        let actual = await session.encryptionSettings()
        XCTAssertTrue(actual.encryptsSevenZipHeaders)
        XCTAssertEqual(actual.password, settings.password)
        XCTAssertThrowsError(try ArchiveReader.open(url: gate)) {
            XCTAssertEqual($0 as? KaitoError, .passwordRequired)
        }
        await session.close()
    }

    /// 単一の 7z の保存とパスワードの変更は、公開した後もプローブを使わずに新しい方針を採る。
    func testSavesOfSingleFileAdoptNewPasswordSettingsWithoutProbing() async throws {
        for deferred in [false, true] {
            let directory = try ArchiveTestDirectory()
            let url = try SevenZipUpdateFixture.make(directory.url)
            let session = try ArchiveSession(url: url), probes = ArchiveTestCounter()
            let settings = ArchiveEncryptionSettings(password: "new-key", encryptsSevenZipHeaders: true)
            try await ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({ probes.increment(); throw KaitoError.io(EIO) }) {
                let result: ArchivePasswordEditResult
                if deferred {
                    var pending = ArchivePendingChanges()
                    pending.outputEncryption = settings
                    let publication = ArchiveSavePublication(); defer { publication.finish() }
                    result = try await session.savePending(pending, baseGeneration: session.generation,
                        progress: Progress(), publication: publication)
                } else {
                    result = try await session.updatePassword(.set, settings: settings, progress: Progress())
                }
                XCTAssertNil(result.reloadFailure)
            }
            XCTAssertEqual(probes.value, 0, "deferred=\(deferred)")
            let actual = await session.encryptionSettings()
            XCTAssertTrue(actual.encryptsSevenZipHeaders)
            XCTAssertEqual(actual.password, settings.password)
            await session.close()
        }
    }
}
