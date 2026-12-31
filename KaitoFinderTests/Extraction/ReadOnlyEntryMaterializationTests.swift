import Darwin
import Foundation
import KaitoKit
import XCTest
@testable import KaitoFinder

/// 所有者の書き込みを含まない mode（0444 など）の項目も、クイックルックと「開く」のための実体化（EntryMaterializer）で
/// 書き出せることを確かめる。できたコピーは、ほかの項目と同じく、本文・日時・quarantine・一時コピーの印を持ち、mode は 0400。
/// 0644 の項目は、mode による違いだけを見るための対照。
nonisolated final class ReadOnlyEntryMaterializationTests: XCTestCase {
    private static let modes: [UInt16] = [0o444, 0o400, 0o555, 0o644]
    private static let quarantine = Data("0083;00000001;KaitoFinderTests;read-only".utf8)

    private static func name(_ mode: UInt16) -> String { String(mode, radix: 8) + ".txt" }

    private func assertTemporaryCopy(_ url: URL, contents: String, date: Date?, _ label: String,
                                     file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try Data(contentsOf: url), Data(contents.utf8), label, file: file, line: line)
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0, label, file: file, line: line)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFREG, label, file: file, line: line)
        XCTAssertEqual(info.st_mode & 0o7777, 0o400, label, file: file, line: line)
        let seconds = try XCTUnwrap(date, label, file: file, line: line).timeIntervalSince1970
        XCTAssertEqual(info.st_mtimespec.tv_sec, Int(seconds), label, file: file, line: line)
        XCTAssertTrue(ArchiveTemporaryCopy.contains(url), label, file: file, line: line)
        XCTAssertEqual(try ExtractionQuarantine.read(from: url), Self.quarantine, label, file: file, line: line)
    }

    func testStoredEntriesWithoutOwnerWriteAreMaterialized() async throws {
        for suffix in ["zip", "tar"] {
            let fixture = try ScenarioFixture(script: """
            modes = [int(mode, 8) for mode in sys.argv[2:]]
            if p.endswith('.zip'):
                with zipfile.ZipFile(p, 'w', compression=zipfile.ZIP_DEFLATED) as z:
                    for mode in modes:
                        i = zipfile.ZipInfo('%o.txt' % mode, (2020, 1, 2, 3, 4, 6))
                        i.create_system = 3
                        i.external_attr = (stat.S_IFREG | mode) << 16
                        z.writestr(i, 'mode %o' % mode)
            else:
                with tarfile.open(p, 'w') as a:
                    for mode in modes:
                        i = tarfile.TarInfo('%o.txt' % mode)
                        data = b'mode %o' % mode
                        i.mode, i.mtime, i.size = mode, 1577934246, len(data)
                        a.addfile(i, io.BytesIO(data))
            """, suffix: suffix, arguments: Self.modes.map { String($0, radix: 8) })
            try ExtractionQuarantine.apply(Self.quarantine, to: fixture.archive)
            let session = try ArchiveSession(url: fixture.archive), snapshot = await session.snapshot()
            XCTAssertEqual(snapshot.entries.map(\.name), Self.modes.map(Self.name), suffix)
            XCTAssertEqual(snapshot.entries.map { $0.posixPermissions.map { $0 & 0o777 } }, Self.modes, suffix)
            let worker = EntryMaterializer(session: session,
                temporaryDirectory: .init(root: fixture.root.appendingPathComponent("preview")))
            for (mode, entry) in zip(Self.modes, snapshot.entries) {
                let label = suffix + " " + entry.name
                let payload = ArchiveEntryPayload(archiveURL: session.sourceURL, generation: snapshot.generation,
                                                  entryIndex: entry.index, path: entry.name, isDirectory: false)
                do {
                    let url = try await worker.materialize(payload, progress: Progress(totalUnitCount: 1))
                    try assertTemporaryCopy(url, contents: "mode " + String(mode, radix: 8), date: entry.modificationDate, label)
                } catch { XCTFail(label + ": " + ArchiveErrorText.describe(error)) }
            }
            await worker.close()
            await session.close()
        }
    }

    /// 保存前に追加したファイルは、追加元の mode のまま退避し、そこから書き出す。
    @MainActor func testPendingAdditionsWithoutOwnerWriteAreMaterialized() async throws {
        let fixture = try DeferredSaveFixture(quarantine: Self.quarantine), document = fixture.document
        defer { document.close() }
        let session = try XCTUnwrap(document.session)
        let worker = EntryMaterializer(session: session,
            temporaryDirectory: .init(root: fixture.directory.url.appendingPathComponent("preview")))
        for mode in Self.modes {
            let name = Self.name(mode), contents = "mode " + String(mode, radix: 8)
            let source = try fixture.file(name, contents: contents)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_577_934_246),
                                                   .posixPermissions: NSNumber(value: mode)], ofItemAtPath: source.path)
            _ = try await document.append(urls: [source], to: "", progress: Progress())
            let payload = ArchiveEntryPayload(node: try await fixture.node(name), session: session, generation: document.generation)
            let entry = try XCTUnwrap(session.pendingReadSnapshot?.resolve(payload).first)
            XCTAssertEqual(entry.posixPermissions.map { $0 & 0o777 }, mode)
            do {
                let url = try await worker.materialize(payload, progress: Progress(totalUnitCount: 1))
                try assertTemporaryCopy(url, contents: contents, date: entry.modificationDate, "pending " + name)
            } catch { XCTFail("pending " + name + ": " + ArchiveErrorText.describe(error)) }
        }
        await worker.close()
    }
}
