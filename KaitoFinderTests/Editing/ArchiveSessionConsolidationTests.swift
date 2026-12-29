import Darwin
import Foundation
import GyoshukuKit
@_spi(SevenZipEditLayout) import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// ArchiveSession が reader を差し替えるたびに公開する値、パスワードの変更と保存の再試行、編集可否の通知、
/// header の暗号化の判定、暗号化の事実を求める回数、保存前モードの ZIP の検証回数を固定する。
/// 観測点は公開の property・encryptionSettings・ArchiveStageDiagnostics・ArchiveReservationDiagnostics・kaitoFinderOpenCount。
nonisolated final class ArchiveSessionConsolidationTests: XCTestCase {
    private enum Entry: CaseIterable { case immediate, deferred }

    // MARK: - fixture

    private func archive(_ root: URL, format: GyoshukuKit.ArchiveFormat, settings: ArchiveEncryptionSettings = .init()) throws -> URL {
        let url = root.appendingPathComponent("original." + ArchiveCreationPlan.filenameExtension(for: format))
        let writer = try ArchiveWriter.create(url: url, format: format, options: settings.applying(to: .init(), format: format))
        for name in ["keep", "second", "folder/child"] {
            try writer.add(data: Data(repeating: UInt8(name.count), count: 3000), as: name, modificationDate: SevenZipUpdateFixture.date)
        }
        try writer.finish()
        return url
    }

    private func openCount() -> Int { ReaderOptions.kaitoFinderOpenCount.withLock { $0 } }

    /// 分割セットの配置を、一時フォルダの symlink の表記に左右されない形にする。
    private func layout(_ session: ArchiveSession) -> [String] {
        guard let layout = session.volumeLayout else { return [] }
        return ["\(layout.scheme) \(layout.openedVolumeIndex) \(String(describing: layout.savedSchedule))"]
            + layout.volumes.map { "\($0.url.resolvingSymlinksInPath().path) \($0.length)" }
    }

    /// 同じ書庫を同じパスワードで開き直した session と、公開している値がすべて一致する。
    private func assertPublishesFreshState(_ session: ArchiveSession, splitEditing: ArchiveCapabilities.SplitEditing = .refused, _ message: String,
                                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let password = await session.password
        let fresh = try ArchiveSession(url: session.sourceURL, password: password, splitEditing: splitEditing)
        XCTAssertEqual(session.format, fresh.format, message, file: file, line: line)
        XCTAssertEqual(layout(session), layout(fresh), message, file: file, line: line)
        XCTAssertEqual(session.dictionarySizeLimit, fresh.dictionarySizeLimit, message, file: file, line: line)
        XCTAssertEqual(session.hasEncryptedEntries, fresh.hasEncryptedEntries, message, file: file, line: line)
        XCTAssertEqual(session.hasKnownPassword, fresh.hasKnownPassword, message, file: file, line: line)
        XCTAssertEqual(session.capabilities.mode, fresh.capabilities.mode, message, file: file, line: line)
        XCTAssertEqual(session.capabilities.refusal, fresh.capabilities.refusal, message, file: file, line: line)
        XCTAssertEqual(session.capabilities.splitSave, fresh.capabilities.splitSave, message, file: file, line: line)
        let entries = await session.entries(), settings = await session.encryptionSettings(), identity = await session.sourceIdentity
        let freshEntries = await fresh.entries(), freshSettings = await fresh.encryptionSettings(), freshIdentity = await fresh.sourceIdentity
        XCTAssertEqual(entries, freshEntries, message, file: file, line: line)
        XCTAssertEqual(settings, freshSettings, message, file: file, line: line)
        XCTAssertEqual(settings.zipEncryption, ArchiveEncryptionSettings.zipMethod(in: freshEntries), message, file: file, line: line)
        XCTAssertEqual(identity, freshIdentity, message, file: file, line: line)
        await fresh.close()
    }

    // MARK: - reader の差し替え

    func testAcceptedPasswordPublishesFreshState() async throws {
        for (format, zipEncryption) in [(.zip, .aes256), (.zip, .zipCrypto), (.sevenZip, .aes256)] as [(GyoshukuKit.ArchiveFormat, ZipEncryption)] {
            for splits in [false, true] {
                let directory = try ArchiveTestDirectory(), label = "\(format) \(zipEncryption) split=\(splits)"
                let whole = try archive(directory.url, format: format, settings: .init(password: "secret", zipEncryption: zipEncryption))
                let session = try ArchiveSession(url: splits ? SplitArchiveFixture.split(whole) : whole, splitEditing: .onSave)
                XCTAssertTrue(session.hasEncryptedEntries, label)
                XCTAssertFalse(session.hasKnownPassword, label)
                XCTAssertEqual(session.capabilities.refusal, .encrypted, label)
                session.setPasswordPrompt(PasswordPrompts.fixed("secret"))
                let password = try await session.preparedPassword()
                XCTAssertEqual(password, "secret", label)
                XCTAssertTrue(session.hasKnownPassword, label)
                try await assertPublishesFreshState(session, splitEditing: .onSave, label)
                await session.close()
            }
        }
    }

    func testMovedFolderOfSplitSetPublishesFreshState() async throws {
        for format in [.zip, .sevenZip, .tar] as [GyoshukuKit.ArchiveFormat] {
            let directory = try ArchiveTestDirectory(), password = format == .tar ? nil : "secret"
            let source = directory.url.appendingPathComponent("source", isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            let gate = try SplitArchiveFixture.split(archive(source, format: format, settings: .init(password: password, zipEncryption: .zipCrypto, encryptsSevenZipHeaders: true)))
            let session = try ArchiveSession(url: gate, password: password, splitEditing: .onSave)
            let moved = directory.url.appendingPathComponent("moved", isDirectory: true)
            try FileManager.default.moveItem(at: source, to: moved)
            let followed = try await session.followDeferredMove(to: moved.appendingPathComponent(gate.lastPathComponent))
            XCTAssertTrue(followed, "\(format)")
            XCTAssertEqual(session.volumeLayout?.volumes.count, 3, "\(format)")
            try await assertPublishesFreshState(session, splitEditing: .onSave, "\(format)")
            _ = try await session.deferredSnapshot()
            await session.close()
        }
    }

    func testReloadsPublishFreshState() async throws {
        for format in [.zip, .sevenZip] as [GyoshukuKit.ArchiveFormat] {
            for fallback in [false, true] {
                let directory = try ArchiveTestDirectory(), session = try ArchiveSession(url: archive(directory.url, format: format))
                try await ArchiveSession.willAdoptReaderForTesting.withValue({ if fallback { $0.verificationPassword = "mismatched" } }) {
                    for (action, settings) in [
                        (.set, .init(password: "first", zipEncryption: .zipCrypto, encryptsSevenZipHeaders: true)),
                        (.change, .init(password: "second")), (.remove, .init())
                    ] as [(ArchivePasswordAction, ArchiveEncryptionSettings)] {
                        let label = "\(format) \(action) fallback=\(fallback)"
                        let result = try await session.updatePassword(action, settings: settings, progress: Progress())
                        XCTAssertNil(result.reloadFailure, label)
                        try await assertPublishesFreshState(session, label)
                        _ = try await session.createFolder(in: "", progress: Progress())
                        try await assertPublishesFreshState(session, label + " folder")
                    }
                }
                await session.close()
            }
        }
    }

    /// 外部で別の形式や暗号方式の書庫に置き換わり、分割セットの巻数が変わっても、再読込はすべての値を一緒に改める。
    func testExternalReplacementsPublishFreshState() async throws {
        let directory = try ArchiveTestDirectory(), url = directory.url.appendingPathComponent("replaced")
        let session: ArchiveSession
        do {
            try FileManager.default.moveItem(at: archive(directory.url, format: .zip, settings: .init(password: "secret", zipEncryption: .zipCrypto)), to: url)
            session = try ArchiveSession(url: url, password: "secret")
        }
        for (format, zipEncryption, password) in [(.tar, .aes256, nil), (.sevenZip, .aes256, "secret"), (.zip, .aes256, "secret"),
                                                  (.zip, .zipCrypto, "secret"), (.zip, .aes256, nil)]
            as [(GyoshukuKit.ArchiveFormat, ZipEncryption, String?)] {
            let next = try archive(directory.url, format: format, settings: .init(password: password, zipEncryption: zipEncryption, encryptsSevenZipHeaders: true))
            XCTAssertEqual(rename(next.path, url.path), 0)
            try await session.reloadAfterMutation()
            try await assertPublishesFreshState(session, "\(format) \(zipEncryption) \(password ?? "plain")")
        }
        await session.close()

        let gate = try SplitArchiveFixture.split(archive(directory.url, format: .tar))
        let set = try ArchiveSession(url: gate, splitEditing: .onSave)
        XCTAssertEqual(set.volumeLayout?.volumes.count, 3)
        for volume in try XCTUnwrap(set.volumeLayout).volumes { try FileManager.default.removeItem(at: volume.url) }
        _ = try SplitArchiveFixture.split(archive(directory.url, format: .tar), count: 5)
        try await set.reloadAfterMutation()
        XCTAssertEqual(set.volumeLayout?.volumes.count, 5)
        try await assertPublishesFreshState(set, splitEditing: .onSave, "five volumes")
        await set.close()
    }

    func testUndoRestorePublishesFreshState() async throws {
        for format in [.zip, .sevenZip] as [GyoshukuKit.ArchiveFormat] {
            let directory = try ArchiveTestDirectory(), url = try archive(directory.url, format: format)
            let session = try ArchiveSession(url: url), stack = ArchiveUndoStack(clone: { source, destination in
                do { try FileManager.default.copyItem(at: source, to: destination); return 0 } catch { return EIO }
            })
            let encryption = await session.encryptionSettings()
            let slot = try XCTUnwrap(stack.capture(url, encryption: encryption, verification: session.entryVerification))
            _ = try await session.updatePassword(.set, settings: .init(password: "secret", zipEncryption: .zipCrypto, encryptsSevenZipHeaders: true), progress: Progress())
            stack.recordMutation(slot)
            for expected in [nil, "secret"] {
                let id = try XCTUnwrap(stack.slots.first).id
                try await session.restoreUndoSlot(id, from: stack)
                let password = await session.password
                XCTAssertEqual(password, expected, "\(format)")
                try await assertPublishesFreshState(session, "\(format) \(expected ?? "plain")")
            }
            await stack.dispose()
            await session.close()
        }
    }

    /// 確認だけの門は、読み出しの門と同じ理由で断る。
    func testRequireOpenRefusesLikeTheReadingGate() async throws {
        let directory = try ArchiveTestDirectory(), url = try archive(directory.url, format: .zip)
        let changed = try ArchiveSession(url: url), closed = try ArchiveSession(url: url)
        await closed.close()
        try await changed.requireOpen()
        do { try await closed.requireOpen(); XCTFail("closed") } catch { XCTAssertTrue(error is CancellationError) }
        try FileManager.default.removeItem(at: url)
        try Data("replaced".utf8).write(to: url)
        do { try await changed.requireOpen(); XCTFail("changed") } catch { XCTAssertEqual(error as? ArchiveEditError, .archiveChanged) }
        do { try await changed.reloadAfterMutation(); XCTFail("unreadable") } catch { }
        do { try await changed.requireOpen(); XCTFail("invalidated") } catch {
            guard case ExtractionFailure.refused(let message) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(message, String(localized: "変更後のアーカイブを読み直せませんでした。"))
        }
        await changed.close()
    }

    // MARK: - パスワードの変更と保存

    private final class PublicationTrace: Sendable {
        let route = SevenZipUpdateTrace()
        let modes = Mutex<[ArchiveCapabilities.Mode]>([])

        /// 公開の経路に加えて、名前索引を次の世代へ進めるときに渡された、実際に公開した mode を集める。
        func observing<T>(_ body: () async throws -> T) async rethrows -> T {
            try await route.observing {
                try await ArchiveSession.nameIndexChangeForTesting.withValue({ change in
                    self.modes.withLock { $0.append(change.mode) }
                    return change
                }, operation: body)
            }
        }
    }

    /// 即時モードの変更と、保存前モードの保存のどちらかで、出力の暗号化を settings に変える。
    private func reencrypt(_ entry: Entry, _ session: ArchiveSession, action: ArchivePasswordAction,
                           settings: ArchiveEncryptionSettings) async throws -> ArchivePasswordEditResult {
        switch entry {
        case .immediate: return try await session.updatePassword(action, settings: settings, progress: Progress())
        case .deferred:
            var pending = ArchivePendingChanges()
            pending.outputEncryption = settings
            return try await save(pending, session)
        }
    }

    private func save(_ pending: ArchivePendingChanges, _ session: ArchiveSession) async throws -> ArchivePasswordEditResult {
        let publication = ArchiveSavePublication()
        defer { publication.finish() }
        return try await session.savePending(pending, baseGeneration: session.generation, progress: Progress(), publication: publication)
    }

    /// session を通さず、同じ transaction に mode を直接渡して暗号化を外す。暗号化しない出力は乱数を含まない。
    private func removeEncryptionDirectly(_ url: URL, format: GyoshukuKit.ArchiveFormat, mode: ArchiveCapabilities.Mode) throws {
        let entries = try ArchiveReader.open(url: url, options: .kaitoFinder(password: "secret")).entries
        let options = ArchiveEncryptionSettings().applying(to: .init(), format: format)
        try ArchiveImportTransaction.publish(archive: url, mode: mode, options: options, password: "secret", progress: Progress(),
            ledger: .forTesting(plan: .init(counted: 1, additions: [], itemCount: 1,
                carriedBytes: ArchiveWriteProgress.carriedBytes(entries), changesExisting: true)), willPublish: nil,
            expectedOutput: .init(projected: entries, mode: mode, zipEncryption: format == .zip ? .init(options) : nil,
                                  sevenZipEncryption: format == .sevenZip ? false : nil)) { editor in
                if mode != .rewrite(.zip) {
                    try XCTUnwrap(editor as? any ArchiveReencrypting).reencryptExistingEntries(currentPassword: "secret")
                }
        }
    }

    func testPasswordRemovalPublishesTheSameBytesAndModeAsTheTransaction() async throws {
        for (format, retries, mode) in [(.zip, false, .inPlace), (.zip, true, .rewrite(.zip)), (.sevenZip, false, .update(.sevenZip))]
            as [(GyoshukuKit.ArchiveFormat, Bool, ArchiveCapabilities.Mode)] {
            for entry in Entry.allCases {
                let directory = try ArchiveTestDirectory(), label = "\(format) retries=\(retries) \(entry)"
                let url = try archive(directory.url, format: format, settings: .init(password: "secret"))
                let expected = directory.url.appendingPathComponent("expected." + url.pathExtension)
                try FileManager.default.copyItem(at: url, to: expected)
                try removeEncryptionDirectly(expected, format: format, mode: mode)
                let session = try ArchiveSession(url: url, password: "secret"), trace = PublicationTrace(), attempts = ArchiveTestCounter()
                _ = await session.currentNameIndex()
                try await trace.observing {
                    try await ArchiveImportTransaction.willCommitUpdaterForTesting.withValue({
                        attempts.increment()
                        if retries { throw UpdaterError.nonRelocatableEntry(index: 0, name: "keep", reason: "offset") }
                    }) {
                        let result = try await reencrypt(entry, session, action: .remove, settings: .init())
                        XCTAssertNil(result.reloadFailure, label)
                    }
                }
                XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: expected), label)
                XCTAssertEqual(attempts.value, 1, label)
                trace.route.assertRoute(retries ? [.updaterOpen, .rewriterOpen] : [.updaterOpen])
                // 即時の変更は、その場の更新だけが索引を引き継ぐ。
                XCTAssertEqual(trace.modes.withLock { $0 }, entry == .deferred || mode == .inPlace ? [mode] : [], label)
                try await assertPublishesFreshState(session, label)
                await session.close()
            }
        }
    }

    func testPlainSavesPublishTheSameBytesAndModeAsTheTransaction() async throws {
        for (format, mode) in [(.zip, .inPlace), (.sevenZip, .update(.sevenZip)), (.tar, .update(.tar)), (.lha, .update(.lha))]
            as [(GyoshukuKit.ArchiveFormat, ArchiveCapabilities.Mode)] {
            let directory = try ArchiveTestDirectory(), url = try archive(directory.url, format: format)
            let expected = directory.url.appendingPathComponent("expected." + url.pathExtension)
            try FileManager.default.copyItem(at: url, to: expected)
            let entries = try ArchiveReader.open(url: expected, options: .kaitoFinder()).entries, target = try XCTUnwrap(entries.first { $0.name == "keep" })
            let plan = try ArchiveEditPlan.build(removing: [], renaming: [.init(selection: SevenZipUpdateFixture.selection(target), name: "renamed")],
                                                 existing: entries, format: mode.outputFormat)
            _ = try ArchiveEditTransaction.run(plan: plan, archive: expected, mode: mode, progress: Progress())
            let session = try ArchiveSession(url: url), trace = PublicationTrace()
            _ = await session.currentNameIndex()
            var pending = ArchivePendingChanges()
            pending.renames[.init(index: target.index, expectedName: target.name, baseGeneration: 0)] = "renamed"
            try await trace.observing {
                let result = try await save(pending, session)
                XCTAssertNil(result.reloadFailure, "\(format)")
            }
            XCTAssertEqual(try Data(contentsOf: url), try Data(contentsOf: expected), "\(format)")
            XCTAssertEqual(trace.modes.withLock { $0 }, [mode], "\(format)")
            try await assertPublishesFreshState(session, "\(format)")
            await session.close()
        }
    }

    /// 現在の 7z を組み直せないときだけ、パスワードの変更は書き直しへ下げる。保存前モードと即時モードで同じ。
    func testSevenZipReencryptionDowngradesOnlyWhenTheAssessmentRequiresIt() async throws {
        for (fixture, mode) in [("g_plain", .update(.sevenZip)), ("bcj2", .rewrite(.sevenZip)), ("archive_properties", .rewrite(.sevenZip))]
            as [(String, ArchiveCapabilities.Mode)] {
            for entry in Entry.allCases {
                let directory = try ArchiveTestDirectory(), url = try SevenZipUpdateFixture.frozen(fixture, at: directory.url)
                let contents = try ArchiveOracle.contents(SevenZipUpdateFixture.reader(url), including: .nonDirectories)
                let session = try ArchiveSession(url: url), trace = PublicationTrace(), label = "\(fixture) \(entry)"
                XCTAssertEqual(session.capabilities.sevenZipAssessment?.canReencrypt, mode == .update(.sevenZip), label)
                _ = await session.currentNameIndex()
                try await trace.observing {
                    let result = try await reencrypt(entry, session, action: .set, settings: .init(password: "secret", encryptsSevenZipHeaders: true))
                    XCTAssertNil(result.reloadFailure, label)
                }
                trace.route.assertRoute([mode == .update(.sevenZip) ? .updaterOpen : .rewriterOpen])
                XCTAssertEqual(trace.modes.withLock { $0 }, entry == .deferred ? [mode] : [], label)
                XCTAssertEqual(try ArchiveOracle.contents(SevenZipUpdateFixture.reader(url), including: .nonDirectories), contents, label)
                try await assertPublishesFreshState(session, label)
                await session.close()
            }
        }
    }

    /// 再試行も失敗したら、その失敗をそのまま返す。updater の invalidArchive はどちらの試行でも以後の編集を断り、原本と鍵は変わらない。
    func testFailedAttemptsKeepTheirErrorsAndRefusals() async throws {
        let retry = UpdaterError.nonRelocatableEntry(index: 0, name: "keep", reason: "offset")
        for entry in Entry.allCases {
            for (first, second, refuses) in [
                (retry, UpdaterError.invalidArchive("second attempt"), true),
                (retry, UpdaterError.nonRelocatableEntry(index: 1, name: "second", reason: "again"), false),
                (UpdaterError.invalidArchive("first attempt"), nil, true)
            ] as [(UpdaterError, UpdaterError?, Bool)] {
                let directory = try ArchiveTestDirectory(), url = try archive(directory.url, format: .zip, settings: .init(password: "secret"))
                let original = try Data(contentsOf: url), session = try ArchiveSession(url: url, password: "secret")
                let label = "\(entry) \(first) \(String(describing: second))", commits = ArchiveTestCounter(), trace = PublicationTrace()
                do {
                    try await trace.observing {
                        try await ArchiveImportTransaction.willCommitUpdaterForTesting.withValue({ throw first }) {
                            try await ArchiveImportTransaction.didCommitForTesting.withValue({ _ in
                                commits.increment()
                                if let second { throw second }
                            }) { _ = try await reencrypt(entry, session, action: .change, settings: .init(password: "new", zipEncryption: .zipCrypto)) }
                        }
                    }
                    XCTFail("Injected failures must not publish: \(label)")
                } catch { XCTAssertEqual(error as? UpdaterError, second ?? first, label) }
                XCTAssertEqual(commits.value, second == nil ? 0 : 1, label)
                trace.route.assertRoute(second == nil ? [.updaterOpen] : [.updaterOpen, .rewriterOpen])
                XCTAssertEqual(session.capabilities.refusal, refuses ? .unavailable(second == nil ? "first attempt" : "second attempt") : nil, label)
                XCTAssertEqual(try Data(contentsOf: url), original, label)
                XCTAssertEqual(session.generation, 0, label)
                let password = await session.password, settings = await session.encryptionSettings()
                XCTAssertEqual(password, "secret", label)
                XCTAssertEqual(settings, .init(password: "secret"), label)
                try ArchiveOracle.assertNoWorkFiles(in: directory.url)
                await session.close()
            }
        }
    }

    /// 暗号化を変えない保存と 7z の変更は、nonRelocatableEntry で書き直しをやり直さない。
    func testNonRelocatableEntriesRetryOnlyForZIPReencryption() async throws {
        for (format, entry) in [(.zip, nil), (.sevenZip, .immediate), (.sevenZip, .deferred)] as [(GyoshukuKit.ArchiveFormat, Entry?)] {
            let directory = try ArchiveTestDirectory(), url = try archive(directory.url, format: format)
            let original = try Data(contentsOf: url), session = try ArchiveSession(url: url), trace = PublicationTrace(), label = "\(format) \(String(describing: entry))"
            do {
                try await trace.observing {
                    try await ArchiveImportTransaction.willCommitUpdaterForTesting.withValue({
                        throw UpdaterError.nonRelocatableEntry(index: 0, name: "keep", reason: "offset")
                    }) {
                        if let entry { _ = try await reencrypt(entry, session, action: .set, settings: .init(password: "new")) }
                        else {
                            var pending = ArchivePendingChanges()
                            pending.createdFolders = [.init(id: UUID(), path: "new/")]
                            _ = try await save(pending, session)
                        }
                    }
                }
                XCTFail("The failure must reach the caller: \(label)")
            } catch UpdaterError.nonRelocatableEntry { }
            trace.route.assertRoute([.updaterOpen])
            XCTAssertEqual(try Data(contentsOf: url), original, label)
            XCTAssertTrue(session.capabilities.canEdit, label)
            XCTAssertFalse(session.hasKnownPassword, label)
            await session.close()
        }
    }

    // MARK: - 編集可否の通知

    /// 観測側は main actor の Task で呼ばれる。先に積まれた分を終わらせてから数える。
    @MainActor private func notifications(_ counter: ArchiveTestCounter) async -> Int {
        for _ in 0..<3 { await Task { @MainActor in }.value }
        return counter.value
    }

    @MainActor func testEnvironmentChangesOfSplitSetNotifyTheObserver() async throws {
        let directory = try ArchiveTestDirectory(), root = directory.url.appendingPathComponent("set", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let gate = try SplitArchiveFixture.split(archive(root, format: .tar)), session = try ArchiveSession(url: gate, splitEditing: .onSave)
        let second = try XCTUnwrap(session.volumeLayout).volumes[1].url, counter = ArchiveTestCounter()
        session.setCapabilitiesObserver { counter.increment() }
        _ = try await session.deferredSnapshot()

        func refused(_ expected: (ArchiveCapabilities.Refusal?) -> Bool, _ message: String) async throws {
            let before = await notifications(counter)
            do { _ = try await session.deferredSnapshot(); XCTFail(message) } catch is ExtractionFailure { }
            XCTAssertTrue(expected(session.capabilities.refusal), message)
            let after = await notifications(counter)
            XCTAssertGreaterThan(after, before, message)
        }
        func allowed(_ message: String) async throws {
            let before = await notifications(counter)
            _ = try await session.deferredSnapshot()
            XCTAssertTrue(session.capabilities.canEdit, message)
            let after = await notifications(counter)
            XCTAssertGreaterThan(after, before, message)
        }
        /// 予約のたびに調べ直しても、結果が同じなら知らせない。
        func unchanged(_ message: String) async throws {
            let before = await notifications(counter), capabilities = session.capabilities
            for _ in 0..<3 { _ = try? await session.deferredSnapshot() }
            XCTAssertEqual(session.capabilities, capabilities, message)
            let after = await notifications(counter)
            XCTAssertEqual(after, before, message)
        }
        try await unchanged("untouched")
        // 読めない印は、別のセットの巻が混ざった証拠として扱う。
        XCTAssertEqual(setxattr(second.path, ArchiveVolumeMetadata.setKey, "x", 1, 0, 0), 0)
        try await refused({ $0 == .mixedVolumes }, "mixed volumes")
        try await unchanged("still mixed")
        XCTAssertEqual(removexattr(second.path, ArchiveVolumeMetadata.setKey, 0), 0)
        try await allowed("volumes restored")
        try await unchanged("still restored")
        XCTAssertEqual(chmod(root.path, 0o555), 0)
        defer { chmod(root.path, 0o700) }
        try await refused({ if case .unavailable = $0 { true } else { false } }, "read-only folder")
        try await unchanged("still read-only")
        XCTAssertEqual(chmod(root.path, 0o700), 0)
        try await allowed("folder restored")
        await session.close()
    }

    /// 分割セットの編集の扱いは一つの値で決まり、即時モードだけが巻の揃ったセットを求める。
    func testSplitEditingDecidesTheCapabilitiesOfVolumeSets() async throws {
        XCTAssertEqual(ArchiveCapabilities.SplitEditing(.onSave), .onSave)
        XCTAssertEqual(ArchiveCapabilities.SplitEditing(.immediate), .immediate)
        let directory = try ArchiveTestDirectory(), gate = try SplitArchiveFixture.split(archive(directory.url, format: .tar))
        func capabilities(_ splitEditing: ArchiveCapabilities.SplitEditing) async throws -> ArchiveCapabilities {
            let session = try ArchiveSession(url: gate, splitEditing: splitEditing), result = session.capabilities
            await session.close()
            return result
        }
        var actual = try await capabilities(.refused)
        XCTAssertEqual(actual, .init(refusal: .splitArchive))
        actual = try await capabilities(.onSave)
        XCTAssertEqual(actual, .init(mode: .rewrite(.tar), splitSave: true))
        actual = try await capabilities(.immediate)
        XCTAssertEqual(actual, .init(mode: .rewrite(.tar), splitSave: true, splitIrreversible: true))
        // 先頭の巻から次の巻へ 1 byte 移すと、途中の巻が先頭より大きくなる。
        let second = gate.deletingPathExtension().appendingPathExtension("002")
        var first = try Data(contentsOf: gate)
        let moved = first.removeLast()
        try first.write(to: gate)
        try (Data([moved]) + Data(contentsOf: second)).write(to: second)
        actual = try await capabilities(.onSave)
        XCTAssertEqual(actual, .init(mode: .rewrite(.tar), splitSave: true))
        actual = try await capabilities(.immediate)
        XCTAssertEqual(actual, .init(refusal: .unevenSplitArchive))
    }

    /// 移動への追従は、編集可否が変わらなくても書庫名の表示を更新させる。
    @MainActor func testFollowedMovesNotifyTheObserver() async throws {
        let directory = try ArchiveTestDirectory(), url = try archive(directory.url, format: .zip)
        let session = try ArchiveSession(url: url), counter = ArchiveTestCounter()
        session.setCapabilitiesObserver { counter.increment() }
        let moved = directory.url.appendingPathComponent("moved.zip")
        try FileManager.default.moveItem(at: url, to: moved)
        try await session.followDeferredMove(to: moved)
        XCTAssertEqual(session.capabilities.mode, .inPlace)
        var count = await notifications(counter)
        XCTAssertEqual(count, 1)
        // 通知のない移動は、読む直前に file reference から見つける。
        let again = directory.url.appendingPathComponent("again.zip")
        try FileManager.default.moveItem(at: moved, to: again)
        _ = try await session.preparedPassword()
        XCTAssertEqual(session.sourceURL.lastPathComponent, "again.zip")
        count = await notifications(counter)
        XCTAssertEqual(count, 2)
        await session.close()
    }

    // MARK: - header の暗号化

    /// 凍結した 7z のどの header の形でも、session の判定は開いている reader の header と一致し、そのために書庫を開き直さない。
    func testHeaderEncryptionFactMatchesTheHeaderOfTheReader() async throws {
        for fixture in ["g_plain", "g_aes", "g_aesh", "z_default", "z_aes", "z_aesh", "z_aesonlyh"] {
            let directory = try ArchiveTestDirectory(), url = try SevenZipUpdateFixture.frozen(fixture, at: directory.url)
            func assertHeader(_ session: ArchiveSession, _ label: String) async throws {
                let password = await session.password, settings = await session.encryptionSettings()
                let reader = try SevenZipUpdateFixture.reader(url, password: password)
                XCTAssertEqual(settings.encryptsSevenZipHeaders, try XCTUnwrap(reader.sevenZipEditingSnapshot()).header.isEncrypted, label)
            }
            for password in fixture.contains("aes") ? ["secret"] : [nil, "secret"] {
                let probes = ArchiveTestCounter(), before = openCount()
                let session = try ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({ probes.increment() }) {
                    try ArchiveSession(url: url, password: password)
                }
                XCTAssertEqual(openCount() - before, 1, fixture)
                XCTAssertEqual(probes.value, 0, fixture)
                try await assertHeader(session, fixture)
                try await session.reloadAfterMutation()
                try await assertHeader(session, fixture + " reload")
                await session.close()
            }
            let session = try ArchiveSession(url: url, password: fixture.contains("aes") ? "secret" : nil)
            for headers in [true, false] {
                let probes = ArchiveTestCounter(), before = openCount()
                try await ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({ probes.increment() }) {
                    let result = try await session.updatePassword(session.hasEncryptedEntries ? .change : .set,
                        settings: .init(password: "key-\(headers)", encryptsSevenZipHeaders: headers), progress: Progress())
                    XCTAssertNil(result.reloadFailure)
                }
                // 公開前の検証だけで、公開後はその解析を引き継ぐ。
                XCTAssertEqual(openCount() - before, 1, "\(fixture) headers=\(headers)")
                XCTAssertEqual(probes.value, 0, "\(fixture) headers=\(headers)")
                try await assertHeader(session, "\(fixture) headers=\(headers)")
                _ = try await session.createFolder(in: "", progress: Progress())
                try await assertHeader(session, "\(fixture) headers=\(headers) folder")
            }
            await session.close()
        }
    }

    /// 分割セットは編集用の header を持たないので、パスワードなしで開き直して調べる。
    func testSplitSetsProbeTheirHeadersByReopening() async throws {
        for fixture in ["z_aes", "z_aesh", "z_aesonlyh"] {
            let directory = try ArchiveTestDirectory(), whole = try SevenZipUpdateFixture.frozen(fixture, at: directory.url)
            let encrypted = try XCTUnwrap(SevenZipUpdateFixture.reader(whole).sevenZipEditingSnapshot()).header.isEncrypted
            let gate = try SplitArchiveFixture.split(whole), probes = ArchiveTestCounter()
            XCTAssertNil(try SevenZipUpdateFixture.reader(gate).sevenZipEditingSnapshot())
            try await ArchiveSession.willProbeEncryptedHeadersForTesting.withValue({ probes.increment() }) {
                let session = try ArchiveSession(url: gate, password: "secret", splitEditing: .onSave)
                XCTAssertEqual(probes.value, 1, fixture)
                try await session.reloadAfterMutation()
                XCTAssertEqual(probes.value, 2, fixture)
                let settings = await session.encryptionSettings()
                XCTAssertEqual(settings.encryptsSevenZipHeaders, encrypted, fixture)
                await session.close()
            }
        }
    }

    // MARK: - 暗号化の事実

    /// 開く・読み直すだけでは一覧を調べず、最初に要るときに reader ごとに一度だけ調べる。暗号化した項目が無ければ調べない。
    func testEncryptionFactsAreComputedOncePerReaderOnFirstUse() async throws {
        for (format, password) in [(.zip, "secret"), (.sevenZip, "secret"), (.zip, nil)] as [(GyoshukuKit.ArchiveFormat, String?)] {
            let directory = try ArchiveTestDirectory(), label = "\(format) \(password ?? "plain")", walks = Mutex<[Int]>([])
            let url = try archive(directory.url, format: format, settings: .init(password: password, zipEncryption: .zipCrypto))
            try await ArchiveEncryptionFacts.willComputeForTesting.withValue({ count in walks.withLock { $0.append(count) } }) {
                let session = try ArchiveSession(url: url, password: password), count = await session.entries().count
                let once = password == nil ? [] : [count]
                XCTAssertEqual(session.hasEncryptedEntries, password != nil, label)
                XCTAssertEqual(walks.withLock { $0 }, [], label + " open")
                try await session.reloadAfterMutation()
                XCTAssertEqual(walks.withLock { $0 }, [], label + " reload")
                for _ in 0..<3 {
                    _ = try await session.deferredSnapshot()
                    _ = await session.encryptionSettings()
                    XCTAssertEqual(walks.withLock { $0 }, once, label + " reservation")
                }
                try await session.reloadAfterMutation()
                XCTAssertEqual(walks.withLock { $0 }, once, label + " second reload")
                _ = try await session.deferredSnapshot()
                XCTAssertEqual(walks.withLock { $0 }, once + once, label + " second reader")

                // 鍵の分かる保存の後の再読込は、検証した項目を引き継ぐために調べ、続く予約がその値を使う。
                walks.withLock { $0.removeAll() }
                var pending = ArchivePendingChanges()
                pending.createdFolders = [.init(id: UUID(), path: "new/")]
                let result = try await save(pending, session)
                XCTAssertNil(result.reloadFailure, label)
                _ = try await session.deferredSnapshot()
                XCTAssertEqual(walks.withLock { $0 }, once.map { $0 + 1 }, label + " save")

                await session.close()
                let closed = await session.encryptionSettings()
                XCTAssertEqual(closed, .init(), label + " close")
            }
        }
    }

    // MARK: - 保存前モードの ZIP の検証

    /// 中央ディレクトリと local header の照合は、準備・予約・保存を通して一世代に一度だけ行う。
    func testDeferredZIPIsValidatedOncePerGeneration() async throws {
        for prepares in [false, true] {
            for adopts in [false, true] {
                let directory = try ArchiveTestDirectory(), session = try ArchiveSession(url: archive(directory.url, format: .zip))
                let events = Mutex<[ArchiveReservationDiagnostics.Event]>([]), stages = Mutex<[ArchiveStageDiagnostics.Stage]>([])
                func validations() -> Int {
                    events.withLock { events in
                        defer { events.removeAll() }
                        return events.count { $0 == .updaterPreparation || $0 == .deferredUpdaterOpen }
                    }
                }
                try await ArchiveReservationDiagnostics.observer.withValue({ event, _ in events.withLock { $0.append(event) } }) {
                    try await ArchiveStageDiagnostics.observer.withValue({ event in
                        if case .began(_, let stage) = event { stages.withLock { $0.append(stage) } }
                    }) {
                        try await ArchiveSession.willAdoptReaderForTesting.withValue({ if !adopts { $0.verificationPassword = "mismatched" } }) {
                            for generation in 0..<3 as Range<UInt64> {
                                let label = "prepares=\(prepares) adopts=\(adopts) generation=\(generation)"
                                if prepares { await session.prepareDeferredEditing() }
                                for _ in 0..<3 { _ = try await session.deferredSnapshot() }
                                await session.prepareDeferredEditing()
                                try await session.validateDeferredPassword()
                                XCTAssertEqual(session.generation, generation, label)
                                var pending = ArchivePendingChanges()
                                pending.createdFolders = [.init(id: UUID(), path: "new-\(generation)/")]
                                let result = try await save(pending, session)
                                XCTAssertNil(result.reloadFailure, label)
                                // 検証済みの reader を引き継いだ世代は、公開前の検証が照合を兼ねる。
                                XCTAssertEqual(validations(), generation > 0 && adopts ? 0 : 1, label)
                            }
                        }
                    }
                }
                XCTAssertEqual(stages.withLock { $0.count { $0 == .updaterOpen } }, 3)
                await session.close()
            }
        }
    }

    // MARK: - 実行の方針

    /// 文書が直に開いた書庫も、先に開いた書庫を文書が引き取った後も、その文書の今の設定から方針を作る。
    @MainActor func testDocumentSessionsReadThePolicyFromTheirPreferences() async throws {
        let directory = try ArchiveTestDirectory(), url = try archive(directory.url, format: .zip)
        let defaults = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: defaults.defaults)
        let document = ArchiveDocument(undoStack: ArchiveUndoStack(), preferencesStore: store)
        try document.read(from: url, ofType: "public.zip-archive")
        closeDocumentAfterTest(document, controller: nil, retaining: (directory, defaults))
        let session = try XCTUnwrap(document.session)
        for (threads, power) in [(7, .alwaysUseAllCores), (0, .reduceInLowPowerMode)] as [(Int, ArchivePreferences.PowerPolicy)] {
            store.preferences.compressionThreads = threads
            store.preferences.powerPolicy = power
            try await waitUntil("設定の変更が文書へ届くこと") { document.preferencesSnapshot.value.withLock { $0 } == store.preferences }
            XCTAssertEqual(session.executionPolicy, .init(powerPolicy: power, explicitThreads: threads == 0 ? nil : threads,
                                                          dictionarySize: session.dictionarySizeLimit))
        }
        let preopened = try await ArchiveDocument.preopen(url, preferences: ArchivePreferences(compressionThreads: 2),
                                                          metadataStore: .shared, recoveryIndex: .shared)
        let opened = try XCTUnwrap(preopened.sessionForTesting)
        XCTAssertEqual(opened.executionPolicy.explicitThreads, 2)
        let adopting = ArchiveDocument(undoStack: ArchiveUndoStack(), preferencesStore: store)
        try ArchiveDocument.preopenedArchive.withValue(.success(preopened)) { try adopting.read(from: url, ofType: "public.zip-archive") }
        closeDocumentAfterTest(adopting, controller: nil, retaining: (directory, defaults))
        await preopened.close()
        XCTAssertTrue(adopting.session === opened)
        store.preferences.compressionThreads = 6
        XCTAssertEqual(opened.executionPolicy.explicitThreads, 6)
    }

    // MARK: - 性能計測

    /// 項目の多い書庫で、session を開く・読み直す・予約の入口を通る時間を測る。KAITOFINDER_PERFORMANCE_PROBES=1 で動く。
    /// - KAITOFINDER_PROBE_ENTRIES: 項目数（既定 100,000）
    /// - KAITOFINDER_PROBE_ITERATIONS: 繰り返す回数（既定 5）。先頭に暖機の 1 回（iteration 0）を足す
    ///
    /// 出力は PROBE-SESSION の行（版、書庫、操作、回、項目数、1 回あたりのミリ秒）。予約の入口は続けて 20 回通った平均。
    func testSessionCostsWhenEnabled() async throws {
        guard TestEnvironment.isEnabled(.performanceProbes) else { throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 to run this probe") }
        let count = Int(TestEnvironment.value(.probeEntries) ?? "100000") ?? 100_000
        let iterations = Int(ProcessInfo.processInfo.environment["KAITOFINDER_PROBE_ITERATIONS"] ?? "5") ?? 5
        func measure(_ archive: String, _ operation: String, _ iteration: Int, repeating: Int = 1, _ body: () async throws -> Void) async rethrows {
            let start = ContinuousClock.now
            for _ in 0..<repeating { try await body() }
            let elapsed = start.duration(to: .now).components
            let milliseconds = (Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15) / Double(repeating)
            print(["PROBE-SESSION", "1", archive, operation, String(iteration), String(count),
                   String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), milliseconds)].joined(separator: "\t"))
        }
        print("PROBE-SESSION-HEADER\tversion\tarchive\toperation\titeration\tentries\twall_ms")
        for (name, format, options, splits) in [
            ("7z_encrypted_headers", .sevenZip, .init(compressionMethod: .stored, password: "secret", encryptsSevenZipHeaders: true), false),
            ("7z_plain_headers", .sevenZip, .init(compressionMethod: .stored, password: "secret"), false),
            ("zip_zipcrypto", .zip, .init(compressionMethod: .stored, password: "secret", zipEncryption: .zipCrypto), false),
            ("zip_split", .zip, .init(compressionMethod: .stored), true), ("tar_split", .tar, .init(), true)
        ] as [(String, GyoshukuKit.ArchiveFormat, WriterOptions, Bool)] {
            let directory = try ArchiveTestDirectory(), whole = directory.url.appendingPathComponent("probe." + ArchiveCreationPlan.filenameExtension(for: format))
            let writer = try ArchiveWriter.create(url: whole, format: format, options: options)
            for index in 0..<count { try writer.add(data: Data([UInt8(truncatingIfNeeded: index)]), as: "d\(index / 1_000)/item-\(index).txt") }
            try writer.finish()
            let url = splits ? try SplitArchiveFixture.split(whole) : whole
            for iteration in 0...iterations {
                var opened: ArchiveSession?
                try await measure(name, "open", iteration) { opened = try ArchiveSession(url: url, password: options.password, splitEditing: splits ? .onSave : .refused) }
                let session = try XCTUnwrap(opened)
                try await measure(name, "first_reservation", iteration) { _ = try await session.deferredSnapshot() }
                try await measure(name, "reservation", iteration, repeating: 20) { _ = try await session.deferredSnapshot() }
                try await measure(name, "reload", iteration) { try await session.reloadAfterMutation() }
                await session.close()
            }
        }
    }
}

extension SplitArchiveFixture {
    /// `url` を `count` 巻の番号付きセットに置き換え、先頭の巻を返す。
    nonisolated static func split(_ url: URL, count: Int = 3) throws -> URL {
        let bytes = try Data(contentsOf: url), size = (bytes.count + count - 1) / count
        for (index, offset) in stride(from: 0, to: bytes.count, by: size).enumerated() {
            try bytes.subdata(in: offset..<min(offset + size, bytes.count))
                .write(to: url.appendingPathExtension(String(format: "%03d", index + 1)))
        }
        try FileManager.default.removeItem(at: url)
        return url.appendingPathExtension("001")
    }
}

// SplitEditing へまとめる前の引数。呼び出し側のテスト（KeyDerivationScopeTests・SubtreeIndexCacheTests・ArchiveFormatTraitsTests）が
// splitEditing: を使うようになったら消す。
extension ArchiveSession {
    init(url: URL, password: String? = nil, allowsSplitSave: Bool) throws {
        try self.init(url: url, password: password, splitEditing: allowsSplitSave ? .onSave : .refused)
    }
}

extension ArchiveCapabilities {
    nonisolated static func inspect(reader: ArchiveReader, url: URL, allowsSplitSave: Bool) -> Self {
        inspect(reader: reader, url: url, splitEditing: allowsSplitSave ? .onSave : .refused)
    }
}
