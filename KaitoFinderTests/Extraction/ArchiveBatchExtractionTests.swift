import Darwin
import Foundation
import GyoshukuKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 複数の書庫の一括展開（ArchiveBatchExtractor・ArchiveBatchPlan）の展開先フォルダの規則、パスワードの問い合わせと記憶、
/// 失敗の切り離し、展開後のゴミ箱と Finder での表示、取り消しを確かめる。書庫は ExternalTool と SplitArchiveFixture で
/// ArchiveTestDirectory に作り、進行中の処理は ScenarioGate で止める。
nonisolated final class ArchiveBatchExtractionTests: XCTestCase {
    private final class Fixture {
        let directory: ArchiveTestDirectory
        let password = "batch-fixture-password"
        let secret = Data((0..<8192).map { UInt8(truncatingIfNeeded: $0) }) + Data("秘密\0\n".utf8)

        init() throws { directory = try ArchiveTestDirectory() }

        func folder(_ name: String) throws -> URL {
            let url = directory.url.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }

        func archive(_ name: String, files: [String: Data], format: GyoshukuKit.ArchiveFormat = .zip,
                     parent: URL? = nil) throws -> URL {
            let inputs = try folder("inputs-" + UUID().uuidString)
            for (path, data) in files {
                let file = inputs.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: file)
            }
            let names = Set(files.keys.map { String($0.split(separator: "/")[0]) }).sorted()
            let destination = (parent ?? directory.url).appendingPathComponent(name)
            return try ArchiveCreationTransaction.run(plan: ArchiveCreationPlan(
                sources: names.map { inputs.appendingPathComponent($0) }, destination: destination, format: format,
                options: WriterOptions(compressionMethod: .stored)), progress: Progress())
        }

        func encryptedArchive(_ name: String = "secret.zip", headers: Bool = false,
                              publicEntry: Bool = false) throws -> URL {
            let inputs = try folder("encrypted-" + UUID().uuidString)
            let source = inputs.appendingPathComponent("secret.bin")
            try secret.write(to: source)
            let archive = directory.url.appendingPathComponent(name)
            if headers {
                try directory.run(ExternalTool.sevenZip, ["a", "-bd", "-y", "-p" + password, "-mhe=on", archive.path, source.path])
            } else {
                if publicEntry {
                    let file = inputs.appendingPathComponent("public.txt")
                    try Data("public".utf8).write(to: file)
                    try directory.run(ExternalTool.zip, ["-q", "-j", archive.path, file.path])
                }
                try directory.run(ExternalTool.zip, ["-q", "-j", "-P", password, archive.path, source.path])
            }
            return archive
        }

        func corruptPayload() throws -> URL {
            let archive = try archive("bad-payload.zip", files: ["broken.txt": Data("damage this payload".utf8)])
            var bytes = try Data(contentsOf: archive)
            // 一覧は読めるまま、最初の無圧縮エントリのCRCだけを不一致にする。
            XCTAssertEqual(Array(bytes.prefix(4)), [0x50, 0x4b, 0x03, 0x04])
            let nameLength = Int(bytes[26]) | Int(bytes[27]) << 8
            let extraLength = Int(bytes[28]) | Int(bytes[29]) << 8
            bytes[30 + nameLength + extraLength] ^= 0xff
            try bytes.write(to: archive)
            return archive
        }
    }

    @MainActor private func extractor(_ policy: ArchivePreferences.FolderPolicy = .always) -> ArchiveBatchExtractor {
        ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: policy), passwordPrompt: { _, _ in
            XCTFail("暗号化していないアーカイブは入力を求めない")
            throw CancellationError()
        })
    }

    private func assertContents(_ root: URL, _ expected: [String: Data],
                                file: StaticString = #filePath, line: UInt = #line) throws {
        for (path, bytes) in expected {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), bytes, path, file: file, line: line)
        }
    }

    private func assertAbsent(_ url: URL, file: StaticString = #filePath, line: UInt = #line) {
        var info = stat()
        XCTAssertNotEqual(lstat(url.path, &info), 0, url.lastPathComponent, file: file, line: line)
        XCTAssertEqual(errno, ENOENT, file: file, line: line)
    }

    @MainActor func testSplitSevenZipBatchExtractionUsesGateAndExtractsEachSetOnce() async throws {
        let fixture = try SplitArchiveFixture(volumeCount: 3)
        let before = try fixture.volumes.map { try Data(contentsOf: $0) }
        let extractor = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .never),
            passwordPrompt: { _, _ in
                XCTFail("暗号化していないアーカイブは入力を求めない")
                throw CancellationError()
            }, reveal: { _ in })
        for (index, archives) in [[fixture.archive], [fixture.volumes[2], fixture.archive]].enumerated() {
            let destination = fixture.directory.url.appendingPathComponent("out\(index)")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            let progress = Progress()
            let report = await extractor.run(archives: archives, base: destination, progress: progress)
            XCTAssertFalse(report.cancelled)
            XCTAssertTrue(report.failures.isEmpty, report.failures.map(\.reason).description)
            XCTAssertEqual(report.extracted, [fixture.archive])
            XCTAssertEqual(progress.totalUnitCount, 1)
            try assertContents(destination, fixture.contents)
        }
        XCTAssertEqual(try fixture.volumes.map { try Data(contentsOf: $0) }, before)
    }

    func testDestinationFolderPoliciesForSingleAndMultipleTopLevelNames() throws {
        let directory = try ArchiveTestDirectory(), base = directory.url
        let archive = base.appendingPathComponent("photos.zip")
        let cases: [(ArchivePreferences.FolderPolicy, Set<String>, String?)] = [
            (.always, ["docs"], "photos"), (.always, ["x.txt", "y.txt"], "photos"),
            (.whenMultipleTopLevelItems, ["docs"], nil), (.whenMultipleTopLevelItems, ["x.txt", "y.txt"], "photos"),
            (.never, ["docs"], nil), (.never, ["x.txt", "y.txt"], nil),
            (.always, [], nil), (.whenMultipleTopLevelItems, [], nil), (.never, [], nil)
        ]
        for (policy, names, folder) in cases {
            let result = ArchiveBatchPlan.destinationFolder(for: archive, base: base, policy: policy,
                                                            topLevelNames: names, exists: { _ in false })
            XCTAssertEqual(result, folder.map { base.appendingPathComponent($0, isDirectory: true) } ?? base)
        }
    }

    func testDestinationFolderUsesFinderSuffixesAndPreservesExistingFolders() throws {
        let directory = try ArchiveTestDirectory(), base = directory.url, archive = base.appendingPathComponent("photos.zip")
        let first = base.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
        let sentinel = first.appendingPathComponent("keep.txt"), bytes = Data("keep".utf8)
        try bytes.write(to: sentinel)
        let second = ArchiveBatchPlan.destinationFolder(for: archive, base: base, policy: .always,
            topLevelNames: ["a"], exists: { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(second.lastPathComponent, "photos 2")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let third = ArchiveBatchPlan.destinationFolder(for: archive, base: base, policy: .whenMultipleTopLevelItems,
            topLevelNames: ["a", "b"], exists: { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(third.lastPathComponent, "photos 3")
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
    }

    func testArchiveStemStripsArchiveAndCompoundExtensionsAndKeepsPhotoExtension() throws {
        let directory = try ArchiveTestDirectory()
        for (name, stem) in [("sample.zip", "sample"), ("sample.tar.gz", "sample"), ("sample.7z", "sample"),
                             ("sample.lzh", "sample"), ("photo.jpg.zip", "photo.jpg"), ("sample.tgz", "sample"),
                             ("sample.TAR.GZ", "sample"), ("sample.tar.bz2", "sample"),
                             ("sample.cpio.gz", "sample"), ("sample.CPIO.ZST", "sample"),
                             ("sample.cpgz", "sample"), ("disc.cue", "disc"), ("disc.mdf", "disc")] {
            let archive = directory.url.appendingPathComponent(name)
            XCTAssertEqual(ArchiveCreationPlan.archiveStem(for: archive), stem)
            XCTAssertEqual(ArchiveCreationPlan.conversionName(for: archive, format: .sevenZip), stem + ".7z")
            XCTAssertEqual(ArchiveBatchPlan.destinationFolder(for: archive, base: directory.url, policy: .always,
                topLevelNames: ["file"], exists: { _ in false }).lastPathComponent, stem)
        }
    }

    @MainActor func testMixedZIPAndTarGzipBatchUsesEachArchiveFolderAndTopLevelShape() async throws {
        let fixture = try Fixture(), other = try fixture.folder("other")
        let a = ["docs/a.txt": Data("first\0日本語".utf8), "docs/b.bin": fixture.secret]
        let b = ["x.txt": Data("x".utf8), "y.txt": Data("y".utf8)]
        let c = ["images/photo.jpg": Data([0, 1, 254, 255])]
        let zipA = try fixture.archive("zipA.zip", files: a)
        let zipB = try fixture.archive("zipB.zip", files: b)
        let tgzC = try fixture.archive("tgzC.tar.gz", files: c, format: .tarGzip, parent: other)
        let archives = [zipA, zipB, tgzC], originals = try archives.map { try Data(contentsOf: $0) }
        let progress = Progress()
        let report = await extractor(.whenMultipleTopLevelItems).run(archives: archives, base: nil, progress: progress)
        XCTAssertEqual(report.extracted, archives)
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertFalse(report.cancelled)
        XCTAssertEqual(progress.totalUnitCount, 3)
        XCTAssertEqual(progress.completedUnitCount, 3)
        XCTAssertEqual(progress.fractionCompleted, 1)
        try assertContents(fixture.directory.url, a)
        try assertContents(fixture.directory.url.appendingPathComponent("zipB"), b)
        try assertContents(other, c)
        assertAbsent(fixture.directory.url.appendingPathComponent("zipA"))
        assertAbsent(other.appendingPathComponent("tgzC"))
        for (archive, bytes) in zip(archives, originals) { XCTAssertEqual(try Data(contentsOf: archive), bytes) }
    }

    @MainActor func testChosenBaseAlwaysCreatesUniqueFolderAndNeverUsesSourceFolder() async throws {
        let fixture = try Fixture(), base = try fixture.folder("chosen"), bytes = Data("contents".utf8)
        let archive = try fixture.archive("photos.zip", files: ["photo.jpg": bytes])
        let existing = base.appendingPathComponent("photos", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        try bytes.write(to: existing.appendingPathComponent("keep"))
        let report = await extractor().run(archives: [archive], base: base, progress: Progress())
        XCTAssertTrue(report.failures.isEmpty)
        try assertContents(base, ["photos/keep": bytes, "photos 2/photo.jpg": bytes])
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: base.appendingPathComponent("photos 2").path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.uint16Value & 0o777, 0o755 & ~ExtractionPermissions.processMask)
        assertAbsent(fixture.directory.url.appendingPathComponent("photo.jpg"))
    }

    @MainActor func testDefaultWrapperFolderInheritsArchiveQuarantine() async throws {
        let fixture = try Fixture(), base = try fixture.folder("chosen")
        let bytes = ["x.txt": Data("x".utf8), "y.txt": Data("y".utf8)]
        let quarantine = Data("0081;66df0000;KaitoFinderTests;".utf8)
        for (name, value) in [("marked.app", Optional(quarantine)), ("unmarked.app", nil)] {
            let archive = try fixture.archive(name + ".zip", files: bytes)
            try ExtractionQuarantine.apply(value, to: archive)
            let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(), passwordPrompt: { _, _ in
                XCTFail("暗号化していないアーカイブは入力を求めない")
                throw CancellationError()
            }, reveal: { _ in })
            let report = await engine.run(archives: [archive], base: base, progress: Progress())
            XCTAssertEqual(report.extracted, [archive])
            XCTAssertTrue(report.failures.isEmpty, report.failures.map(\.reason).description)
            let folder = base.appendingPathComponent(name, isDirectory: true)
            try assertContents(folder, bytes)
            XCTAssertEqual(try ExtractionQuarantine.read(from: folder), value, name)
        }
    }

    @MainActor func testNeverCreatesWrapperEvenWithMultipleTopLevelFiles() async throws {
        let fixture = try Fixture(), base = try fixture.folder("chosen")
        let bytes = ["x.txt": Data("x".utf8), "y.txt": fixture.secret]
        let archive = try fixture.archive("flat.zip", files: bytes)
        let report = await extractor(.never).run(archives: [archive], base: base, progress: Progress())
        XCTAssertEqual(report.extracted, [archive])
        XCTAssertTrue(report.failures.isEmpty)
        try assertContents(base, bytes)
        assertAbsent(base.appendingPathComponent("flat"))
    }

    @MainActor func testEncryptedZIPPromptsForItsURLAndExtractsExactBytes() async throws {
        let fixture = try Fixture(), archive = try fixture.encryptedArchive(publicEntry: true)
        let next = try fixture.archive("next.zip", files: ["next.txt": Data("next".utf8)])
        var requested: [URL] = [], challenges: [ArchivePasswordChallenge] = []
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always), passwordPrompt: { url, challenge in
            XCTAssertTrue(Thread.isMainThread)
            requested.append(url)
            challenges.append(challenge)
            return fixture.password
        })
        let report = await engine.run(archives: [archive, next], base: nil, progress: Progress())
        XCTAssertEqual(report.extracted, [archive, next])
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(requested, [archive])
        XCTAssertEqual(challenges, [.required])
        try assertContents(fixture.directory.url.appendingPathComponent("secret"),
                           ["secret.bin": fixture.secret, "public.txt": Data("public".utf8)])
        try assertContents(fixture.directory.url.appendingPathComponent("next"), ["next.txt": Data("next".utf8)])
    }

    @MainActor func testEncryptedZIPWrongThenRightPasswordRetriesTwice() async throws {
        let fixture = try Fixture(), archive = try fixture.encryptedArchive()
        let next = try fixture.archive("next.zip", files: ["next.txt": Data("next".utf8)])
        var requested: [URL] = [], challenges: [ArchivePasswordChallenge] = []
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always), passwordPrompt: { url, challenge in
            requested.append(url)
            challenges.append(challenge)
            return challenges.count == 1 ? "incorrect" : fixture.password
        })
        let report = await engine.run(archives: [archive, next], base: nil, progress: Progress())
        XCTAssertEqual(report.extracted, [archive, next])
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(requested, [archive, archive])
        XCTAssertEqual(challenges, [.required, .incorrect])
        try assertContents(fixture.directory.url.appendingPathComponent("secret"), ["secret.bin": fixture.secret])
        try assertContents(fixture.directory.url.appendingPathComponent("next"), ["next.txt": Data("next".utf8)])
    }

    @MainActor func testPasswordPromptCancellationSkipsOnlyThatArchiveAndRemovesEmptyFolder() async throws {
        let fixture = try Fixture(), encrypted = try fixture.encryptedArchive(publicEntry: true)
        let bytes = Data("next archive".utf8), next = try fixture.archive("next.zip", files: ["next.txt": bytes])
        var requested: [URL] = []
        let progress = Progress()
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always), passwordPrompt: { url, _ in
            requested.append(url)
            throw CancellationError()
        })
        let report = await engine.run(archives: [encrypted, next], base: nil, progress: progress)
        XCTAssertEqual(requested, [encrypted])
        XCTAssertFalse(report.cancelled)
        XCTAssertEqual(report.extracted, [next])
        XCTAssertEqual(report.failures.map(\.archive), [encrypted])
        XCTAssertTrue(try XCTUnwrap(report.failures.first).reason.contains(String(localized: "キャンセル")))
        assertAbsent(fixture.directory.url.appendingPathComponent("secret"))
        try assertContents(fixture.directory.url.appendingPathComponent("next"), ["next.txt": bytes])
        XCTAssertEqual(progress.completedUnitCount, 2)
    }

    @MainActor func testRememberedPasswordExtractsWithoutPrompting() async throws {
        let fixture = try Fixture(), archive = try fixture.encryptedArchive(), password = fixture.password
        let requested = Mutex<[URL]>([])
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always), passwordPrompt: { _, _ in
            XCTFail("記憶した正しいパスワードでは入力を求めない")
            throw CancellationError()
        }, rememberedPassword: { url in
            requested.withLock { $0.append(url) }
            return password
        })
        let report = await engine.run(archives: [archive], base: nil, progress: Progress())
        XCTAssertEqual(requested.withLock { $0 }, [archive])
        XCTAssertEqual(report.extracted, [archive])
        XCTAssertTrue(report.failures.isEmpty)
        try assertContents(fixture.directory.url.appendingPathComponent("secret"), ["secret.bin": fixture.secret])
    }

    @MainActor func testIncorrectRememberedPasswordFallsBackToPrompt() async throws {
        let fixture = try Fixture(), archive = try fixture.encryptedArchive()
        var challenges: [ArchivePasswordChallenge] = []
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always), passwordPrompt: { _, challenge in
            challenges.append(challenge)
            return fixture.password
        }, rememberedPassword: { _ in "incorrect remembered value" })
        let report = await engine.run(archives: [archive], base: nil, progress: Progress())
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(challenges, [.incorrect])
        try assertContents(fixture.directory.url.appendingPathComponent("secret"), ["secret.bin": fixture.secret])
    }

    @MainActor func testEncryptedSevenZipHeadersRetryAtOpenAndRememberedPasswordWorks() async throws {
        let fixture = try Fixture(), archive = try fixture.encryptedArchive("locked.7z", headers: true)
        var challenges: [ArchivePasswordChallenge] = [], requested: [URL] = []
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always), passwordPrompt: { url, challenge in
            requested.append(url)
            challenges.append(challenge)
            return challenges.count == 1 ? "incorrect" : fixture.password
        })
        let report = await engine.run(archives: [archive], base: nil, progress: Progress())
        XCTAssertEqual(report.extracted, [archive])
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(requested, [archive, archive])
        XCTAssertEqual(challenges, [.required, .incorrect])
        try assertContents(fixture.directory.url.appendingPathComponent("locked"), ["secret.bin": fixture.secret])
        let password = fixture.password
        let remembered = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always), passwordPrompt: { _, _ in
            XCTFail("ヘッダーの解除にも記憶したパスワードを使う")
            throw CancellationError()
        }, rememberedPassword: { _ in password })
        let repeated = await remembered.run(archives: [archive], base: nil, progress: Progress())
        XCTAssertTrue(repeated.failures.isEmpty)
        try assertContents(fixture.directory.url.appendingPathComponent("locked 2"), ["secret.bin": fixture.secret])
    }

    @MainActor func testCorruptHeaderAndPayloadFailuresAreIsolatedAndEmptyFolderIsRemoved() async throws {
        let fixture = try Fixture(), bytes = Data("complete".utf8)
        let first = try fixture.archive("first.zip", files: ["first.txt": bytes])
        let badHeader = fixture.directory.url.appendingPathComponent("bad-header.zip")
        try Data("not an archive".utf8).write(to: badHeader)
        let badPayload = try fixture.corruptPayload(), last = try fixture.archive("last.zip", files: ["last.txt": bytes])
        let report = await extractor().run(archives: [first, badHeader, badPayload, last], base: nil, progress: Progress())
        XCTAssertEqual(report.extracted, [first, last])
        XCTAssertEqual(report.failures.map(\.archive), [badHeader, badPayload])
        XCTAssertTrue(report.failures.allSatisfy { !$0.reason.isEmpty })
        XCTAssertFalse(report.cancelled)
        try assertContents(fixture.directory.url, ["first/first.txt": bytes, "last/last.txt": bytes])
        assertAbsent(fixture.directory.url.appendingPathComponent("bad-header"))
        assertAbsent(fixture.directory.url.appendingPathComponent("bad-payload"))
    }

    @MainActor func testTrashRunsOnceForEachSuccessfulArchiveAndNeverForFailures() async throws {
        let fixture = try Fixture(), bytes = Data("data".utf8)
        let first = try fixture.archive("first.zip", files: ["a": bytes]), bad = try fixture.corruptPayload()
        let last = try fixture.archive("last.zip", files: ["b": bytes]), trashed = Mutex<[URL]>([])
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always, trashesArchiveAfterExtraction: true),
            passwordPrompt: { _, _ in throw CancellationError() }, trash: { url in trashed.withLock { $0.append(url) } })
        let report = await engine.run(archives: [first, bad, last], base: nil, progress: Progress())
        XCTAssertEqual(trashed.withLock { $0 }, [first, last])
        XCTAssertEqual(report.extracted, [first, last])
        XCTAssertEqual(report.failures.map(\.archive), [bad])
        try assertContents(fixture.directory.url, ["first/a": bytes, "last/b": bytes])
    }

    @MainActor func testTrashFailureIsReportedButExtractionAndFollowingArchiveAreKept() async throws {
        let fixture = try Fixture(), bytes = Data("retained".utf8)
        let first = try fixture.archive("first.zip", files: ["a": bytes])
        let next = try fixture.archive("next.zip", files: ["b": bytes]), trashed = Mutex<[URL]>([])
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always, trashesArchiveAfterExtraction: true),
            passwordPrompt: { _, _ in throw CancellationError() }, trash: { url in
                trashed.withLock { $0.append(url) }
                if url == first { throw CocoaError(.fileWriteNoPermission) }
            })
        let report = await engine.run(archives: [first, next], base: nil, progress: Progress())
        XCTAssertEqual(trashed.withLock { $0 }, [first, next])
        XCTAssertEqual(report.extracted, [first, next])
        XCTAssertEqual(report.failures.map(\.archive), [first])
        XCTAssertFalse(try XCTUnwrap(report.failures.first).reason.isEmpty)
        try assertContents(fixture.directory.url, ["first/a": bytes, "next/b": bytes])
    }

    @MainActor func testTrashChecksArchiveIdentityAfterExtraction() async throws {
        for replacesArchive in [false, true] {
            let fixture = try Fixture(), bytes = Data("original contents".utf8)
            let archive = try fixture.archive("original.zip", files: ["a.txt": bytes, "b.txt": bytes])
            let replacement = try fixture.archive("replacement.zip", files: ["replacement.txt": Data("new contents".utf8)])
            let replacementBytes = try Data(contentsOf: replacement)
            let base = try fixture.folder("out"), firstOutput = base.appendingPathComponent("original/a.txt")
            let gate = ScenarioGate(), progress = Progress(), trashed = Mutex<[URL]>([])
            let observation = progress.observe(\.fractionCompleted, options: [.new]) { _, _ in
                if FileManager.default.fileExists(atPath: firstOutput.path) { gate.pauseOnce() }
            }
            defer { gate.release(); observation.invalidate() }
            let engine = ArchiveBatchExtractor(
                preferences: ArchivePreferences(folderPolicy: .always, trashesArchiveAfterExtraction: true),
                passwordPrompt: { _, _ in XCTFail("入力は不要"); throw CancellationError() },
                trash: { url in trashed.withLock { $0.append(url) } })
            let task = Task { await engine.run(archives: [archive], base: base, progress: progress) }
            addTeardownBlock { task.cancel(); gate.release(); _ = await task.value }
            try await scenarioWait { gate.isEntered }
            if replacesArchive { XCTAssertEqual(rename(replacement.path, archive.path), 0) }
            gate.release()
            let report = await task.value
            XCTAssertFalse(report.cancelled)
            XCTAssertEqual(report.extracted, [archive])
            XCTAssertEqual(trashed.withLock { $0 }, replacesArchive ? [] : [archive])
            if replacesArchive {
                XCTAssertEqual(report.failures.map(\.archive), [archive])
                XCTAssertEqual(report.failures.map(\.reason),
                    [String(localized: "展開中にアーカイブが変更されたため、ゴミ箱に入れませんでした。")])
                XCTAssertEqual(try Data(contentsOf: archive), replacementBytes)
            } else { XCTAssertTrue(report.failures.isEmpty) }
            try assertContents(base, ["original/a.txt": bytes, "original/b.txt": bytes])
        }
    }

    @MainActor func testSplitExtractionMovesEveryVolumeToTrash() async throws {
        let fixture = try SplitArchiveFixture(), trashed = Mutex<[URL]>([])
        let base = fixture.directory.url.appendingPathComponent("out", isDirectory: true)
        let trash = fixture.directory.url.appendingPathComponent("trash", isDirectory: true)
        for folder in [base, trash] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let originals = try fixture.volumes.map { try Data(contentsOf: $0) }
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .never, trashesArchiveAfterExtraction: true),
            passwordPrompt: { _, _ in throw CancellationError() }, trash: { url in
                trashed.withLock { $0.append(url) }
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            })
        let report = await engine.run(archives: [fixture.archive], base: base, progress: Progress())
        XCTAssertEqual(report.extracted, [fixture.archive])
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(trashed.withLock { $0 }, fixture.volumes)
        try assertContents(base, fixture.contents)
        for (volume, bytes) in zip(fixture.volumes, originals) {
            assertAbsent(volume)
            XCTAssertEqual(try Data(contentsOf: trash.appendingPathComponent(volume.lastPathComponent)), bytes)
        }
    }

    @MainActor func testSplitTrashStopsOnFirstFailureAndKeepsRemainingVolumes() async throws {
        let fixture = try SplitArchiveFixture(), attempted = Mutex<[URL]>([])
        let base = fixture.directory.url.appendingPathComponent("out", isDirectory: true)
        let trash = fixture.directory.url.appendingPathComponent("trash", isDirectory: true)
        for folder in [base, trash] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .never, trashesArchiveAfterExtraction: true),
            passwordPrompt: { _, _ in throw CancellationError() }, trash: { url in
                attempted.withLock { $0.append(url) }
                if url == fixture.volumes[1] { throw CocoaError(.fileWriteNoPermission) }
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            })
        let report = await engine.run(archives: [fixture.archive], base: base, progress: Progress())
        XCTAssertEqual(report.extracted, [fixture.archive])
        XCTAssertEqual(report.failures.map(\.archive), [fixture.archive])
        XCTAssertEqual(attempted.withLock { $0 }, Array(fixture.volumes.prefix(2)))
        assertAbsent(fixture.volumes[0])
        for volume in fixture.volumes.dropFirst() { XCTAssertTrue(FileManager.default.fileExists(atPath: volume.path)) }
        try assertContents(base, fixture.contents)
    }

    @MainActor func testSplitTrashRefusesAllVolumesIfAnyVolumeChangesDuringExtraction() async throws {
        for mutation in 0..<4 {
            let fixture = try SplitArchiveFixture(.tar), trashed = Mutex<[URL]>([])
            let base = fixture.directory.url.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
            let firstOutput = base.appendingPathComponent("file0.txt")
            let gate = ScenarioGate(), progress = Progress()
            let observation = progress.observe(\.fractionCompleted, options: [.new]) { _, _ in
                if FileManager.default.fileExists(atPath: firstOutput.path) { gate.pauseOnce() }
            }
            defer { gate.release(); observation.invalidate() }
            let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .never, trashesArchiveAfterExtraction: true),
                passwordPrompt: { _, _ in throw CancellationError() }, trash: { url in trashed.withLock { $0.append(url) } })
            let task = Task { await engine.run(archives: [fixture.archive], base: base, progress: progress) }
            addTeardownBlock { task.cancel(); gate.release(); _ = await task.value }
            try await scenarioWait { gate.isEntered }
            switch mutation {
            case 0: try SplitArchiveFixture.touch(fixture.volumes[2])
            case 1: try SplitArchiveFixture.replace(fixture.volumes[1])
            case 2: try Data().write(to: fixture.nextVolume)
            default: try FileManager.default.removeItem(at: fixture.volumes[1])
            }
            gate.release()
            let report = await task.value
            XCTAssertFalse(report.cancelled)
            XCTAssertEqual(report.extracted, [fixture.archive])
            XCTAssertTrue(trashed.withLock { $0.isEmpty })
            XCTAssertEqual(report.failures.map(\.reason),
                           [String(localized: "展開中にアーカイブが変更されたため、ゴミ箱に入れませんでした。")])
            try assertContents(base, fixture.contents)
        }
    }

    @MainActor func testCancelProgressFromSecondPasswordPromptStopsBatchWithoutPartialOutput() async throws {
        let fixture = try Fixture(), bytes = Data("first complete".utf8)
        let first = try fixture.archive("first.zip", files: ["a": bytes]), second = try fixture.encryptedArchive(publicEntry: true)
        let last = try fixture.archive("last.zip", files: ["b": bytes]), progress = Progress()
        var requested: [URL] = []
        let trashed = Mutex<[URL]>([])
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always, trashesArchiveAfterExtraction: true),
            passwordPrompt: { url, _ in requested.append(url); progress.cancel(); return fixture.password },
            trash: { url in trashed.withLock { $0.append(url) } })
        let report = await engine.run(archives: [first, second, last], base: nil, progress: progress)
        XCTAssertTrue(report.cancelled)
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(report.extracted, [first])
        XCTAssertEqual(requested, [second])
        XCTAssertEqual(trashed.withLock { $0 }, [first])
        try assertContents(fixture.directory.url, ["first/a": bytes])
        assertAbsent(fixture.directory.url.appendingPathComponent("secret"))
        assertAbsent(fixture.directory.url.appendingPathComponent("last"))
    }

    @MainActor func testCancellationDuringWritingRemovesOnlyCurrentArchiveOutput() async throws {
        for policy in [ArchivePreferences.FolderPolicy.always, .never] {
            let fixture = try Fixture(), bytes = Data("complete".utf8), base = try fixture.folder("out")
            let first = try fixture.archive("first.zip", files: ["first.txt": bytes])
            let middle = try fixture.archive("middle.zip", files: Dictionary(uniqueKeysWithValues:
                (0..<12).map { ((policy == .always ? "sub/" : "") + "part-\($0).txt", bytes) }))
            let last = try fixture.archive("last.zip", files: ["last.txt": bytes])
            try bytes.write(to: base.appendingPathComponent("sentinel"))
            let progress = Progress(), interrupted = Mutex(false)
            // 子の進捗通知中に同期的に止め、完了済みの葉がある途中の状態を確実に作る。
            let observation = progress.observe(\.fractionCompleted, options: [.new]) { value, _ in
                if !value.isCancelled && value.fractionCompleted > 0.45 && value.fractionCompleted < 0.65 {
                    interrupted.withLock { $0 = true }
                    value.cancel()
                }
            }
            let report = await extractor(policy).run(archives: [first, middle, last], base: base, progress: progress)
            observation.invalidate()
            XCTAssertTrue(interrupted.withLock { $0 })
            XCTAssertTrue(report.cancelled)
            XCTAssertEqual(report.extracted, [first])
            XCTAssertTrue(report.failures.isEmpty)
            let firstPath = policy == .always ? "first/first.txt" : "first.txt"
            try assertContents(base, [firstPath: bytes, "sentinel": bytes])
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: base.path)),
                           [policy == .always ? "first" : "first.txt", "sentinel"])
        }
    }

    @MainActor func testCancellationPreservesFilesOutsideReplacedOutputParent() async throws {
        let fixture = try Fixture(), bytes = Data("extracted contents".utf8)
        let archive = try fixture.archive("original.zip", files: ["sub/a.txt": bytes, "z.txt": bytes])
        let base = try fixture.folder("out"), outside = try fixture.folder("outside")
        let outsideBytes = Data("existing outside contents".utf8), outsideFile = outside.appendingPathComponent("a.txt")
        try outsideBytes.write(to: outsideFile)
        let sub = base.appendingPathComponent("sub"), firstOutput = sub.appendingPathComponent("a.txt")
        let retained = fixture.directory.url.appendingPathComponent("retained-sub")
        let gate = ScenarioGate(), progress = Progress()
        defer { gate.release() }
        let engine = extractor(.never)
        let task = Task {
            await engine.run(archives: [archive], base: base, progress: progress, didProcess: { _ in
                // 書込み中のバイト通知ではなく、最初のファイルの完了後に親を差し替える。
                if FileManager.default.fileExists(atPath: firstOutput.path) { gate.pauseOnce() }
            })
        }
        addTeardownBlock { task.cancel(); gate.release(); _ = await task.value }
        try await scenarioWait { gate.isEntered }
        XCTAssertEqual(try Data(contentsOf: firstOutput), bytes)
        try FileManager.default.moveItem(at: sub, to: retained)
        try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: outside)
        progress.cancel()
        gate.release()
        let report = await task.value
        XCTAssertTrue(report.cancelled)
        XCTAssertTrue(report.extracted.isEmpty)
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: outsideFile), outsideBytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: sub.path), outside.path)
        XCTAssertEqual(try Data(contentsOf: retained.appendingPathComponent("a.txt")), bytes)
        assertAbsent(base.appendingPathComponent("z.txt"))
    }

    @MainActor func testMidFileCancellationRemovesPartialFileWithoutTouchingReplacedOutputParent() async throws {
        let fixture = try Fixture(), bytes = Data(repeating: 0x61, count: 4 * 1024 * 1024)
        let archive = try fixture.archive("original.zip", files: ["sub/a.txt": bytes, "z.txt": Data("later".utf8)])
        let base = try fixture.folder("out"), outside = try fixture.folder("outside")
        let outsideBytes = Data("existing outside contents".utf8), outsideFile = outside.appendingPathComponent("a.txt")
        try outsideBytes.write(to: outsideFile)
        let sub = base.appendingPathComponent("sub"), firstOutput = sub.appendingPathComponent("a.txt")
        let retained = fixture.directory.url.appendingPathComponent("retained-sub")
        let gate = ScenarioGate(), progress = Progress(), completedFirstFile = Mutex(false)
        defer { gate.release() }
        let engine = extractor(.never)
        let task = Task {
            await engine.run(archives: [archive], base: base, progress: progress,
                didWrite: { _ in gate.pauseOnce() }, didProcess: { _ in
                    if FileManager.default.fileExists(atPath: firstOutput.path) {
                        completedFirstFile.withLock { $0 = true }
                    }
                })
        }
        addTeardownBlock { task.cancel(); gate.release(); _ = await task.value }
        try await scenarioWait { gate.isEntered }
        let partial = try Data(contentsOf: firstOutput)
        XCTAssertGreaterThan(partial.count, 0)
        XCTAssertLessThan(partial.count, bytes.count)
        XCTAssertEqual(partial, bytes.prefix(partial.count))
        XCTAssertFalse(completedFirstFile.withLock { $0 })
        try FileManager.default.moveItem(at: sub, to: retained)
        try FileManager.default.createSymbolicLink(at: sub, withDestinationURL: outside)
        progress.cancel()
        gate.release()
        let report = await task.value
        XCTAssertTrue(report.cancelled)
        XCTAssertTrue(report.extracted.isEmpty)
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertFalse(completedFirstFile.withLock { $0 })
        XCTAssertEqual(try Data(contentsOf: outsideFile), outsideBytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["a.txt"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: sub.path), outside.path)
        assertAbsent(retained.appendingPathComponent("a.txt"))
        assertAbsent(base.appendingPathComponent("z.txt"))
    }

    @MainActor func testEmptyBatchAndPrecancelledProgressDoNotPromptOrTrash() async throws {
        let fixture = try Fixture(), archive = try fixture.encryptedArchive()
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(trashesArchiveAfterExtraction: true),
            passwordPrompt: { _, _ in XCTFail("入力は不要"); throw CancellationError() },
            rememberedPassword: { _ in XCTFail("原本を開く前に停止する"); return nil },
            trash: { _ in XCTFail("原本は移動しない") })
        let empty = await engine.run(archives: [], base: nil, progress: Progress())
        XCTAssertTrue(empty.extracted.isEmpty)
        XCTAssertTrue(empty.failures.isEmpty)
        XCTAssertFalse(empty.cancelled)
        let progress = Progress()
        progress.cancel()
        let cancelled = await engine.run(archives: [archive], base: nil, progress: progress)
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertTrue(cancelled.extracted.isEmpty)
        XCTAssertTrue(cancelled.failures.isEmpty)
        assertAbsent(fixture.directory.url.appendingPathComponent("secret"))
    }

    @MainActor func testRevealRunsOnceAfterBatchWithCreatedFoldersAndUnwrappedTopLevelItems() async throws {
        let fixture = try Fixture(), base = try fixture.folder("chosen"), bytes = Data("contents".utf8)
        let single = try fixture.archive("single.zip", files: ["docs/readme.txt": bytes])
        let multiple = try fixture.archive("multiple.zip", files: ["a.txt": bytes, "b.txt": bytes])
        let flat = try fixture.archive("flat.zip", files: ["photo.jpg": bytes])
        let existing = base.appendingPathComponent("multiple", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        let revealed = Mutex<[[URL]]>([])
        var current: [URL?] = []
        let progress = Progress()
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(revealsExtractedItemsInFinder: true),
            passwordPrompt: { _, _ in throw CancellationError() }, reveal: { urls in
                XCTAssertEqual(progress.completedUnitCount, progress.totalUnitCount)
                XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
                revealed.withLock { $0.append(urls) }
            }, currentArchive: { current.append($0) })
        let report = await engine.run(archives: [single, multiple, flat], base: base, progress: progress)
        XCTAssertEqual(report.extracted, [single, multiple, flat])
        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertEqual(revealed.withLock { $0 }, [[base.appendingPathComponent("docs", isDirectory: true),
            base.appendingPathComponent("multiple 2", isDirectory: true), base.appendingPathComponent("photo.jpg")]])
        XCTAssertEqual(current, [single, multiple, flat, nil])
    }

    @MainActor func testRevealIncludesSuccessfulOutputWhenTrashFailsAndExcludesExtractionFailures() async throws {
        let fixture = try Fixture(), bytes = Data("contents".utf8)
        let first = try fixture.archive("first.zip", files: ["a": bytes])
        let bad = try fixture.corruptPayload()
        let last = try fixture.archive("last.zip", files: ["b": bytes])
        let revealed = Mutex<[[URL]]>([])
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always,
            trashesArchiveAfterExtraction: true, revealsExtractedItemsInFinder: true),
            passwordPrompt: { _, _ in throw CancellationError() }, trash: { archive in
                if archive == first { throw CocoaError(.fileWriteNoPermission) }
            }, reveal: { urls in revealed.withLock { $0.append(urls) } })
        let report = await engine.run(archives: [first, bad, last], base: nil, progress: Progress())
        XCTAssertEqual(report.extracted, [first, last])
        XCTAssertEqual(report.failures.map(\.archive), [first, bad])
        XCTAssertEqual(revealed.withLock { $0 }, [[fixture.directory.url.appendingPathComponent("first", isDirectory: true),
            fixture.directory.url.appendingPathComponent("last", isDirectory: true)]])
    }

    @MainActor func testRevealNeverPolicySelectsAllTopLevelItemsAndDefaultPreferenceDoesNotReveal() async throws {
        let fixture = try Fixture(), bytes = Data("contents".utf8)
        let archive = try fixture.archive("flat.zip", files: ["a.txt": bytes, "nested/b.txt": bytes])
        let revealed = Mutex<[[URL]]>([])
        for enabled in [false, true] {
            let base = try fixture.folder(enabled ? "enabled" : "disabled")
            let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .never,
                revealsExtractedItemsInFinder: enabled), passwordPrompt: { _, _ in throw CancellationError() },
                reveal: { urls in revealed.withLock { $0.append(urls) } })
            let report = await engine.run(archives: [archive], base: base, progress: Progress())
            XCTAssertEqual(report.extracted, [archive])
            XCTAssertTrue(report.failures.isEmpty)
            let calls = revealed.withLock { $0 }
            if enabled {
                XCTAssertEqual(calls.count, 1)
                XCTAssertEqual(Set(try XCTUnwrap(calls.first)), [base.appendingPathComponent("a.txt"),
                    base.appendingPathComponent("nested", isDirectory: true)])
            } else { XCTAssertTrue(calls.isEmpty) }
        }
    }

    @MainActor func testRevealAfterCancellationContainsOnlyCompletedArchives() async throws {
        let fixture = try Fixture(), base = try fixture.folder("out"), bytes = Data("complete".utf8)
        let first = try fixture.archive("first.zip", files: ["first.txt": bytes])
        let cancelled = try fixture.encryptedArchive(publicEntry: true)
        let last = try fixture.archive("last.zip", files: ["last.txt": bytes])
        let revealed = Mutex<[[URL]]>([]), progress = Progress()
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(folderPolicy: .always,
            revealsExtractedItemsInFinder: true), passwordPrompt: { _, _ in progress.cancel(); throw CancellationError() },
            reveal: { urls in revealed.withLock { $0.append(urls) } })
        let report = await engine.run(archives: [first, cancelled, last], base: base, progress: progress)
        XCTAssertTrue(report.cancelled)
        XCTAssertEqual(report.extracted, [first])
        XCTAssertEqual(revealed.withLock { $0 }, [[base.appendingPathComponent("first", isDirectory: true)]])
        assertAbsent(base.appendingPathComponent("secret"))
        assertAbsent(base.appendingPathComponent("last"))
    }

    @MainActor func testRevealIsNotCalledForEmptyPrecancelledOrEntirelyFailedBatch() async throws {
        let fixture = try Fixture(), failed = try fixture.corruptPayload()
        let engine = ArchiveBatchExtractor(preferences: ArchivePreferences(revealsExtractedItemsInFinder: true),
            passwordPrompt: { _, _ in throw CancellationError() }, reveal: { _ in XCTFail("成功した出力がない場合はFinderを開かない") })
        let empty = await engine.run(archives: [], base: nil, progress: Progress())
        XCTAssertTrue(empty.extracted.isEmpty)
        let progress = Progress()
        progress.cancel()
        let cancelled = await engine.run(archives: [failed], base: nil, progress: progress)
        XCTAssertTrue(cancelled.cancelled)
        XCTAssertTrue(cancelled.extracted.isEmpty)
        let report = await engine.run(archives: [failed], base: nil, progress: Progress())
        XCTAssertTrue(report.extracted.isEmpty)
        XCTAssertEqual(report.failures.map(\.archive), [failed])
    }

}
