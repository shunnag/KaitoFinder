import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 展開（ExtractionService・ExtractionPath・ExtractionTemporaryDirectory・ExtractionQuarantine）の安全性と進捗を確かめる。
/// 親の外への書き込みの拒否、symlink・hardlink、重複した名前、quarantine と権限、取り消し、失敗の報告の上限を見る。
/// 入力は標準 Python の ZIP/tar writer で毎回生成し（ScenarioFixture・ArchiveTestDirectory）、既存書庫を流用しない。
nonisolated final class ExtractionTests: XCTestCase {
    /// `ScenarioFixture` の書庫と、その隣の展開先 `out/`。
    private final class Fixture {
        let scenario: ScenarioFixture
        let destination: URL
        var parent: URL { scenario.root }
        var archive: URL { scenario.archive }

        init(_ script: String, suffix: String = "zip") throws {
            scenario = try ScenarioFixture(script: script, suffix: suffix)
            destination = scenario.root.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }

        // 展開で復元した読み取り専用の directory も消せるように片付け、fixture の directory の削除は ScenarioFixture に任せる。
        deinit { try? ExtractionTemporaryDirectory(root: parent).sweepOnLaunch() }

        func extract(progress: Progress = Progress(totalUnitCount: 0),
                     didProcess: (@Sendable (Int) -> Void)? = nil) async throws -> ExtractionResult {
            try await scenario.extract(to: destination, progress: progress, didProcess: didProcess)
        }

        func text(_ path: String) throws -> String {
            try String(contentsOf: destination.appendingPathComponent(path), encoding: .utf8)
        }
    }

    func testHostileZIPRefusesTraversalAndLeavesParentUntouched() async throws {
        let fixture = try Fixture("""
        z = zipfile.ZipFile(p, 'w')
        z.writestr('../escape.txt', 'x')
        z.writestr('/abs.txt', 'x')
        z.writestr('a/../../deep.txt', 'x')
        z.writestr('ok.txt', 'x')
        z.writestr('a\\\\..\\\\..\\\\windows.txt', 'x')
        z.close()
        """)
        let sentinel = fixture.parent.appendingPathComponent("sentinel")
        try Data("untouched".utf8).write(to: sentinel)
        let before = try FileManager.default.contentsOfDirectory(atPath: fixture.parent.path).sorted()
        let archiveBefore = try Data(contentsOf: fixture.archive)
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.name), ["../escape.txt", "a/../../deep.txt", "a\\..\\..\\windows.txt"])
        XCTAssertEqual(try fixture.text("ok.txt"), "x")
        // 設計 §9 に従い絶対名は拒否ではなく先頭 / を除去する。
        XCTAssertEqual(try fixture.text("abs.txt"), "x")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).sorted(), ["abs.txt", "ok.txt"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.parent.path).sorted(), before)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("untouched".utf8))
        XCTAssertEqual(try Data(contentsOf: fixture.archive), archiveBefore)
        for failure in result.failures { print("REFUSED [\(failure.entryIndex)] \(failure.name): \(failure.reason)") }
        print("WRITTEN: \(result.written.map { $0.url.lastPathComponent }.sorted()); PARENT UNCHANGED")
    }

    func testPathSanitizationAndResolvedContainment() throws {
        XCTAssertEqual(try ExtractionPath.components("/C:\\a\\.\\b", syntax: .portable), ["a", "b"])
        XCTAssertEqual(try ExtractionPath.components("/./a//b", syntax: .portable), ["a", "b"])
        for name in ["", ".", "/", "C:", "a/../b", "a\\..\\b", "a\0b", "/\u{301}../.."] {
            XCTAssertThrowsError(try ExtractionPath.components(name, syntax: .portable), name)
        }
        let root = URL(fileURLWithPath: "/private/tmp/root")
        XCTAssertFalse(ExtractionPath.isInside(root.appendingPathComponent("../outside"), root: root))
        XCTAssertFalse(ExtractionPath.isInside(URL(fileURLWithPath: "/private/tmp/root-sibling/a"), root: root))
        XCTAssertFalse(ExtractionPath.isInside(root, root: root))
    }

    func testPreexistingIntermediateAndLeafSymlinksNeverRedirectWrites() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            for name in ['redirect/pwn', 'leaf', 'internal/pwn', 'ok']:
                z.writestr(name, 'new')
        """)
        let outside = fixture.parent.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let victim = outside.appendingPathComponent("victim")
        try Data("original".utf8).write(to: victim)
        try FileManager.default.createSymbolicLink(at: fixture.destination.appendingPathComponent("redirect"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: fixture.destination.appendingPathComponent("leaf"), withDestinationURL: victim)
        try FileManager.default.createDirectory(at: fixture.destination.appendingPathComponent("real"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: fixture.destination.appendingPathComponent("internal").path, withDestinationPath: "real")
        XCTAssertFalse(ExtractionPath.isInside(fixture.destination.appendingPathComponent("redirect/pwn"), root: fixture.destination))
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.count, 3)
        XCTAssertEqual(try fixture.text("ok"), "new")
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "original")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["victim"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.appendingPathComponent("real").path).isEmpty)
    }

    func testSymlinkTargetsInsideOutsideAndForwardReference() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            for name, target in [('escape', '../outside'), ('absolute', '/etc/passwd'),
                                 ('safe', 'ok'), ('sub/up', '../ok'),
                                 ('future', 'later'), ('tricky', 'missing/../../outside')]:
                i = zipfile.ZipInfo(name)
                i.create_system = 3
                i.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(i, target)
            z.writestr('ok', 'yes')
            z.writestr('later', 'future data')
        """)
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.name), ["escape", "absolute", "tricky"])
        XCTAssertEqual(try fixture.text("safe"), "yes")
        XCTAssertEqual(try fixture.text("sub/up"), "yes")
        XCTAssertEqual(try fixture.text("future"), "future data")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.destination.appendingPathComponent("safe").path), "ok")
    }

    func testSymlinkDotDotCannotBeReinterpretedByLaterEntry() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            for name, target in [('first', 'future/../outside'), ('future', 'nested/deep')]:
                i = zipfile.ZipInfo(name)
                i.create_system = 3
                i.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(i, target)
        """)
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.name), ["first"])
        XCTAssertEqual(result.written.map(\.entryIndex), [1])
    }

    func testSiblingFilesRetainContentsAndAttributesAcrossParentCacheSwitches() async throws {
        let fixture = try Fixture("""
        with tarfile.open(p, 'w', format=tarfile.USTAR_FORMAT) as t:
            for name, byte, count, mode, timestamp in [
                ('a/b/first', b'A', 131089, 0o640, 1000000000),
                ('a/b/second', b'B', 3, 0o600, 1000000020),
                ('other/interruption', b'C', 0, 0o644, 1000000040),
                ('a/b/third', b'D', 257, 0o750, 1000000060)
            ]:
                i = tarfile.TarInfo(name)
                i.size = count
                i.mode = mode
                i.mtime = timestamp
                t.addfile(i, io.BytesIO(byte * count))
        """, suffix: "tar")
        let quarantine = Data("0081;66df0000;KaitoFinderTests;".utf8)
        try ExtractionQuarantine.apply(quarantine, to: fixture.archive)
        let result = try await fixture.extract()
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        XCTAssertEqual(result.written.compactMap(\.entryIndex), [0, 1, 2, 3])
        for (name, byte, count, mode, timestamp) in [
            ("a/b/first", UInt8(65), 131089, mode_t(0o640), 1000000000),
            ("a/b/second", UInt8(66), 3, mode_t(0o600), 1000000020),
            ("other/interruption", UInt8(67), 0, mode_t(0o644), 1000000040),
            ("a/b/third", UInt8(68), 257, mode_t(0o750), 1000000060)
        ] {
            let url = fixture.destination.appendingPathComponent(name)
            XCTAssertEqual(try Data(contentsOf: url), Data(repeating: byte, count: count), name)
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0, name)
            XCTAssertEqual(info.st_mode & 0o777, mode & ~ExtractionPermissions.processMask, name)
            XCTAssertEqual(info.st_mtimespec.tv_sec, timestamp, name)
            XCTAssertEqual(try ExtractionQuarantine.read(from: url), quarantine, name)
        }
    }

    func testArchiveSymlinkParentIsRefusedAfterCachedSiblingsAndCacheRecovers() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('a/b/x.txt', 'first')
            i = zipfile.ZipInfo('a/c')
            i.create_system = 3
            i.external_attr = (stat.S_IFLNK | 0o777) << 16
            z.writestr(i, 'b')
            z.writestr('a/c/y.txt', 'must not follow')
            z.writestr('a/b/z.txt', 'last')
        """)
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.name), ["a/c/y.txt"])
        XCTAssertEqual(result.failures.first?.reason, ExtractionFailure.system(ENOTDIR).description)
        XCTAssertEqual(result.written.compactMap(\.entryIndex), [0, 1, 3])
        XCTAssertEqual(try fixture.text("a/b/x.txt"), "first")
        XCTAssertEqual(try fixture.text("a/b/z.txt"), "last")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath:
            fixture.destination.appendingPathComponent("a/c").path), "b")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("a/b/y.txt").path))
    }

    func testCachedParentsPreserveOutsideSymlinkLeafAndIntermediateRefusalReasons() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('a/b/x.txt', 'first')
            z.writestr('a/b/leaf', 'must not replace')
            i = zipfile.ZipInfo('a/c')
            i.create_system = 3
            i.external_attr = (stat.S_IFLNK | 0o777) << 16
            z.writestr(i, '/tmp')
            z.writestr('a/c/y.txt', 'must not escape')
            z.writestr('a/b/z.txt', 'last')
        """)
        let outside = fixture.parent.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let victim = outside.appendingPathComponent("victim")
        try Data("original".utf8).write(to: victim)
        try FileManager.default.createDirectory(at: fixture.destination.appendingPathComponent("a/b"),
                                               withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: fixture.destination.appendingPathComponent("a/b/leaf"),
                                                   withDestinationURL: victim)
        try FileManager.default.createSymbolicLink(at: fixture.destination.appendingPathComponent("a/c"),
                                                   withDestinationURL: outside)
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.name), ["a/b/leaf", "a/c", "a/c/y.txt"])
        XCTAssertEqual(result.failures.map(\.reason), Array(repeating:
            String(localized: "出力先の外へ解決されるパスです。"), count: 3))
        XCTAssertEqual(try fixture.text("a/b/x.txt"), "first")
        XCTAssertEqual(try fixture.text("a/b/z.txt"), "last")
        XCTAssertEqual(try Data(contentsOf: victim), Data("original".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["victim"])
    }

    func testSymlinkParentResolvingToRootKeepsNOFOLLOWRefusalReason() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('before', 'first')
            i = zipfile.ZipInfo('root-alias')
            i.create_system = 3
            i.external_attr = (stat.S_IFLNK | 0o777) << 16
            z.writestr(i, '.')
            z.writestr('root-alias/child', 'must not follow')
            z.writestr('after', 'last')
        """)
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.name), ["root-alias/child"])
        XCTAssertEqual(result.failures.first?.reason, ExtractionFailure.system(ENOTDIR).description)
        XCTAssertEqual(try fixture.text("before"), "first")
        XCTAssertEqual(try fixture.text("after"), "last")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("child").path))
    }

    func testWrittenURLsMatchComponentByComponentPathsForCombiningMarksSpacesAndPercent() async throws {
        let fixture = try Fixture(#"""
        with zipfile.ZipFile(p, 'w') as z:
            for name in ['cafe\u0301 dir/100% ready/\u0301leaf %.txt',
                         'cafe\u0301 dir/100% ready/second file.txt', 'root % name.txt']:
                z.writestr(name, 'payload')
        """#)
        let session = try ArchiveSession(url: fixture.archive)
        let entries = await session.entries()
        let result = try await ExtractionService.extract(ExtractionSelection(entries: entries),
                                                        from: session, to: fixture.destination)
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        XCTAssertEqual(result.written.compactMap(\.entryIndex), entries.map(\.index))
        let root = URL(fileURLWithPath: try XCTUnwrap(ExtractionPath.resolvedPath(fixture.destination.path)), isDirectory: true)
        for item in result.written {
            let components: [String]
            if let index = item.entryIndex {
                components = try ExtractionPath.components(entries[index].name, syntax: .portable)
                XCTAssertEqual(try Data(contentsOf: item.url), Data("payload".utf8))
            } else {
                let relative = String(item.url.path.dropFirst(root.path.count + 1))
                components = try ExtractionPath.components(relative, syntax: .portable)
            }
            let previous = components.reduce(root) { $0.appendingPathComponent($1) }
            XCTAssertEqual(Array(item.url.path.utf8), Array(previous.path.utf8))
        }
    }

    func testValidationPreservesRefusalForAFileUsedAsParent() throws {
        let fixture = try Fixture("with zipfile.ZipFile(p, 'w'): pass")
        try Data("existing".utf8).write(to: fixture.destination.appendingPathComponent("file"))
        let destination = try ExtractionDestination(url: fixture.destination, quarantine: nil)
        for components in [["file", "first"], ["file", "second"]] {
            XCTAssertThrowsError(try destination.validate(components)) {
                XCTAssertEqual(ArchiveErrorText.describe($0), String(localized: "出力先の外へ解決されるパスです。"))
            }
        }
    }

    func testDuplicateNamesFirstArchiveEntryWinsIncludingNormalization() async throws {
        let fixture = try Fixture("""
        import warnings
        warnings.filterwarnings('ignore', category=UserWarning)
        with zipfile.ZipFile(p, 'w') as z:
            for name, text in [('same', 'first'), ('same', 'second'), ('./same', 'third'),
                               ('caf\\u00e9', 'NFC'), ('cafe\\u0301', 'NFD'),
                               ('dir/', ''), ('dir/', ''), ('dir/child', 'child')]:
                z.writestr(name, text)
        """)
        let result = try await fixture.extract()
        XCTAssertEqual(try fixture.text("same"), "first")
        XCTAssertEqual(try fixture.text("café"), "NFC")
        XCTAssertEqual(try fixture.text("dir/child"), "child")
        XCTAssertEqual(result.failures.map(\.entryIndex), [1, 2, 4, 6])
    }

    func testExistingFileAndDirectoryAreNotOverwritten() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('existing', 'new')
            z.writestr('dir/', '')
            z.writestr('dir/child', 'yes')
        """)
        try Data("old".utf8).write(to: fixture.destination.appendingPathComponent("existing"))
        try FileManager.default.createDirectory(at: fixture.destination.appendingPathComponent("dir"), withIntermediateDirectories: false)
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.entryIndex), [0, 1])
        XCTAssertEqual(try fixture.text("existing"), "old")
        XCTAssertEqual(try fixture.text("dir/child"), "yes")
    }

    func testQuarantinePropagatesToFilesDirectoriesAndSymlinks() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('explicit/', '')
            z.writestr('explicit/virtual/ok', 'yes')
            i = zipfile.ZipInfo('link')
            i.create_system = 3
            i.external_attr = (stat.S_IFLNK | 0o777) << 16
            z.writestr(i, 'explicit/virtual/ok')
        """)
        let quarantine = Data("0081;66df0000;KaitoFinderTests;".utf8)
        let status = quarantine.withUnsafeBytes {
            setxattr(fixture.archive.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        XCTAssertEqual(status, 0)
        let result = try await fixture.extract()
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        XCTAssertEqual(result.written.count, 4)
        for item in result.written { XCTAssertEqual(try ExtractionQuarantine.read(from: item.url), quarantine, item.url.path) }
    }

    func testArchiveWithoutQuarantineProducesNoQuarantine() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('dir/file', 'local')
        """)
        XCTAssertNil(try ExtractionQuarantine.read(from: fixture.archive))
        let result = try await fixture.extract()
        XCTAssertTrue(result.failures.isEmpty)
        for item in result.written { XCTAssertNil(try ExtractionQuarantine.read(from: item.url)) }
        let file = fixture.destination.appendingPathComponent("dir/file")
        try ExtractionQuarantine.apply(Data("0081;66df0000;test;".utf8), to: file)
        try ExtractionQuarantine.apply(nil, to: file)
        XCTAssertNil(try ExtractionQuarantine.read(from: file))
    }

    func testCancellationStopsPartwayAndReportsFileProgress() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            for n in range(10): z.writestr(str(n), 'data')
        """)
        let progress = Progress(totalUnitCount: 0)
        let result = try await fixture.extract(progress: progress) { index in
            if index == 2 { progress.cancel() }
        }
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.written.count, 3)
        XCTAssertEqual(progress.completedUnitCount, 12)
        XCTAssertEqual(progress.totalUnitCount, 40)
        XCTAssertEqual(progress.kind, .file)
        XCTAssertEqual(progress.userInfo[.fileOperationKindKey] as? Progress.FileOperationKind, .copying)
        XCTAssertEqual(progress.userInfo[.fileURLKey] as? URL, fixture.destination)
        XCTAssertEqual(progress.userInfo[.fileTotalCountKey] as? Int, 10)
        XCTAssertEqual(progress.userInfo[.fileCompletedCountKey] as? Int, 3)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).count, 3)
    }

    @MainActor func testSingleLargeEntryAdvancesBytesWhileItemCountStaysZero() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w', compression=zipfile.ZIP_STORED) as z:
            z.writestr('large.bin', b'x' * (4 * 1024 * 1024))
        """)
        let session = try ArchiveSession(url: fixture.archive), progress = Progress(), gate = ScenarioGate()
        defer { gate.release() }
        let payload = ArchiveEntryPayload(archiveURL: fixture.archive, generation: 0, entryIndex: 0,
                                          path: "large.bin", isDirectory: false)
        let output = fixture.destination
        let task = Task {
            try await ExtractionService.extract([payload], from: session, to: output, progress: progress,
                                                didWrite: { _ in gate.pauseOnce() })
        }
        try await scenarioWait { gate.isEntered }
        XCTAssertGreaterThan(progress.fractionCompleted, 0)
        XCTAssertLessThan(progress.fractionCompleted, 1)
        XCTAssertEqual(progress.userInfo[.fileCompletedCountKey] as? Int, 0)
        let sheet = ExtractionProgressSheet(progress: progress)
        sheet.refresh()
        XCTAssertEqual(sheet.statusLabel.stringValue, String(localized: "\(Int64(0)) / \(Int64(1))項目"))
        gate.release()
        let result = try await task.value
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(progress.fractionCompleted, 1)
        sheet.refresh()
        XCTAssertEqual(sheet.statusLabel.stringValue, String(localized: "\(Int64(1)) / \(Int64(1))項目"))
        sheet.finish()
    }

    func testByteProgressTopsUpFailuresAndUsesNominalUnitsForEmptyEntries() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('../refused', b'x' * 1000)
            z.writestr('empty', b'')
            z.writestr('directory/', b'')
            z.writestr('last', b'xyz')
        """)
        let progress = Progress()
        let result = try await fixture.extract(progress: progress)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(progress.totalUnitCount, 1005)
        XCTAssertEqual(progress.completedUnitCount, 1005)
        XCTAssertEqual(progress.userInfo[.fileCompletedCountKey] as? Int, 4)
    }

    func testUnknownOrOverflowingSizesKeepItemProgress() {
        func entry(_ index: Int, _ size: UInt64?) -> ArchiveEntry {
            archiveColumnEntry("a", index: index, size: size, compressed: nil, method: "stored")
        }
        for entries in [[entry(0, nil)], [entry(0, UInt64.max)], [entry(0, UInt64(Int64.max)), entry(1, 1)]] {
            let progress = Progress()
            let observed = ExtractionProgress(entries: entries, progress: progress)
            observed.wrote(1024)
            XCTAssertEqual(progress.completedUnitCount, 0)
            observed.finishedEntry()
            XCTAssertEqual(progress.completedUnitCount, 1)
            XCTAssertEqual(progress.totalUnitCount, Int64(entries.count))
        }
    }

    func testTaskCancellationAndPrecancelledProgress() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            for n in range(4): z.writestr(str(n), 'data')
        """)
        let progress = Progress(totalUnitCount: 0)
        progress.cancel()
        let before = try await fixture.extract(progress: progress)
        XCTAssertTrue(before.cancelled)
        XCTAssertTrue(before.written.isEmpty)
        let task = Task {
            try await fixture.extract { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        let during = try await task.value
        XCTAssertTrue(during.cancelled)
        XCTAssertEqual(during.written.count, 1)
    }

    func testCorruptEntryIsRemovedAndLaterEntriesContinue() async throws {
        let fixture = try Fixture("""
        import warnings
        warnings.filterwarnings('ignore', category=UserWarning)
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('before', 'good')
            z.writestr('bad', 'CORRUPT ME')
            z.writestr('bad', 'must not replace corrupt first')
            z.writestr('after', 'still good')
        with zipfile.ZipFile(p) as z: offset = z.infolist()[1].header_offset
        b = bytearray(open(p, 'rb').read())
        n, e = struct.unpack_from('<HH', b, offset + 26)
        b[offset + 30 + n + e] ^= 0xff
        open(p, 'wb').write(b)
        """)
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.entryIndex), [1, 2])
        XCTAssertEqual(try fixture.text("before"), "good")
        XCTAssertEqual(try fixture.text("after"), "still good")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("bad").path))
    }

    @MainActor
    func testSubtreeArchiveOrderHardlinksAndDeepestLastDirectoryAttributes() async throws {
        let fixture = try Fixture("""
        with tarfile.open(p, 'w', format=tarfile.USTAR_FORMAT) as t:
            for name, mode, timestamp in [('sub', 0o500, 1000000000), ('sub/deep', 0o510, 1000000020)]:
                i = tarfile.TarInfo(name)
                i.type = tarfile.DIRTYPE
                i.mode = mode
                i.mtime = timestamp
                t.addfile(i)
            i = tarfile.TarInfo('sub/deep/body')
            i.size = 4
            i.mode = 0o640
            t.addfile(i, io.BytesIO(b'body'))
            i = tarfile.TarInfo('sub/deep/link')
            i.type = tarfile.LNKTYPE
            i.linkname = 'sub/deep/body'
            t.addfile(i)
            i = tarfile.TarInfo('excluded')
            i.size = 1
            t.addfile(i, io.BytesIO(b'x'))
        """, suffix: "tar")
        let session = try ArchiveSession(url: fixture.archive)
        let entries = await session.entries()
        let tree = EntryNode.tree(from: entries)
        let subtree = try XCTUnwrap(tree.children.first { $0.name == "sub" })
        let selection = ExtractionSelection(nodes: [subtree, subtree.children[0]])
        XCTAssertEqual(selection.entries.map(\.index), [0, 1, 2, 3])
        let result = try await ExtractionService.extract(selection, from: session, to: fixture.destination)
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        XCTAssertEqual(result.written.compactMap(\.entryIndex), [0, 1, 2, 3])
        XCTAssertEqual(try fixture.text("sub/deep/link"), "body")
        var body = stat(), link = stat()
        XCTAssertEqual(lstat(fixture.destination.appendingPathComponent("sub/deep/body").path, &body), 0)
        XCTAssertEqual(lstat(fixture.destination.appendingPathComponent("sub/deep/link").path, &link), 0)
        XCTAssertEqual(body.st_ino, link.st_ino)
        XCTAssertEqual(body.st_mode & 0o777, 0o640)
        for (name, mode, time) in [("sub", 0o500, 1000000000), ("sub/deep", 0o510, 1000000020)] {
            var info = stat()
            XCTAssertEqual(lstat(fixture.destination.appendingPathComponent(name).path, &info), 0)
            XCTAssertEqual(Int(info.st_mode & 0o777), mode)
            XCTAssertEqual(info.st_mtimespec.tv_sec, time)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("excluded").path))
    }

    @MainActor
    func testSingleFileVirtualSubtreeAndMixedSelection() async throws {
        for mode in 0..<3 {
            let fixture = try Fixture("""
            with zipfile.ZipFile(p, 'w') as z:
                z.writestr('sub/deep/file', 'nested')
                z.writestr('single', 'one')
                z.writestr('excluded', 'no')
            """)
            let session = try ArchiveSession(url: fixture.archive)
            let tree = EntryNode.tree(from: await session.entries())
            let sub = try XCTUnwrap(tree.children.first { $0.name == "sub" })
            let single = try XCTUnwrap(tree.children.first { $0.name == "single" })
            let nodes = mode == 0 ? [single] : mode == 1 ? [sub] : [single, sub]
            let result = try await ExtractionService.extract(ExtractionSelection(nodes: nodes), from: session, to: fixture.destination)
            XCTAssertTrue(result.failures.isEmpty)
            XCTAssertEqual(result.written.compactMap(\.entryIndex), mode == 0 ? [1] : mode == 1 ? [0] : [0, 1])
            if mode != 0 { XCTAssertEqual(try fixture.text("sub/deep/file"), "nested") }
            if mode != 1 { XCTAssertEqual(try fixture.text("single"), "one") }
        }
    }

    func testTemporaryDirectorySurvivesHelperLifetimeAndSweepDoesNotFollowLinks() throws {
        let fixture = try Fixture("with zipfile.ZipFile(p, 'w'): pass")
        let root = fixture.parent.appendingPathComponent("owned", isDirectory: true)
        let first = try ExtractionTemporaryDirectory(root: root).create()
        let second = try ExtractionTemporaryDirectory(root: root).create()
        XCTAssertNotEqual(first, second)
        try Data("keep".utf8).write(to: fixture.parent.appendingPathComponent("sentinel"))
        try FileManager.default.createSymbolicLink(at: first.appendingPathComponent("outside"), withDestinationURL: fixture.parent)
        try Data("temp".utf8).write(to: second.appendingPathComponent("file"))
        XCTAssertEqual(chmod(second.path, 0o000), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        try ExtractionTemporaryDirectory(root: root).sweepOnLaunch()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        XCTAssertEqual(try String(contentsOf: fixture.parent.appendingPathComponent("sentinel"), encoding: .utf8), "keep")
        let redirect = fixture.parent.appendingPathComponent("redirect")
        try FileManager.default.createSymbolicLink(at: redirect, withDestinationURL: root)
        XCTAssertThrowsError(try ExtractionTemporaryDirectory(root: redirect).sweepOnLaunch())
        XCTAssertThrowsError(try ExtractionDestination(url: redirect, quarantine: nil))
    }
    func testLaunchSweepPreservesOtherLiveProcessesAndRemovesDeadAndLegacyAreas() async throws {
        let fixture = try Fixture("with zipfile.ZipFile(p, 'w'): pass")
        let temporary = ExtractionTemporaryDirectory(root: fixture.parent.appendingPathComponent("owned"))
        let current = try temporary.create()
        let deadPID = pid_t.max
        XCTAssertEqual(kill(deadPID, 0), -1)
        XCTAssertEqual(errno, ESRCH, "死んだ pid を使うこと")
        let live = temporary.root.appendingPathComponent("\(getpid())-\(UUID())-\(UUID())")
        let dead = temporary.root.appendingPathComponent("\(deadPID)-\(UUID())-\(UUID())")
        // 旧 UUID の先頭が偶然、生きた pid と同じ数字でも旧形式として削除する。
        let legacyUUID = String(format: "%08d-0000-0000-0000-000000000000", getpid())
        let legacy = temporary.root.appendingPathComponent("\(legacyUUID)-\(UUID())")
        for area in [live, dead, legacy] {
            try FileManager.default.createDirectory(at: area, withIntermediateDirectories: false)
            try Data("copy".utf8).write(to: area.appendingPathComponent("copy.txt"))
        }
        let sentinel = fixture.parent.appendingPathComponent("sentinel")
        try Data("keep".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(at: dead.appendingPathComponent("outside"),
                                                   withDestinationURL: fixture.parent)

        await temporary.startLaunchSweep().value

        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: temporary.root.path)),
                       Set([current.lastPathComponent, live.lastPathComponent]))
        XCTAssertTrue(current.lastPathComponent.hasPrefix("\(getpid())-"))
        XCTAssertEqual(try Data(contentsOf: live.appendingPathComponent("copy.txt")), Data("copy".utf8))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
    }

    func testSolidGroupStaysInArchiveOrderAndConcurrentRequestsUseIndependentReaders() async throws {
        let fixture = try Fixture("""
        import binascii
        # 7z: Copy coder 1 個、solid folder 1 個、substream 3 個。全長は 128 未満。
        payloads = [b'first', b'second', b'third']
        packed = b''.join(payloads)
        names = b'\\x00' + 'a\\x00b\\x00c\\x00'.encode('utf-16le')
        header = bytes([1, 4, 6, 0, 1, 9, len(packed), 0,
                        7, 11, 1, 0, 1, 1, 0, 12, len(packed), 0,
                        8, 13, 3, 9, len(payloads[0]), len(payloads[1]), 10, 1])
        header += b''.join(struct.pack('<I', binascii.crc32(b)) for b in payloads)
        header += bytes([0, 0, 5, 3, 17, len(names)]) + names + bytes([0, 0])
        start = struct.pack('<QQI', len(packed), len(header), binascii.crc32(header))
        archive = b'7z\\xbc\\xaf\\x27\\x1c\\x00\\x04' + struct.pack('<I', binascii.crc32(start))
        open(p, 'wb').write(archive + start + packed + header)
        """, suffix: "7z")
        let session = try ArchiveSession(url: fixture.archive)
        let entries = await session.entries()
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(Set(entries.map(\.solidGroup)).count, 1)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(entries.first).solidGroup, 0)
        let second = fixture.parent.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let selection = ExtractionSelection(entries: entries.reversed())
        let firstDestination = fixture.destination
        async let firstResult = ExtractionService.extract(selection, from: session, to: firstDestination)
        async let secondResult = ExtractionService.extract(selection, from: session, to: second)
        let (first, other) = try await (firstResult, secondResult)
        for result in [first, other] {
            XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
            XCTAssertEqual(result.written.compactMap(\.entryIndex), [0, 1, 2])
        }
        for (name, value) in [("a", "first"), ("b", "second"), ("c", "third")] {
            XCTAssertEqual(try fixture.text(name), value)
            XCTAssertEqual(try String(contentsOf: second.appendingPathComponent(name), encoding: .utf8), value)
        }
        // 同じ session の閲覧 reader も展開後に引き続き利用できる。
        let after = await session.entries()
        XCTAssertEqual(after, entries)
    }

    func testCancellationWithinFileRemovesPartialPayload() throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('large', b'x' * (1024 * 1024))
        """)
        let reader = try ArchiveReader.open(url: fixture.archive)
        let entry = try XCTUnwrap(reader.entries.first)
        let destination = try ExtractionDestination(url: fixture.destination, quarantine: nil)
        var checks = 0
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        XCTAssertThrowsError(try destination.file(["large"], entry: entry, stream: reader.stream(entry), buffer: &buffer) {
            checks += 1
            if checks == 4 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(checks, 4)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    /// hard link の target の照合に使う inode は、選択に hard link があるときだけ覚える。どちらでも、書くものは変わらない。
    func testIdentitiesAreNeededOnlyForHardlinksAndDoNotChangeTheOutput() async throws {
        let fixture = try Fixture("""
        with tarfile.open(p, 'w', format=tarfile.USTAR_FORMAT) as t:
            for name, link in [('a/body', None), ('a/link', 'a/body'), ('a/chain', 'a/link'), ('early', 'z'), ('z', None), ('late', 'z')]:
                i = tarfile.TarInfo(name)
                i.mode = 0o640
                if link:
                    i.type = tarfile.LNKTYPE
                    i.linkname = link
                    t.addfile(i)
                else:
                    i.size = 4
                    t.addfile(i, io.BytesIO(b'body'))
        """, suffix: "tar")
        let reader = try ArchiveReader.open(url: fixture.archive)
        func links(_ root: URL) throws -> [String: nlink_t] {
            var result: [String: nlink_t] = [:]
            for file in try ScenarioFixture.files(under: root) {
                var info = stat()
                guard lstat(file.path, &info) == 0 else { throw ExtractionFailure.system(errno) }
                XCTAssertEqual(info.st_mode & 0o777, 0o640)
                XCTAssertEqual(try Data(contentsOf: file), Data("body".utf8))
                result[file.lastPathComponent] = info.st_nlink
            }
            return result
        }
        let result = try await fixture.extract()
        XCTAssertEqual(try links(fixture.destination), ["body": 3, "link": 3, "chain": 3, "z": 2, "late": 2])
        // archive 順で target より前にある link は、これまでどおり拒む。
        XCTAssertEqual(result.failures.map(\.name), ["early"])

        // hard link を含まない選択は、inode を覚えずに同じ file を書く。
        let files = try fixture.scenario.folder("files"), session = try ArchiveSession(url: fixture.archive)
        let selected = await session.entries().filter { $0.kind == .file }
        let filesOnly = try await ExtractionService.extract(ExtractionSelection(entries: selected), from: session, to: files)
        XCTAssertTrue(filesOnly.failures.isEmpty)
        XCTAssertEqual(try links(files), ["body": 1, "z": 1])

        let body = try XCTUnwrap(reader.entries.first { $0.name == "a/body" })
        var buffer = [UInt8](repeating: 0, count: 128)
        for records in [true, false] {
            let root = try fixture.scenario.folder("records-\(records)")
            let destination = try ExtractionDestination(url: root, quarantine: nil, recordsIdentities: records)
            try destination.file(["body"], entry: body, stream: reader.stream(body), buffer: &buffer) {}
            if records {
                try destination.hardlink(["link"], target: ["body"])
                XCTAssertEqual(try links(root), ["body": 2, "link": 2])
            } else {
                XCTAssertThrowsError(try destination.hardlink(["link"], target: ["body"]))
                XCTAssertEqual(try links(root), ["body": 1])
            }
        }
        await session.close()
    }

    func testBodylessHardlinkCannotUsePreexistingTargetFromAnotherExtraction() async throws {
        let fixture = try Fixture("""
        with tarfile.open(p, 'w', format=tarfile.USTAR_FORMAT) as t:
            i = tarfile.TarInfo('body')
            i.size = 4
            t.addfile(i, io.BytesIO(b'body'))
            i = tarfile.TarInfo('link')
            i.type = tarfile.LNKTYPE
            i.linkname = 'body'
            t.addfile(i)
        """, suffix: "tar")
        let session = try ArchiveSession(url: fixture.archive)
        let entries = await session.entries()
        let first = try await ExtractionService.extract(ExtractionSelection(entries: [entries[0]]), from: session, to: fixture.destination)
        XCTAssertTrue(first.failures.isEmpty)
        let second = try await ExtractionService.extract(ExtractionSelection(entries: [entries[1]]), from: session, to: fixture.destination)
        XCTAssertEqual(second.failures.map(\.entryIndex), [1])
        XCTAssertTrue(second.written.isEmpty)
        XCTAssertEqual(try fixture.text("body"), "body")
    }

    func testEmptySelectionAndMismatchedEntry() async throws {
        let fixture = try Fixture("with zipfile.ZipFile(p, 'w') as z: z.writestr('good', 'yes')")
        let session = try ArchiveSession(url: fixture.archive)
        let empty = try await ExtractionService.extract(ExtractionSelection(entries: []), from: session, to: fixture.destination)
        XCTAssertTrue(empty.written.isEmpty)
        XCTAssertTrue(empty.failures.isEmpty)
        XCTAssertFalse(empty.cancelled)
        let fake = ArchiveEntry(index: 999, rawName: RawName(bytes: Array("fake".utf8)), name: "fake",
            pathComponents: ["fake"], kind: .file, uncompressedSize: 0, compressedSize: 0,
            modificationDate: nil, posixPermissions: nil, isEncrypted: false, solidGroup: -1,
            crc32: nil, methodDescription: "stored", formatSpecific: [:])
        let entries = await session.entries()
        let result = try await ExtractionService.extract(ExtractionSelection(entries: [fake] + entries), from: session, to: fixture.destination)
        XCTAssertEqual(result.failures.map(\.entryIndex), [999])
        XCTAssertEqual(try fixture.text("good"), "yes")
    }

    func testSymlinkChainsAbsoluteInternalTargetsAndCycles() async throws {
        let fixture = try Fixture("""
        import os
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('ok', 'yes')
            for name, target in [('first', 'ok'), ('chain', 'first'),
                                 ('absolute', os.path.join(os.path.dirname(p), 'out', 'ok')),
                                 ('cycleA', 'cycleB'), ('cycleB', 'cycleA'), ('self', 'self')]:
                i = zipfile.ZipInfo(name)
                i.create_system = 3
                i.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(i, target)
        """)
        XCTAssertTrue(ExtractionPath.isInside(fixture.destination, root: FileManager.default.temporaryDirectory))
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.name), ["cycleB", "self"])
        XCTAssertEqual(try fixture.text("chain"), "yes")
        XCTAssertEqual(try fixture.text("absolute"), "yes")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: fixture.destination.appendingPathComponent("chain").path), "first")
    }

    func testExistingSymlinkBeforeDotDotIsResolvedBeforeStandardization() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            for name, target in [('unsafe', 'redirect/../sentinel'), ('safe', 'real/deep/../ok')]:
                i = zipfile.ZipInfo(name)
                i.create_system = 3
                i.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(i, target)
        """)
        let outside = fixture.parent.appendingPathComponent("outside/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let real = fixture.destination.appendingPathComponent("real/deep", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("yes".utf8).write(to: fixture.destination.appendingPathComponent("real/ok"))
        try FileManager.default.createSymbolicLink(at: fixture.destination.appendingPathComponent("redirect"), withDestinationURL: outside)
        XCTAssertFalse(ExtractionPath.isInside(fixture.destination.appendingPathComponent("redirect/../sentinel"), root: fixture.destination))
        let result = try await fixture.extract()
        XCTAssertEqual(result.failures.map(\.name), ["unsafe"])
        XCTAssertEqual(try fixture.text("safe"), "yes")
    }

    func testCancellationStillFinalizesCreatedDirectoryAttributes() async throws {
        let fixture = try Fixture("""
        with tarfile.open(p, 'w', format=tarfile.USTAR_FORMAT) as t:
            i = tarfile.TarInfo('dir')
            i.type = tarfile.DIRTYPE
            i.mode = 0o500
            i.mtime = 1000000000
            t.addfile(i)
            for name in ['dir/first', 'dir/second']:
                i = tarfile.TarInfo(name)
                i.size = 1
                t.addfile(i, io.BytesIO(b'x'))
        """, suffix: "tar")
        let progress = Progress(totalUnitCount: 0)
        let result = try await fixture.extract(progress: progress) { index in
            if index == 1 { progress.cancel() }
        }
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(result.written.compactMap(\.entryIndex), [0, 1])
        var info = stat()
        XCTAssertEqual(lstat(fixture.destination.appendingPathComponent("dir").path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o500)
        XCTAssertEqual(info.st_mtimespec.tv_sec, 1000000000)
    }

    func testTemporaryRootSymlinksAllowRootTargetsAndRejectSelfAliases() async throws {
        let fixture = try Fixture("""
        import os
        with zipfile.ZipFile(p, 'w') as z:
            for name, target in [('dot', '.'), ('sub/up', '..'),
                                 ('absoluteRoot', os.path.join(os.path.dirname(p), 'out'))]:
                i = zipfile.ZipInfo(name)
                i.create_system = 3
                i.external_attr = (stat.S_IFLNK | 0o777) << 16
                z.writestr(i, target)
        """)
        XCTAssertTrue(ExtractionPath.isInside(fixture.destination, root: FileManager.default.temporaryDirectory))
        let result = try await fixture.extract()
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        var root = stat()
        XCTAssertEqual(stat(fixture.destination.path, &root), 0)
        for name in ["dot", "sub/up", "absoluteRoot"] {
            var target = stat()
            XCTAssertEqual(stat(fixture.destination.appendingPathComponent(name).path, &target), 0, name)
            XCTAssertEqual(target.st_dev, root.st_dev)
            XCTAssertEqual(target.st_ino, root.st_ino)
        }
        let destination = try ExtractionDestination(url: fixture.destination, quarantine: nil)
        XCTAssertEqual(destination.url([]).path, ExtractionPath.resolvedPath(fixture.destination.path))
        print("TEMP ROOT: \(fixture.destination.path); CANONICAL ROOT: \(destination.url([]).path)")
        // 大文字小文字を区別しないボリュームでは、文字列比較で検出できない自己参照も検証する。
        try Data().write(to: fixture.destination.appendingPathComponent("caseProbe"))
        if FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("CASEPROBE").path) {
            XCTAssertThrowsError(try destination.symlink(["SelfCase"], target: "selfcase"))
            var info = stat()
            XCTAssertEqual(lstat(fixture.destination.appendingPathComponent("SelfCase").path, &info), -1)
            XCTAssertEqual(errno, ENOENT)
        }
    }

    func testTemporarySweepRemovesThreeHundredLevelsWithBoundedDescriptors() throws {
        let fixture = try Fixture("with zipfile.ZipFile(p, 'w'): pass")
        let temporary = ExtractionTemporaryDirectory(root: fixture.parent.appendingPathComponent("owned"))
        let extracted = try temporary.create()
        var descriptor = open(extracted.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        do {
            for _ in 0..<300 {
                guard mkdirat(descriptor, "d", 0o700) == 0 else { throw ExtractionFailure.system(errno) }
                let child = openat(descriptor, "d", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw ExtractionFailure.system(errno) }
                close(descriptor)
                descriptor = child
            }
        } catch { close(descriptor); throw error }
        close(descriptor)
        let sibling = try temporary.create()
        try Data("also removed".utf8).write(to: sibling.appendingPathComponent("file"))
        // runner の上限を変更せず、通常の fd 上限下で深い木と兄弟を両方掃除する。
        try temporary.sweepOnLaunch()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: temporary.root.path).isEmpty)
        try temporary.sweepOnLaunch()
    }

    func testTwentyThousandDirectoryPromotionsKeepUniqueResults() throws {
        let fixture = try Fixture("with zipfile.ZipFile(p, 'w'): pass")
        let destination = try ExtractionDestination(url: fixture.destination, quarantine: nil)
        let count = 20_000
        for index in 0..<count { try destination.directory(["d\(index)"], explicit: false) }
        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            for index in 0..<count { try destination.directory(["d\(index)"], explicit: true) }
        }
        // 実時間の固定閾値は使わず、大量の昇格で作成物と順序を失わないことを確認する。
        XCTAssertEqual(destination.createdDirectories.count, count)
        XCTAssertEqual(Set(destination.createdDirectories.map(\.lastPathComponent)).count, count)
        XCTAssertEqual(destination.createdDirectories.first?.lastPathComponent, "d0")
        XCTAssertEqual(destination.createdDirectories.last?.lastPathComponent, "d19999")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).count, count)
        print("DIRECTORY PROMOTIONS: \(count), elapsed: \(elapsed)")
    }

    @MainActor
    func testDocumentReadsOnMainActorWhileSessionCanBeBuiltOffMain() async throws {
        let fixture = try Fixture("""
        with tarfile.open(p, 'w', format=tarfile.USTAR_FORMAT) as t:
            i = tarfile.TarInfo('background')
            i.size = 4
            t.addfile(i, io.BytesIO(b'data'))
        """, suffix: "tar")
        // 並行読み込みを許すと AppKit が @MainActor の initializer をバックグラウンドの
        // "NSDocumentController Opening" queue で呼んで trap する(実測、4135e04)。
        // 文書は main actor で作る。parser 自体(ArchiveSession)は非 main でも動く。
        XCTAssertFalse(ArchiveDocument.canConcurrentlyReadDocuments(ofType: "public.tar-archive"))
        XCTAssertFalse(ArchiveDocument.canConcurrentlyReadDocuments(ofType: "public.zip-archive"))
        let archive = fixture.archive
        let session = try await Task.detached {
            XCTAssertFalse(Thread.isMainThread)
            return try ArchiveSession(url: archive)
        }.value
        XCTAssertEqual(session.sourceURL, archive)
        let entries = await session.entries()
        XCTAssertEqual(entries.map(\.name), ["background"])
    }

    func testRestoredFileAndDirectoryPermissionsRespectProcessUmask() async throws {
        let fixture = try Fixture("""
        with zipfile.ZipFile(p, 'w') as z:
            for name, kind, mode in [('executable', stat.S_IFREG, 0o777),
                                      ('file', stat.S_IFREG, 0o666), ('dir/', stat.S_IFDIR, 0o777)]:
                i = zipfile.ZipInfo(name)
                i.create_system = 3
                i.external_attr = (kind | mode) << 16
                z.writestr(i, '' if name.endswith('/') else 'data')
        """)
        // open の mode は OS が umask を適用する。プロセスの値をテスト中に変更しない。
        let probe = open(fixture.parent.appendingPathComponent("mask-probe").path,
                         O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o777)
        XCTAssertGreaterThanOrEqual(probe, 0)
        guard probe >= 0 else { return }
        var original = stat()
        XCTAssertEqual(fstat(probe, &original), 0)
        close(probe)
        let allowed = original.st_mode & 0o777
        XCTAssertEqual(allowed & 0o022, 0, "この回帰テストは通常の umask（022 等）で実行する")
        let result = try await fixture.extract()
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        for (name, declared) in [("executable", mode_t(0o777)), ("file", mode_t(0o666)), ("dir", mode_t(0o777))] {
            var info = stat()
            XCTAssertEqual(lstat(fixture.destination.appendingPathComponent(name).path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, declared & allowed, name)
            XCTAssertEqual(info.st_mode & 0o022, 0, name)
        }
    }


    @MainActor func testUnsafeTopLevelSelectionsReportEachEntryAndStillExtractSafeFiles() async throws {
        let fixture = try ScenarioFixture(script: """
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('..', b'bad file')
            z.writestr('../escape.txt', b'bad child')
            z.writestr('ok.txt', b'good')
        """)
        let session = try ArchiveSession(url: fixture.archive), base = await session.entries()
        defer { Task { await session.close() } }
        for deferred in [false, true] {
            if deferred {
                session.setPendingReadSnapshot(try .init(base: base, generation: session.generation, changes: .init(), staging: nil, nameSyntax: .init(session.reservationFormat)))
            }
            let tree = EntryNode.tree(from: base)
            let payloads = ArchiveEntryPayload.payloads(for: tree.children, session: session, generation: session.generation)
            let output = try fixture.folder(deferred ? "deferred" : "immediate")
            let result = try await ExtractionService.extract(payloads, from: session, to: output, progress: Progress())
            XCTAssertEqual(Set(result.failures.compactMap(\.entryIndex)), [0, 1])
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("ok.txt")), Data("good".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("escape.txt").path))
            let copied = Mutex(0)
            do {
                _ = try await ArchiveCopyOut.prepare(payloads, from: session, progress: Progress(),
                    temporaryDirectory: .init(root: fixture.root.appendingPathComponent(deferred ? "copy-deferred" : "copy-immediate")),
                    didProcess: { _ in copied.withLock { $0 += 1 } })
                XCTFail("Unsafe entries must be reported")
            } catch { XCTAssertEqual(copied.withLock { $0 }, 3) }
        }
        var preferences = ArchivePreferences()
        preferences.folderPolicy = .never
        let batch = ArchiveBatchExtractor(preferences: preferences, passwordPrompt: { _, _ in throw CancellationError() }, reveal: { _ in })
        let processed = Mutex(0)
        let report = await batch.run(archives: [fixture.archive], base: try fixture.folder("batch"), progress: Progress(),
            didProcess: { _ in processed.withLock { $0 += 1 } })
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertEqual(processed.withLock { $0 }, 3)
    }
}


extension ExtractionTests {
    func testExtremePAXModificationTimesPreserveVerifiedPayloads() async throws {
        let fixture = try ArchiveTestDirectory(), archive = fixture.url.appendingPathComponent("extreme.tar")
        let output = fixture.url.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let members = [("future.txt", "10000000000000000000", Data("future".utf8)),
                       ("past.txt", "-10000000000000000000", Data("past".utf8))]
        try ReleaseReviewFixtures.paxTar(members).write(to: archive)
        let session = try ArchiveSession(url: archive)
        let entries = await session.entries()
        XCTAssertEqual(entries.count, 2)
        let result = try await ExtractionService.extract(.init(entries: entries), from: session, to: output)
        await session.close()
        XCTAssertTrue(result.failures.isEmpty, "Extreme mtime must not discard verified files: \(result.failures)")
        for (name, _, bytes) in members {
            let url = output.appendingPathComponent(name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), name)
            XCTAssertEqual(try? Data(contentsOf: url), bytes)
            var info = stat()
            XCTAssertEqual(lstat(url.path, &info), 0)
            XCTAssertGreaterThanOrEqual(info.st_mtimespec.tv_sec, -9_223_372_036)
            XCTAssertLessThanOrEqual(info.st_mtimespec.tv_sec, 9_223_372_036)
        }
    }

    func testMissingZIPPermissionsUsePlatformDefaultsForFilesAndDirectories() async throws {
        let fixture = try ArchiveTestDirectory(), archive = fixture.url.appendingPathComponent("dos.zip")
        let output = fixture.url.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try ReleaseReviewFixtures.zip([("docs/readme.txt", Data("read me".utf8)),
                                       ("explicit/", Data()), ("explicit/implicit/child", Data())]).write(to: archive)
        let session = try ArchiveSession(url: archive), entries = await session.entries()
        XCTAssertEqual(entries.count, 3)
        for entry in entries { XCTAssertNil(entry.posixPermissions, entry.name) }
        let result = try await ExtractionService.extract(.init(entries: entries), from: session, to: output)
        await session.close()
        XCTAssertTrue(result.failures.isEmpty, "\(result.failures)")
        for (name, mode) in [("docs", mode_t(0o777)), ("docs/readme.txt", 0o666),
                             ("explicit", 0o777), ("explicit/implicit", 0o777)] {
            var info = stat()
            XCTAssertEqual(lstat(output.appendingPathComponent(name).path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, mode & ~ExtractionPermissions.processMask, name)
        }
    }

    func testFailureReportIsBoundedForTwoThousandUnwritableEntries() async throws {
        let fixture = try ArchiveTestDirectory(), archive = fixture.url.appendingPathComponent("many.zip")
        let output = fixture.url.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        try ReleaseReviewFixtures.zip((0..<2000).map { ("file\($0)", Data()) }).write(to: archive)
        XCTAssertEqual(chmod(output.path, 0o500), 0)
        defer { chmod(output.path, 0o700) }
        let session = try ArchiveSession(url: archive)
        let result = try await ExtractionService.extract(.init(entries: await session.entries()), from: session, to: output)
        await session.close()
        XCTAssertEqual(result.failures.count, 2000)
        XCTAssertThrowsError(try ArchiveCopyOut.check(result)) { error in
            let description = String(describing: error)
            XCTAssertLessThanOrEqual(description.components(separatedBy: "\n").count, 22,
                                     "Failure reports must be bounded")
            // 先頭 20 件は名前付きで列挙し、残りは件数で示す（ArchiveFailureReport.displayedLineLimit）。
            XCTAssertTrue(description.contains("file0:"), "The first failures keep their names")
            XCTAssertTrue(description.contains((2000 - ArchiveFailureReport.displayedLineLimit).formatted()),
                          "Failure report must state the omitted count")
        }
    }
}


extension ExtractionTests {
    func testFailureReportBoundsDistinctReasonsAndEmbeddedNewlines() {
        var result = ExtractionResult()
        result.failures = (0..<2000).map {
            .init(entryIndex: $0, name: "file\($0)\nspoof", reason: "reason\($0)\r\ndetail")
        }
        XCTAssertThrowsError(try ArchiveCopyOut.check(result)) { error in
            let text = String(describing: error)
            XCTAssertLessThanOrEqual(text.components(separatedBy: .newlines).count, 22)
            XCTAssertTrue(text.contains("reason0"))
            XCTAssertFalse(text.contains("reason1999"))
        }
    }
}
