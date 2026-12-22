import AppKit
import Darwin
import GyoshukuKit
import KaitoKit
import XCTest
@testable import KaitoFinder

nonisolated final class ArchiveImportConflictTests: XCTestCase {
    func testFolderCountsIncludeVirtualParentsAndDeduplicateEquivalentPaths() {
        XCTAssertEqual(ArchiveConflictItem.descendantCount([], below: "root"), 0)
        XCTAssertEqual(ArchiveConflictItem.descendantCount(["root", "root/"], below: "root"), 0)
        let paths = ["root/a/one", "root/a/two", "root/a/one", "root/a", "root/b/empty/",
                     "root/cafe\u{0301}", "root/café", "root/\u{0301}mark/child"]
        XCTAssertEqual(ArchiveConflictItem.descendantCount(paths, below: "root"), 8)
        XCTAssertEqual(ArchiveConflictItem.descendantCount(paths, below: ""), 9)
        for depth in [1, 8, 64, 1024] {
            let parent = (["root"] + (0..<depth).map { "folder-\($0)" }).joined(separator: "/")
            let files = (0..<100).map { parent + "/file-\($0)" }
            XCTAssertEqual(ArchiveConflictItem.descendantCount(files + files, below: "root"), depth + 100)
        }
    }

    @MainActor func testReplacementRequiresMatchingUpdaterEntriesBeforeRemovingAnything() async throws {
        let fixture = try ScenarioFixture(), source = try fixture.file("original.txt")
        let before = try ScenarioFixture.digest(fixture.archive)
        let entries = try ArchiveReader.open(url: fixture.archive).entries
        let originalPlan = try await ArchiveImportPlan.resolving(urls: [source], folder: "", existing: entries,
            archive: fixture.archive, generation: 0, progress: Progress(), options: .init(), resolver: { _ in .init(choice: .replace) })
        for expected in [nil, []] as [[ArchiveEntry]?] {
            var plan = originalPlan
            plan.expectedEntries = expected
            XCTAssertThrowsError(try ArchiveImportTransaction.run(plan: plan, archive: fixture.archive, mode: .inPlace, progress: Progress())) {
                XCTAssertEqual($0 as? ArchiveEditError, .staleSelection)
            }
            XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before)
        }
    }

    @MainActor func testResolvingWithoutConflictsKeepsScannedByteCounts() async throws {
        let fixture = try ScenarioFixture(), sources = try importTree(fixture)
        for folder in ["", "target"] {
            let existing = folder.isEmpty ? [] : [archiveColumnEntry("target/", kind: .directory)]
            let built = try ArchiveImportPlan.build(urls: sources, folder: folder, existing: existing, progress: Progress())
            let resolved = try await resolvingWithoutConflicts(sources, folder: folder, existing: existing, archive: fixture.archive)
            XCTAssertTrue(built.failures.isEmpty && resolved.failures.isEmpty)
            XCTAssertEqual(resolved.items.map(\.path), built.items.map(\.path))
            XCTAssertEqual(resolved.items.map(\.url), built.items.map(\.url))
            XCTAssertEqual(resolved.items.map(\.isDirectory), built.items.map(\.isDirectory))
            XCTAssertEqual(built.items.map(\.byteCount), [1234, 0, 77, 0, 5, 0, 77, 0])
            XCTAssertEqual(resolved.items.map(\.byteCount), built.items.map(\.byteCount), folder)
        }
    }

    @MainActor func testResolvingStampsDescribeEverySourceAndDirectPlansCarryNone() async throws {
        let fixture = try ScenarioFixture(), sources = try importTree(fixture)
        let resolved = try await resolvingWithoutConflicts(sources, folder: "", existing: [], archive: fixture.archive)
        XCTAssertEqual(resolved.sourceStamps, try resolved.items.map { try ArchiveImportSourceStamp($0.url) })
        XCTAssertEqual(resolved.sourceStamps.map(\.kind), [.file, .directory, .file, .directory, .file, .file, .file, .symlink])
        XCTAssertNotNil(resolved.sourceStamps[2].hardLinkIdentity)
        XCTAssertEqual(resolved.sourceStamps[6].hardLinkIdentity, resolved.sourceStamps[2].hardLinkIdentity)
        for stamp in resolved.sourceStamps { XCTAssertNoThrow(try stamp.verify()) }
        // 確認を挟まない追加は、計画時点の状態との照合をしない。
        let built = try ArchiveImportPlan.build(urls: sources, folder: "", existing: [], progress: Progress())
        XCTAssertTrue(built.sourceStamps.isEmpty)
    }

    func testFolderScanKeepsNameOrderAndExclusions() throws {
        let fixture = try ScenarioFixture(), root = try fixture.folder("in")
        let leaves = ["b", "a10", "a2", "A3", "é", "e\u{301}x", "Ω", "日本語", "_", "a b", "z.txt", ".hidden", ".DS_Store",
                      WorkAreaName.add + "leftover"]
        for parent in ["", "folder/", "folder/.secret/", "zz/"] {
            for leaf in leaves { _ = try fixture.file("in/" + parent + leaf) }
        }
        // 名前を一度だけ取り出す前の列挙と同じ順・同じ除外になること。
        func reference(_ options: ArchiveImportPlan.Options) throws -> [String] {
            var result: [String] = [], pending = [(root, "in")]
            while let (source, path) = pending.popLast() {
                result.append(path)
                guard try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
                let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                    .filter { !options.excludes($0) }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                pending.append(contentsOf: children.reversed().map { ($0, path + "/" + $0.lastPathComponent) })
            }
            return result.map(\.precomposedStringWithCanonicalMapping)
        }
        for flags in 0..<8 {
            let options = ArchiveImportPlan.Options(excludesDSStore: flags & 1 != 0, excludesHiddenFiles: flags & 2 != 0,
                                                    excludesStagingFiles: flags & 4 != 0)
            let plan = try ArchiveImportPlan.build(urls: [root], folder: "", existing: [], progress: Progress(), options: options)
            XCTAssertTrue(plan.failures.isEmpty)
            XCTAssertEqual(plan.items.map(\.path), try reference(options))
        }
    }

    func testCreationRefusesDestinationsReachingSourcesThroughSymlinks() throws {
        let fixture = try ScenarioFixture(), source = try fixture.folder("in")
        let original = try fixture.file("in/deep/existing.zip", bytes: Data("irreplaceable source".utf8))
        let alias = fixture.root.appendingPathComponent("alias"), link = fixture.root.appendingPathComponent("link.zip")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: original.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        for sources in [[source], [original]] {
            for destination in [original, alias.appendingPathComponent("existing.zip"), link] {
                XCTAssertThrowsError(try ArchiveCreationTransaction.run(
                    plan: .init(sources: sources, destination: destination, format: .zip), progress: Progress())) {
                    guard case ExtractionFailure.refused(let reason) = $0 else { return XCTFail("Unexpected error: \($0)") }
                    XCTAssertEqual(reason, String(localized: "作成元の項目とは別の保存先を選んでください。",
                                                  bundle: Bundle(for: ArchiveDocument.self)))
                }
                XCTAssertEqual(try Data(contentsOf: original), Data("irreplaceable source".utf8))
            }
        }
        // 作成元と無関係な既存ファイルは、これまでどおり置き換える。
        let unrelated = try fixture.file("unrelated.zip")
        _ = try ArchiveCreationTransaction.run(plan: .init(sources: [source], destination: unrelated, format: .zip), progress: Progress())
        XCTAssertEqual(try ScenarioFixture.contents(unrelated), ["in/deep/existing.zip": Data("irreplaceable source".utf8)])
    }

    /// 通常ファイル・空のファイル・フォルダ・hard link・symlink を含む追加元。計画の順は
    /// single.bin, tree, tree/b.txt, tree/deep, tree/deep/a.txt, tree/empty.txt, tree/hard.txt, tree/link。
    private func importTree(_ fixture: ScenarioFixture) throws -> [URL] {
        let single = try fixture.file("in/single.bin", bytes: Data(count: 1234)), tree = try fixture.folder("in/tree")
        let linked = try fixture.file("in/tree/b.txt", bytes: Data(count: 77))
        _ = try fixture.file("in/tree/empty.txt", bytes: Data())
        _ = try fixture.file("in/tree/deep/a.txt", bytes: Data(count: 5))
        try FileManager.default.linkItem(at: linked, to: tree.appendingPathComponent("hard.txt"))
        try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("link").path, withDestinationPath: "b.txt")
        return [single, tree]
    }

    @MainActor private func resolvingWithoutConflicts(_ urls: [URL], folder: String, existing: [ArchiveEntry],
                                                      archive: URL) async throws -> ArchiveImportPlan {
        try await ArchiveImportPlan.resolving(urls: urls, folder: folder, existing: existing, archive: archive, generation: 0,
            progress: Progress(), options: .init(), resolver: { conflict in
                XCTFail("衝突のない追加で確認を求めた: \(conflict.path)")
                return .init(choice: .skip)
            })
    }

    @MainActor func testEncryptedZIPAndSevenZipKeepProtectionAfterReplacingEveryFile() async throws {
        let fixture = try ScenarioFixture(), old = try fixture.file("old/report.txt")
        let incoming = try fixture.file("new/report.txt", bytes: Data("replacement".utf8))
        for format in [GyoshukuKit.ArchiveFormat.zip, .sevenZip] {
            let archive = fixture.root.appendingPathComponent("protected." + ArchiveCreationPlan.filenameExtension(for: format))
            let encryption = ArchiveEncryptionSettings(password: "test-key", encryptsSevenZipHeaders: format == .sevenZip)
            _ = try ArchiveCreationTransaction.run(plan: .init(sources: [old], destination: archive, format: format,
                options: encryption.applying(to: WriterOptions(), format: format)), progress: Progress())
            let session = try ArchiveSession(url: archive, password: "test-key")
            _ = try await session.append(urls: [incoming], to: "", progress: Progress(), resolveConflict: { _ in .init(choice: .replace) })
            let reader = try ArchiveReader.open(url: archive, options: .init(password: "test-key"))
            let entry = try XCTUnwrap(reader.entries.first)
            XCTAssertEqual(reader.entries.count, 1)
            XCTAssertTrue(entry.isEncrypted)
            var bytes = Data()
            try ExtractionService.consume(reader.stream(entry), checkCancellation: {}) { bytes.append(contentsOf: $0) }
            XCTAssertEqual(bytes, Data("replacement".utf8))
            let settings = await session.encryptionSettings()
            XCTAssertEqual(settings.password, encryption.password)
            XCTAssertEqual(settings.zipEncryption, encryption.zipEncryption)
            XCTAssertEqual(settings.encryptsSevenZipHeaders, encryption.encryptsSevenZipHeaders)
        }
    }

    @MainActor func testReplacementResolvesLeadingDotAndCanonicalEquivalentArchiveNames() async throws {
        let fixture = try ScenarioFixture(script: "with zipfile.ZipFile(p, 'w') as z:\n z.writestr('./cafe\\u0301.txt', b'old'); z.writestr('./keep', b'keep')")
        let source = try fixture.file("café.txt"), session = try ArchiveSession(url: fixture.archive)
        _ = try await session.append(urls: [source], to: "", progress: Progress(), resolveConflict: { conflict in
            XCTAssertEqual(conflict.path, "café.txt")
            XCTAssertEqual(conflict.existing.size, 3)
            return .init(choice: .replace)
        })
        XCTAssertEqual(try ScenarioFixture.contents(fixture.archive), ["café.txt": Data("added".utf8), "./keep": Data("keep".utf8)])
    }

    @MainActor func testReplaceAcrossEveryWritableFormatComparesMetadataAndPreservesOtherFiles() async throws {
        let fixture = try ScenarioFixture()
        let old = try fixture.file("old/report.txt", bytes: Data("old".utf8))
        let incoming = try fixture.file("new/report.txt", bytes: Data("new contents".utf8))
        let keep = try fixture.file("keep.txt", bytes: Data("keep".utf8))
        // Apple Archive は作成だけに対応し、作成後の書庫は読み取り専用になる。
        for format in ArchivePreferences.formats where format != .appleArchive {
            let archive = fixture.root.appendingPathComponent("replace." + ArchiveCreationPlan.filenameExtension(for: format))
            _ = try ArchiveCreationTransaction.run(plan: .init(sources: [old, keep], destination: archive, format: format), progress: Progress())
            let session = try ArchiveSession(url: archive), before = try ScenarioFixture.digest(archive)
            var conflicts = 0
            let result = try await session.append(urls: [incoming], to: "", progress: Progress(), resolveConflict: { conflict in
                conflicts += 1
                XCTAssertEqual(conflict.path, "report.txt")
                XCTAssertEqual(conflict.existing.size, 3)
                XCTAssertEqual(conflict.incoming.size, 12)
                XCTAssertNotNil(conflict.incoming.modificationDate)
                XCTAssertEqual(try ScenarioFixture.digest(archive), before, "確認時点では原本を書き換えない")
                return .init(choice: .replace)
            })
            XCTAssertEqual(conflicts, 1)
            XCTAssertTrue(result.failures.isEmpty)
            XCTAssertNil(result.reloadFailure)
            XCTAssertEqual(result.addedPaths, ["report.txt"])
            XCTAssertEqual(try ScenarioFixture.contents(archive), ["report.txt": Data("new contents".utf8), "keep.txt": Data("keep".utf8)])
            XCTAssertEqual(session.generation, 1)
            XCTAssertEqual(try ArchiveReader.open(url: archive).entries.filter { $0.name == "report.txt" }.count, 1)
        }
    }

    @MainActor func testThousandConflictsMixSkipAndReplaceAllAsOneUndoableOperation() async throws {
        let fixture = try ScenarioFixture(script: """
        with zipfile.ZipFile(p, 'w') as z:
            for i in range(1000): z.writestr(f'target/item-{i:04}.txt', b'old')
            z.writestr('keep.txt', b'keep')
        """)
        var sources: [URL] = []
        for index in 0..<1000 { sources.append(try fixture.file(String(format: "in/item-%04d.txt", index), bytes: Data("new \(index)".utf8))) }
        sources.append(try fixture.file("in/extra.txt"))
        let (document, _) = try await scenarioDocument(fixture), before = try ScenarioFixture.digest(fixture.archive)
        var asked: [String] = []
        let result = try await document.append(urls: sources, to: "target", progress: Progress(), resolveConflict: { conflict in
            asked.append(conflict.path)
            return asked.count == 1 ? .init(choice: .skip) : .init(choice: .replace, applyToRemaining: true)
        })
        XCTAssertEqual(asked, ["target/item-0000.txt", "target/item-0001.txt"])
        XCTAssertEqual(result.addedPaths.count, 1000)
        let contents = try ScenarioFixture.contents(fixture.archive)
        XCTAssertEqual(contents["target/item-0000.txt"], Data("old".utf8))
        for index in 1..<1000 { XCTAssertEqual(contents[String(format: "target/item-%04d.txt", index)], Data("new \(index)".utf8)) }
        XCTAssertEqual(contents["target/extra.txt"], Data("added".utf8))
        XCTAssertEqual(contents["keep.txt"], Data("keep".utf8))
        XCTAssertEqual(document.generation, 1)
        document.undo(nil)
        await document.undoTask?.value
        XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before)
        XCTAssertFalse(document.undoManager?.canUndo == true)
        document.redo(nil)
        await document.undoTask?.value
        XCTAssertEqual(try ScenarioFixture.contents(fixture.archive), contents)
        try fixture.directory.run(ExternalTool.unzip, ["-tqq", fixture.archive.path])
    }

    @MainActor func testCancelAfterAcceptingOneReplacementLeavesWholeBatchAndUndoUntouched() async throws {
        let fixture = try ScenarioFixture(script: "with zipfile.ZipFile(p, 'w') as z:\n z.writestr('a', b'a'); z.writestr('b', b'b')")
        let sources = try [fixture.file("in/a"), fixture.file("in/b"), fixture.file("in/new")]
        let (document, _) = try await scenarioDocument(fixture), before = try ScenarioFixture.digest(fixture.archive)
        do {
            _ = try await document.append(urls: sources, to: "", progress: Progress(), resolveConflict: { conflict in
                if conflict.path == "b" { throw CancellationError() }
                return .init(choice: .replace)
            })
            XCTFail("キャンセルが無視された")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before)
        XCTAssertEqual(document.generation, 0)
        XCTAssertFalse(document.undoManager?.canUndo == true)
    }

    @MainActor func testSkippingEveryConflictDoesNotRewriteOrCreateUndo() async throws {
        let fixture = try ScenarioFixture(), source = try fixture.file("original.txt")
        let (document, _) = try await scenarioDocument(fixture), before = try ScenarioFixture.digest(fixture.archive)
        let result = try await document.append(urls: [source, source], to: "", progress: Progress(), resolveConflict: { _ in
            .init(choice: .skip, applyToRemaining: true)
        })
        XCTAssertTrue(result.addedPaths.isEmpty && result.failures.isEmpty)
        XCTAssertEqual(document.generation, 0)
        XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before)
        XCTAssertFalse(document.undoManager?.canUndo == true)
    }

    @MainActor func testSameBatchUnicodeEquivalentNamesCompareBothSourcesAndKeepOneRecord() async throws {
        let fixture = try ScenarioFixture(), first = try fixture.file("one/café.txt", bytes: Data("one".utf8))
        let second = try fixture.file("two/cafe\u{301}.txt", bytes: Data("second".utf8))
        let session = try ArchiveSession(url: fixture.archive)
        var asked = false
        let result = try await session.append(urls: [first, second], to: "", progress: Progress(), resolveConflict: { conflict in
            asked = true
            XCTAssertEqual(conflict.existing.size, 3)
            XCTAssertEqual(conflict.incoming.size, 6)
            guard case .file(let prior) = conflict.existing.source else { XCTFail("追加操作の入力同士を比較していない"); return .init(choice: .skip) }
            XCTAssertEqual(prior, first)
            return .init(choice: .replace)
        })
        XCTAssertTrue(asked)
        XCTAssertEqual(result.addedPaths, ["café.txt"])
        XCTAssertEqual(try ScenarioFixture.contents(fixture.archive)["café.txt"], Data("second".utf8))
        XCTAssertEqual(try ArchiveReader.open(url: fixture.archive).entries.count, 2)
    }

    @MainActor func testFolderAndTypeConflictsRequireTheirOwnDecisionAndReplaceEntireVirtualSubtree() async throws {
        let fixture = try ScenarioFixture(script: """
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('a.txt', b'old')
            z.writestr('tree/old/deep.txt', b'deep')
            z.writestr('treeish/keep.txt', b'keep')
            z.writestr('folder', b'file')
        """)
        let sources = try [fixture.file("in/a.txt"), fixture.file("in/tree", bytes: Data("tree as file".utf8)), fixture.folder("in/folder")]
        _ = try fixture.file("in/folder/child.txt")
        _ = try fixture.folder("in/folder/empty")
        let session = try ArchiveSession(url: fixture.archive)
        var asked: [String] = []
        _ = try await session.append(urls: sources, to: "", progress: Progress(), resolveConflict: { conflict in
            asked.append(conflict.path)
            XCTAssertEqual(conflict.allowsBatchChoice, conflict.path == "a.txt")
            return .init(choice: .replace, applyToRemaining: true)
        })
        XCTAssertEqual(asked, ["a.txt", "tree", "folder"])
        let contents = try ScenarioFixture.contents(fixture.archive)
        XCTAssertNil(contents["tree/old/deep.txt"])
        XCTAssertEqual(contents["tree"], Data("tree as file".utf8))
        XCTAssertEqual(contents["treeish/keep.txt"], Data("keep".utf8))
        XCTAssertEqual(contents["folder/child.txt"], Data("added".utf8))
        XCTAssertTrue(try ArchiveReader.open(url: fixture.archive).entries.contains { $0.name == "folder/empty/" })
    }

    @MainActor func testChangedSourceDuringConfirmationOrCompressionRefusesReplacement() async throws {
        for changeDuringConfirmation in [true, false] {
            let fixture = try ScenarioFixture(), source = try fixture.file("in/original.txt")
            let session = try ArchiveSession(url: fixture.archive), before = try ScenarioFixture.digest(fixture.archive)
            do {
                _ = try await session.append(urls: [source], to: "", progress: Progress(), resolveConflict: { _ in
                    if changeDuringConfirmation { try Data("changed before write".utf8).write(to: source) }
                    return .init(choice: .replace)
                }, didProcess: { _ in
                    if !changeDuringConfirmation { try Data("changed during write".utf8).write(to: source) }
                })
                XCTFail("確認した入力を変更したのに公開された")
            } catch {
                guard case ExtractionFailure.refused(let message) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(message, String(localized: "確認中に追加元が変更されました。もう一度追加してください: \(source.lastPathComponent)。",
                                               bundle: Bundle(for: ArchiveDocument.self)))
            }
            XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before)
            XCTAssertEqual(session.generation, 0)
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).contains { $0.hasPrefix(".KaitoFinder-add-") })
        }
    }

    @MainActor func testArchiveMutationWhileAwaitingDecisionCannotReuseOldConsent() async throws {
        let fixture = try ScenarioFixture(), source = try fixture.file("original.txt"), extra = try fixture.file("extra.txt")
        let session = try ArchiveSession(url: fixture.archive)
        do {
            _ = try await session.append(urls: [source], to: "", progress: Progress(), resolveConflict: { _ in
                _ = try await session.append(urls: [extra], to: "", progress: Progress())
                return .init(choice: .replace)
            })
            XCTFail("別の世代への同意を流用した")
        } catch { XCTAssertEqual(error as? ArchiveEditError, .staleSelection) }
        XCTAssertEqual(try ScenarioFixture.contents(fixture.archive), ["original.txt": Data("original".utf8), "extra.txt": Data("added".utf8)])
        XCTAssertEqual(session.generation, 1)
    }

    @MainActor func testCancellationBeforePublicationRestoresOriginalAfterStagedReplacement() async throws {
        let fixture = try ScenarioFixture(), source = try fixture.file("original.txt"), progress = Progress()
        let (document, _) = try await scenarioDocument(fixture), before = try ScenarioFixture.digest(fixture.archive)
        do {
            _ = try await document.append(urls: [source], to: "", progress: progress,
                resolveConflict: { _ in .init(choice: .replace) }, willPublish: { progress.cancel() })
            XCTFail("公開前のキャンセルが無視された")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before)
        XCTAssertEqual(document.generation, 0)
        XCTAssertFalse(document.undoManager?.canUndo == true)
    }

    @MainActor func testDeferredMoveRefusesOwnDirectoryAndSubtree() async throws {
        let fixture = try ScenarioFixture(), entries = [archiveColumnEntry("dir/sub/child.txt", index: 0)]
        let state = try await ArchiveReservationState.build(base: entries, generation: 0, changes: .init(),
            validation: .init(base: entries, format: .tar), staging: nil)
        let dirSelection = ArchiveEditSelection(try XCTUnwrap(state.tree.nodes(at: "dir").first))
        var conflicts = 0
        for folder in ["dir", "dir/sub"] {
            do {
                _ = try await ArchiveReservationComputation.move([dirSelection], folder: folder, state: state,
                    changes: .init(), base: entries, archive: fixture.archive, generation: 0, progress: Progress(), resolver: { _ in
                        conflicts += 1
                        return .init(choice: .replace)
                    })
                XCTFail("自分自身や子孫への移動を受け入れました")
            } catch { XCTAssertEqual(error as? ArchiveEditError, .destinationInsideSource("dir")) }
        }
        XCTAssertEqual(conflicts, 0)
    }

    @MainActor func testDeferredMoveSkipsSameLocationButRejectsStaleSelection() async throws {
        let fixture = try ScenarioFixture(), entries = [archiveColumnEntry("dir/file.txt", index: 0)]
        let state = try await ArchiveReservationState.build(base: entries, generation: 0, changes: .init(),
            validation: .init(base: entries, format: .tar), staging: nil)
        let selection = ArchiveEditSelection(try XCTUnwrap(state.tree.nodes(at: "dir/file.txt").first))
        var conflicts = 0
        let (changes, result) = try await ArchiveReservationComputation.move([selection], folder: "dir", state: state,
            changes: .init(), base: entries, archive: fixture.archive, generation: 0, progress: Progress(), resolver: { _ in
                conflicts += 1
                return .init(choice: .replace)
            })
        XCTAssertEqual(changes, ArchivePendingChanges())
        XCTAssertTrue(result.removedPaths.isEmpty)
        XCTAssertTrue(result.renamedPaths.isEmpty)
        XCTAssertFalse(result.published)
        XCTAssertNil(result.reloadFailure)
        let stale = ArchiveEditSelection(path: selection.path, isDirectory: selection.isDirectory,
            entries: selection.entries.map { $0.pendingCopy(name: "dir/stale.txt") })
        do {
            _ = try await ArchiveReservationComputation.move([stale], folder: "dir", state: state,
                changes: .init(), base: entries, archive: fixture.archive, generation: 0, progress: Progress(), resolver: { _ in
                    conflicts += 1
                    return .init(choice: .replace)
                })
            XCTFail("同じ場所への移動で古い選択を受け入れました")
        } catch { XCTAssertEqual(error as? ArchiveEditError, .staleSelection) }
        XCTAssertEqual(conflicts, 0)
    }

    @MainActor func testDeferredDotPrefixConflictUsesNormalizedGroupForImportAndMove() async throws {
        let fixture = try ScenarioFixture(), date = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = [
            archiveColumnEntry("./cafe\u{301}.txt", index: 0, size: 5, date: date),
            archiveColumnEntry("./folder/", index: 1, kind: .directory, date: date),
            archiveColumnEntry("./folder/child.txt", index: 2),
            archiveColumnEntry("./source/café.txt", index: 3)
        ]
        let state = try await ArchiveReservationState.build(base: entries, generation: 0, changes: .init(),
            validation: .init(base: entries, format: .tar), staging: nil)
        let incoming = try fixture.file("café.txt"), folder = try fixture.folder("folder")
        _ = try fixture.file("folder/new.txt")
        var names: [String] = []
        let plan = try await ArchiveReservationComputation.importPlan(urls: [incoming, folder], folder: "", state: state,
            archive: fixture.archive, progress: Progress(), options: .init(), resolver: { conflict in
                names.append(conflict.existing.name)
                XCTAssertEqual(conflict.existing.modificationDate, date)
                XCTAssertEqual(conflict.existing.entryCount, 1)
                if conflict.path == "café.txt" {
                    XCTAssertEqual(conflict.existing.kind, .file)
                    XCTAssertEqual(conflict.existing.size, 5)
                    XCTAssertTrue(conflict.allowsBatchChoice)
                } else { XCTAssertEqual(conflict.existing.kind, .directory) }
                return .init(choice: .skip)
            })
        XCTAssertEqual(Set(names), ["café.txt", "folder"])
        XCTAssertTrue(plan.items.isEmpty)
        let source = try XCTUnwrap(state.tree.nodes(at: "source/café.txt").first)
        var movedConflict = false
        _ = try await ArchiveReservationComputation.move([ArchiveEditSelection(source)], folder: "", state: state,
            changes: .init(), base: entries, archive: fixture.archive, generation: 0, progress: Progress(), resolver: { conflict in
                movedConflict = true
                XCTAssertEqual(conflict.existing.name, "café.txt")
                XCTAssertEqual(conflict.existing.kind, .file)
                XCTAssertEqual(conflict.existing.modificationDate, date)
                XCTAssertTrue(conflict.allowsBatchChoice)
                return .init(choice: .skip)
            })
        XCTAssertTrue(movedConflict)
    }
}
