import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

#if DEBUG
/// フォルダの選択を解決する索引を session と promise の queue が使い回しても、選ばれる項目・順序・失敗が
/// 毎回作り直す解決と変わらないことを確かめる。
nonisolated final class SubtreeIndexCacheTests: XCTestCase {
    /// 不正な子パス（..）、途中の .、バックスラッシュ、ドライブ名、フォルダと同名のファイル、実体のあるフォルダと
    /// 仮想フォルダを混ぜた名前。ZIP（portable）と tar（posix）では分け方が違う。
    private static let names = [
        "folder/a.txt", "other/c.txt", "folder/deep/b.txt", "folder/../evil.txt", "folder\\win.txt",
        "./dot/x.txt", "dot/./y.txt", "C:drive/z.txt", "dir/", "dir/child.txt", "same", "same/child.txt",
        "folder/deep/", "folder//twice.txt", "/folder/absolute.txt", "top.txt"
    ]
    private static let folders = ["folder", "folder/", "folder/deep", "dot", "./dot", "drive", "C:drive", "dir", "dir/", "same",
                                  "other", "folder/..", "missing", "", "top.txt"]

    private func fixture(_ suffix: String) throws -> ScenarioFixture {
        try ScenarioFixture(script: """
            names = sys.argv[2:]
            if p.endswith('.tar'):
                with tarfile.open(p, 'w', format=tarfile.USTAR_FORMAT) as a:
                    for name in names:
                        item = tarfile.TarInfo(name)
                        if name.endswith('/'):
                            item.type = tarfile.DIRTYPE; a.addfile(item)
                        else:
                            item.size = len(name); a.addfile(item, io.BytesIO(name.encode()))
            else:
                with zipfile.ZipFile(p, 'w') as a:
                    for name in names: a.writestr(name, b'' if name.endswith('/') else name.encode())
            """, suffix: suffix, arguments: Self.names)
    }

    private func payload(_ path: String, session: ArchiveSession, index: Int? = nil, directory: Bool = true) -> ArchiveEntryPayload {
        .init(archiveURL: session.sourceURL, generation: session.generation, entryIndex: index, path: path, isDirectory: directory)
    }

    /// 索引を使わない参照実装。フォルダごとに全件の名前を分け直す。該当がなければ nil。
    private func reference(_ path: String, in entries: [ArchiveEntry], syntax: ExtractionPath.NameSyntax) -> [Int]? {
        func components(_ name: String, fallback: [String]) -> [String] {
            (try? ExtractionPath.components(name, syntax: syntax)) ?? Array(fallback.drop(while: { $0 == "." }))
        }
        let folder = components(path, fallback: ArchivePath.components(path))
        guard !folder.isEmpty else { return nil }
        let matches = entries.filter { entry in
            let parts = components(entry.name, fallback: entry.pathComponents)
            return parts.dropLast(entry.kind == .directory ? 0 : 1).starts(with: folder)
        }
        return matches.isEmpty ? nil : matches.map(\.index)
    }

    private func outcome(_ body: () async throws -> [Int]) async -> (indices: [Int]?, refusal: String?) {
        do { return (try await body(), nil) }
        catch { return (nil, String(describing: error)) }
    }

    private func resolve(_ payloads: [ArchiveEntryPayload], in session: ArchiveSession) async throws -> [Int] {
        try await session.resolveForPromiseExtraction(payloads, reusing: nil).selection.entries.map(\.index)
    }

    /// session の解決が、参照実装と、索引を渡さない解決の両方に一致することを、二巡して確かめる。
    private func assertMatchesUncached(_ session: ArchiveSession, folders: [String] = SubtreeIndexCacheTests.folders,
                                       file: StaticString = #filePath, line: UInt = #line) async throws {
        let entries = await session.entries(), syntax = ExtractionPath.NameSyntax(session.format)
        for round in 0..<2 {
            for path in folders {
                let payload = payload(path, session: session), label = "\(path) round \(round) generation \(session.generation)"
                let uncached = await outcome {
                    try payload.resolve(in: entries, generation: session.generation, syntax: syntax).map(\.index)
                }
                let resolved = await outcome { try await resolve([payload], in: session) }
                XCTAssertEqual(resolved.indices, reference(path, in: entries, syntax: syntax), label, file: file, line: line)
                XCTAssertEqual(resolved.indices, uncached.indices, label, file: file, line: line)
                XCTAssertEqual(resolved.refusal, uncached.refusal, label, file: file, line: line)
            }
        }
        // 一つの要求に重なるフォルダを渡しても、和集合を書庫順で返す。
        let found = folders.filter { reference($0, in: entries, syntax: syntax) != nil }
        let expected = Set(found.flatMap { reference($0, in: entries, syntax: syntax) ?? [] }).sorted()
        let all = try await resolve(found.map { payload($0, session: session) }, in: session)
        XCTAssertEqual(all, expected, file: file, line: line)
    }

    func testFolderResolutionMatchesUncachedResolutionIncludingInvalidChildPaths() async throws {
        for suffix in ["zip", "tar"] {
            let fixture = try fixture(suffix), session = try ArchiveSession(url: fixture.archive)
            let entries = await session.entries()
            XCTAssertEqual(entries.count, Self.names.count)
            let selected = try await resolve([payload("folder", session: session)], in: session)
            // 展開できない子も黙って落とさず、選択に含める。
            XCTAssertTrue(selected.contains(3), "\(suffix): folder/../evil.txt must stay selected")
            XCTAssertEqual(selected.contains(4), suffix == "zip", "Only portable names split at a backslash")
            try await assertMatchesUncached(session)
            await session.close()
        }
    }

    func testFolderResolutionFollowsEditsReloadsAndClose() async throws {
        for adopts in [true, false] {
            let fixture = try ScenarioFixture.withEntries(["folder/a.txt", "folder/deep/b.txt", "other/c.txt", "top.txt"])
            let session = try ArchiveSession(url: fixture.archive)
            let folders = ["folder", "folder/deep", "other", "renamed", "new"]
            let stale = payload("folder", session: session)
            try await assertMatchesUncached(session, folders: folders)
            let added = try fixture.file("added.txt"), events = Mutex<[ArchiveReaderAdoption]>([])
            try await ArchiveSession.readerAdoptionObserverForTesting.withValue({ event in events.withLock { $0.append(event) } }) {
                try await ArchiveSession.willAdoptReaderForTesting.withValue({ output in
                    if !adopts { output.verificationPassword = "mismatched" }
                }) {
                    let appended = try await session.append(urls: [added], to: "folder", progress: Progress())
                    XCTAssertNil(appended.reloadFailure)
                    try await assertMatchesUncached(session, folders: folders)
                    // 前の世代のフォルダは、今の一覧から解決し直す。
                    let refreshed = try await resolve([stale], in: session)
                    XCTAssertEqual(refreshed, [0, 1, 4])
                    let entries = await session.entries()
                    let renamed = try await session.edit(renaming: [.init(selection: .init(path: "folder", isDirectory: true,
                        entries: entries.filter { $0.name.hasPrefix("folder/") }), name: "renamed")], progress: Progress())
                    XCTAssertNil(renamed.reloadFailure)
                }
            }
            XCTAssertEqual(events.withLock { $0 }, Array(repeating: adopts ? .adopted : .fallback(.password), count: 2))
            try await assertMatchesUncached(session, folders: folders)
            let gone = await outcome { try await resolve([stale], in: session) }
            XCTAssertNil(gone.indices)
            await session.close()
            do {
                _ = try await resolve([payload("renamed", session: session)], in: session)
                XCTFail("A closed session must not resolve")
            } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        }
    }

    func testFolderResolutionFollowsReaderReplacementByPasswordAndSplitMove() async throws {
        let directory = try ArchiveTestDirectory(), encrypted = directory.url.appendingPathComponent("encrypted.7z")
        let writer = try ArchiveWriter.create(url: encrypted, format: .sevenZip, options: .init(password: "secret"))
        for name in ["folder/a.txt", "other/b.txt", "folder/deep/c.txt"] { try writer.add(data: Data(name.utf8), as: name) }
        try writer.finish()
        let locked = try ArchiveSession(url: encrypted), prompts = PasswordPrompts.counting(returning: "secret")
        locked.setPasswordPrompt(prompts.prompt)
        let selected = try await resolve([payload("folder", session: locked)], in: locked)
        XCTAssertEqual(selected, [0, 2])
        try await assertMatchesUncached(locked, folders: ["folder", "folder/deep", "other", "missing"])
        XCTAssertEqual(prompts.count, 1)
        await locked.close()

        let fixture = try ScenarioFixture.withEntries(["folder/a.txt", "other/b.txt", "folder/c.txt"])
        let parent = try fixture.folder("parts"), bytes = try Data(contentsOf: fixture.archive)
        for (index, offset) in stride(from: 0, to: bytes.count, by: 200).enumerated() {
            try bytes.subdata(in: offset..<min(offset + 200, bytes.count))
                .write(to: parent.appendingPathComponent(String(format: "split.zip.%03d", index + 1)))
        }
        let split = try ArchiveSession(url: parent.appendingPathComponent("split.zip.001"), splitEditing: .onSave)
        XCTAssertNotNil(split.volumeLayout)
        try await assertMatchesUncached(split, folders: ["folder", "other", "missing"])
        let destination = fixture.root.appendingPathComponent("moved-parts", isDirectory: true)
        try FileManager.default.moveItem(at: parent, to: destination)
        let moved = try await split.followDeferredMove(to: destination.appendingPathComponent("split.zip.001"))
        XCTAssertTrue(moved)
        try await assertMatchesUncached(split, folders: ["folder", "other", "missing"])
        await split.close()
    }

    func testPendingModeKeepsItsOwnResolution() async throws {
        let fixture = try fixture("zip"), session = try ArchiveSession(url: fixture.archive)
        let entries = await session.entries()
        let snapshot = try ArchivePendingReadSnapshot(base: entries, generation: 0, changes: .init(), staging: nil, nameSyntax: .portable)
        session.setPendingReadSnapshot(snapshot)
        let anchor = entries[0]
        let pending = ArchiveEntryPayload(archiveURL: fixture.archive, generation: 0, entryIndex: nil, path: "folder", isDirectory: true,
            revision: snapshot.revision, origin: snapshot.origin(for: anchor), sessionID: session.id)
        let resolved = try await session.resolvePendingForExtraction([pending]).selection.entries.map(\.index)
        XCTAssertEqual(resolved, reference("folder", in: entries, syntax: .portable))
        let refused = await outcome { try await resolve([payload("folder", session: session)], in: session) }
        XCTAssertEqual(refused.refusal, String(describing: ArchiveEntryPayload.staleSelection))
        await session.close()
    }

    /// 仮想フォルダの payload の origin は、部分木で index が最小の entry を指す。
    @MainActor func testVirtualFolderOriginIsItsLowestIndexedDescendant() async throws {
        let names = ["top.txt", "v/deep/late/z.txt", "w/b/2.txt", "v/a.txt", "w/a/1.txt", "v/deep/", "w/0.txt", "v/deep/early.txt", "real/", "real/x.txt"]
        let entries = names.enumerated().map { index, name in
            archiveColumnEntry(name, index: index, kind: name.hasSuffix("/") ? .directory : .file)
        }
        let fixture = try ScenarioFixture.withEntries(names), session = try ArchiveSession(url: fixture.archive)
        let snapshot = try ArchivePendingReadSnapshot(base: entries, generation: 0, changes: .init(), staging: nil, nameSyntax: .portable)
        session.setPendingReadSnapshot(snapshot)
        // 逆順の一覧から作った木では、先に訪れる子が最小の index を持たない。
        for tree in [EntryNode.tree(from: entries), EntryNode.tree(from: entries.reversed())] {
            var pending = [tree], virtual = 0
            while let node = pending.popLast() {
                pending += node.children
                if node.entry == nil { virtual += 1 }
                let expected = node.entry ?? ExtractionSelection(nodes: [node]).entries.first
                let payload = ArchiveEntryPayload(node: node, session: session, generation: 0)
                XCTAssertEqual(payload.origin, expected.flatMap { snapshot.origin(for: $0) }, node.path)
                XCTAssertNotNil(payload.origin, node.path)
            }
            XCTAssertEqual(virtual, 6, "root, v, v/deep/late, w, w/a and w/b have no record")
        }
        let empty = ArchiveEntryPayload(node: EntryNode.tree(from: []), session: session, generation: 0)
        XCTAssertNil(empty.origin)
        await session.close()
    }

    /// 仮想フォルダを一度にたくさん drag しても、行ごとの出力と失敗は一行ずつの解決と同じになる。
    @MainActor func testManyFolderPromisesWriteTheSameFilesAndReportInvalidChildren() async throws {
        let count = 24
        let names = (0..<count).flatMap { ["d\($0)/a.txt", "d\($0)/deep/b.txt"] } + ["d3/../evil.txt", "alone.txt"]
        let fixture = try ScenarioFixture.withEntries(names), session = try ArchiveSession(url: fixture.archive)
        let results = try await drag((0..<count).map { "d\($0)" } + ["missing"], from: session, to: fixture.folder("out"))
        for index in 0..<count {
            let root = fixture.root.appendingPathComponent("out/d\(index)")
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a.txt"), encoding: .utf8), "d\(index)/a.txt")
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("deep/b.txt"), encoding: .utf8), "d\(index)/deep/b.txt")
            // 不正な子を持つ行だけが失敗を報告し、残りの子は書き出す。
            XCTAssertEqual(results["d\(index)"]?.contains("evil.txt"), index == 3 ? true : nil, "d\(index)")
        }
        XCTAssertEqual(results["missing"]?.contains("missing"), true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("out/evil.txt").path))
        await session.close()
    }

    /// K 個のフォルダの drag は、分類と解決を合わせて索引を一度だけ作る（使い回す前は 2K 回）。
    @MainActor func testFolderDragBuildsOneIndexPerGeneration() async throws {
        let count = 24, fixture = try ScenarioFixture.withEntries((0..<count).flatMap { ["d\($0)/a.txt", "d\($0)/deep/b.txt"] })
        let session = try ArchiveSession(url: fixture.archive), folders = (0..<count).map { "d\($0)" }
        let built = Self.builds()
        let first = try await drag(folders, from: session, to: fixture.folder("first"))
        XCTAssertEqual(first, [:])
        XCTAssertEqual(Self.builds() - built, 1)
        let second = try await drag(folders, from: session, to: fixture.folder("second"))
        XCTAssertEqual(second, [:])
        XCTAssertEqual(Self.builds() - built, 1, "A later drag in the same generation reuses the index")

        let appended = try await session.append(urls: [fixture.file("added.txt")], to: "d0", progress: Progress())
        XCTAssertNil(appended.reloadFailure)
        let edited = Self.builds()
        let third = try await drag(folders, from: session, to: fixture.folder("third"))
        XCTAssertEqual(third, [:])
        XCTAssertEqual(Self.builds() - edited, 1, "A new generation builds its own index")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("third/d0/added.txt").path))
        await session.close()
    }

    /// 世代が同じでも、reader を差し替えたら作り直す。ファイルだけの選択と保存前モードは、索引を作らない。
    func testIndexIsRebuiltAfterReaderReplacementAndSkippedWithoutFolders() async throws {
        let directory = try ArchiveTestDirectory(), url = directory.url.appendingPathComponent("archive.7z")
        let writer = try ArchiveWriter.create(url: url, format: .sevenZip, options: .init(password: "secret"))
        for name in ["folder/a.txt", "other/b.txt"] { try writer.add(data: Data(name.utf8), as: name) }
        try writer.finish()
        let session = try ArchiveSession(url: url)
        session.setPasswordPrompt(PasswordPrompts.fixed("secret"))
        let folder = payload("folder", session: session), built = Self.builds()
        _ = try await resolve([payload("folder/a.txt", session: session, index: 0, directory: false)], in: session)
        XCTAssertEqual(Self.builds() - built, 0, "Files are resolved by index")
        _ = try await resolve([folder, payload("other", session: session)], in: session)
        _ = try await resolve([folder], in: session)
        XCTAssertEqual(Self.builds() - built, 1)
        let classified = await session.snapshot(classifying: folder)
        XCTAssertEqual(classified.subtrees?.subtree(for: ["folder"]).map(\.index), [0])
        XCTAssertEqual(Self.builds() - built, 1)
        try await session.reloadAfterMutation()
        _ = try await resolve([payload("folder", session: session)], in: session)
        XCTAssertEqual(Self.builds() - built, 2)
        await session.close()
        let closed = await session.snapshot(classifying: folder)
        XCTAssertTrue(closed.entries.isEmpty)
        XCTAssertNil(closed.subtrees)
        XCTAssertEqual(Self.builds() - built, 2)

        // パスワードを受け取って差し替えた reader では、差し替えの前に作った索引を使わない。
        let locked = try ArchiveSession(url: url), before = Self.builds()
        locked.setPasswordPrompt(PasswordPrompts.fixed("secret"))
        _ = try await resolve([payload("folder", session: locked)], in: locked)
        _ = try await resolve([payload("folder", session: locked)], in: locked)
        _ = try await resolve([payload("other", session: locked)], in: locked)
        XCTAssertEqual(Self.builds() - before, 2)

        let entries = await locked.entries()
        let snapshot = try ArchivePendingReadSnapshot(base: entries, generation: 0, changes: .init(), staging: nil, nameSyntax: .portable)
        locked.setPendingReadSnapshot(snapshot)
        let pending = ArchiveEntryPayload(archiveURL: url, generation: 0, entryIndex: nil, path: "folder", isDirectory: true,
            revision: snapshot.revision, origin: snapshot.origin(for: entries[0]), sessionID: locked.id)
        let reserved = Self.builds()
        let resolved = try await locked.resolvePendingForExtraction([pending]).selection.entries.map(\.index)
        XCTAssertEqual(resolved, [0])
        XCTAssertEqual(Self.builds() - reserved, 0, "The pending projection owns its index")
        await locked.close()
    }

    private static func builds() -> Int { ArchiveEntryPayload.SubtreeIndex.buildCountForTesting.withLock { $0 } }

    /// フォルダを promise の queue へ一度に積み、失敗した行の説明を返す。
    @MainActor private func drag(_ paths: [String], from session: ArchiveSession, to output: URL) async throws -> [String: String] {
        let queue = ArchivePromiseExtractionQueue(), failures = Mutex<[String: String]>([:])
        let completed = expectation(description: "Folder promises")
        completed.expectedFulfillmentCount = paths.count
        for path in paths {
            queue.enqueue(.init(payload: payload(path, session: session), session: session, url: output.appendingPathComponent(path),
                progress: Progress(), didWrite: nil, completion: { error in
                    if let error { failures.withLock { $0[path] = String(describing: error) } }
                    completed.fulfill()
                }))
        }
        await fulfillment(of: [completed], timeout: 60)
        return failures.withLock { $0 }
    }
}
#endif
