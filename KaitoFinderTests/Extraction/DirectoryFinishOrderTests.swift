import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 展開の最後に directory の属性を付ける順を確かめる。検索を許さない mode（0644 など）の明示 directory の中に、
/// 自分の entry を持たない directory があっても、どちらも仕上がり、誤った失敗を報告しない。
nonisolated final class DirectoryFinishOrderTests: XCTestCase {
    private typealias Item = (name: String, mode: UInt16)

    private static let executions: [(name: String, execution: ExtractionExecution)] =
        [("serial", .serial), ("parallel", .parallel(workers: 4))]
    private static var synthesizedMode: mode_t { 0o777 & ~ExtractionPermissions.processMask }

    /// 親の descriptor のキャッシュ（12 件）から、先に展開した項目の親を押し出すための 14 項目。
    private static func fillers(under parent: String = "") -> [Item] {
        (0..<14).map { (parent + String(format: "q%02d/f", $0), 0o644) }
    }

    /// `items` を順に入れた ZIP。`/` で終わる名前は directory、file の本文はそれぞれの名前。
    private func makeArchive(_ items: [Item]) throws -> ScenarioFixture {
        let fixture = try ScenarioFixture(script: """
        with zipfile.ZipFile(p, 'w') as z:
            for item in sys.argv[2:]:
                mode, name = item.split(':', 1)
                i = zipfile.ZipInfo(name, (2020, 1, 2, 3, 4, 6))
                i.create_system = 3
                i.external_attr = ((stat.S_IFDIR if name.endswith('/') else stat.S_IFREG) | int(mode, 8)) << 16
                z.writestr(i, b'' if name.endswith('/') else name.encode())
        """, arguments: items.map { String($0.mode, radix: 8) + ":" + $0.name })
        let entries = try ArchiveReader.open(url: fixture.archive).entries
        XCTAssertEqual(entries.map(\.name), items.map { $0.name })
        XCTAssertEqual(entries.map { $0.posixPermissions.map { $0 & 0o777 } }, items.map { Optional($0.mode) })
        XCTAssertEqual(ExtractionExecution.parallel(workers: 4).workerCount(entries: entries, hasSources: false), 4)
        return fixture
    }

    /// 新しい `<name>` へ全項目を展開する。`promisedItem` があれば、その中の `promised` へ書き出す。
    private func extract(_ fixture: ScenarioFixture, to name: String, execution: ExtractionExecution,
                         promisedItem: ArchiveEntryPayload? = nil,
                         didProcess: (@Sendable (URL, Int) -> Void)? = nil) throws -> (root: URL, result: ExtractionResult) {
        let output = try XCTUnwrap(ExtractionPath.resolvedPath(try fixture.folder(name).path))
        let folder = URL(fileURLWithPath: output, isDirectory: true)
        let root = promisedItem == nil ? folder : folder.appendingPathComponent("promised", isDirectory: true)
        let reader = try ArchiveReader.open(url: fixture.archive)
        let result = try ExtractionService.extractResolved(reader.entries, reader: reader, to: root, progress: Progress(),
            promisedItem: promisedItem,
            request: .init(quarantine: nil, didProcess: { didProcess?(root, $0) }, execution: execution),
            environment: .testing)
        return (root, result)
    }

    /// 復元した mode のままでは消せない directory も含めて、fixture の中を空にする。
    private func sweep(_ fixture: ScenarioFixture) {
        XCTAssertNoThrow(try ExtractionTemporaryDirectory(root: fixture.root).sweepOnLaunch())
    }

    private func mode(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw ExtractionFailure.system(errno) }
        return info.st_mode & 0o777
    }

    private func report(_ result: ExtractionResult) -> String {
        result.failures.map { "[\($0.entryIndex)] \($0.name): \($0.reason)" }.joined(separator: "\n")
    }

    func testFolderWithoutEntryInsideUnsearchableFolderIsFinished() throws {
        for stored: UInt16 in [0o644, 0o444, 0o000] {
            let fixture = try makeArchive([("p/", stored), ("p/s/f", 0o644)] + Self.fillers())
            defer { sweep(fixture) }
            for (name, execution) in Self.executions {
                let label = name + " " + String(stored, radix: 8)
                let (root, result) = try extract(fixture, to: name, execution: execution)
                XCTAssertTrue(result.failures.isEmpty, label + "\n" + report(result))
                XCTAssertFalse(result.cancelled, label)
                let written = result.written.map { String($0.url.path.dropFirst(root.path.count + 1)) }
                XCTAssertEqual(result.written.prefix(16).map(\.entryIndex), Array(0..<16), label)
                XCTAssertEqual(Array(written.prefix(16)), ["p", "p/s/f"] + Self.fillers().map { $0.name }, label)
                XCTAssertTrue(result.written.dropFirst(16).allSatisfy { $0.entryIndex == nil }, label)
                XCTAssertEqual(Array(written.dropFirst(16)), ["p/s"] + Self.fillers().map { String($0.name.dropLast(2)) }, label)
                let parent = root.appendingPathComponent("p")
                XCTAssertEqual(try mode(parent), mode_t(stored) & ~ExtractionPermissions.processMask, label)
                XCTAssertEqual(chmod(parent.path, 0o700), 0, label)
                XCTAssertEqual(try mode(parent.appendingPathComponent("s")), Self.synthesizedMode, label)
                XCTAssertEqual(try Data(contentsOf: parent.appendingPathComponent("s/f")), Data("p/s/f".utf8), label)
                XCTAssertEqual(try mode(root.appendingPathComponent("q00")), Self.synthesizedMode, label)
            }
        }
    }

    /// 明示 entry のあるフォルダの promise では、その entry の mode が書き出し先そのものに付く。
    func testPromisedUnsearchableFolderFinishesFoldersWithoutEntries() throws {
        let fixture = try makeArchive([("p/", 0o644), ("p/s/f", 0o644), ("p/a/b/f", 0o644)] + Self.fillers(under: "p/"))
        defer { sweep(fixture) }
        let promise = ArchiveEntryPayload(archiveURL: fixture.archive, generation: 0, entryIndex: 0, path: "p/", isDirectory: true)
        for (name, execution) in Self.executions {
            let (root, result) = try extract(fixture, to: name, execution: execution, promisedItem: promise)
            XCTAssertTrue(result.failures.isEmpty, name + "\n" + report(result))
            XCTAssertEqual(try mode(root), 0o644 & ~ExtractionPermissions.processMask, name)
            XCTAssertEqual(chmod(root.path, 0o700), 0, name)
            for path in ["s", "a", "a/b", "q13"] {
                XCTAssertEqual(try mode(root.appendingPathComponent(path)), Self.synthesizedMode, name + " " + path)
            }
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("a/b/f")), Data("p/a/b/f".utf8), name)
        }
    }

    /// entry のないフォルダの promise では、書き出し先は最後に、その親から仕上げる。
    func testPromisedFolderWithoutEntryFinishesUnsearchableFolderInside() throws {
        let fixture = try makeArchive([("v/p/", 0o644), ("v/p/s/f", 0o644)] + Self.fillers(under: "v/"))
        defer { sweep(fixture) }
        let promise = ArchiveEntryPayload(archiveURL: fixture.archive, generation: 0, entryIndex: nil, path: "v", isDirectory: true)
        for (name, execution) in Self.executions {
            let (root, result) = try extract(fixture, to: name, execution: execution, promisedItem: promise)
            XCTAssertTrue(result.failures.isEmpty, name + "\n" + report(result))
            XCTAssertEqual(try mode(root), Self.synthesizedMode, name)
            let parent = root.appendingPathComponent("p")
            XCTAssertEqual(try mode(parent), 0o644 & ~ExtractionPermissions.processMask, name)
            XCTAssertEqual(chmod(parent.path, 0o700), 0, name)
            XCTAssertEqual(try mode(parent.appendingPathComponent("s")), Self.synthesizedMode, name)
        }
    }

    /// 属性を付ける前に消えた directory の失敗は、明示 entry の分（深い順）、entry のない分（深い順）の順に並ぶ。
    func testFailuresListExplicitFoldersBeforeFoldersWithoutEntries() throws {
        let items: [Item] = [("e/", 0o755), ("m/k/", 0o755), ("m/n/o/f", 0o644)] + Self.fillers()
        let fixture = try makeArchive(items)
        defer { sweep(fixture) }
        for (name, execution) in Self.executions {
            let processed = Mutex(0)
            let (root, result) = try extract(fixture, to: name, execution: execution) { root, _ in
                let isLast = processed.withLock { count in
                    count += 1
                    return count == items.count
                }
                guard isLast else { return }
                for path in ["e", "m/k", "m/n"] { try? FileManager.default.removeItem(at: root.appendingPathComponent(path)) }
            }
            XCTAssertEqual(result.failures.map(\.entryIndex), [1, 0, -1, -1], name + "\n" + report(result))
            XCTAssertEqual(result.failures.map(\.name), ["m/k/", "e/", "o", "n"], name)
            for failure in result.failures {
                XCTAssertTrue(failure.reason.contains(ArchiveErrorText.describe(ExtractionFailure.system(ENOENT))), failure.reason)
            }
            XCTAssertEqual(result.written.count, items.count + 17, name)
            XCTAssertEqual(try mode(root.appendingPathComponent("m")), Self.synthesizedMode, name)
        }
    }
}
