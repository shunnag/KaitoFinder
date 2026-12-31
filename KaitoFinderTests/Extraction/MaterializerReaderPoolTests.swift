import AppKit
import Foundation
import GyoshukuKit
@testable import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 一つの文書の項目を続けて実体化したとき（クイックルック・サイドバー・サムネイル・「開く」）に、どの順番で読んでも、項目ごとに
/// reader を作り直して読むのと同じ内容と失敗の理由になることを確かめる。
/// 書庫は GyoshukuKit の writer で作り、ほかの形式は KaitoKit の Fixtures（TestPaths.kaitoKitFixtures）を使う。どちらにもない形の
/// RAR は Fixtures/RAR に置く。
nonisolated final class MaterializerReaderPoolTests: XCTestCase {
    private enum Outcome: Equatable, CustomStringConvertible {
        case bytes(Data), failed(String)

        var description: String {
            switch self {
            case .bytes(let data): "\(data.count) bytes"
            case .failed(let reason): reason
            }
        }
    }

    /// 一つの書庫を開いた session と、その文書の EntryMaterializer。
    private final class Subject: Sendable {
        let directory: ArchiveTestDirectory
        let session: ArchiveSession
        let materializer: EntryMaterializer
        private let references: ExtractionTemporaryDirectory
        /// 項目を読むために開いた reader の数。
        var openCount: Int { materializer.readerOpenCount.withLock { $0 } }
        /// 項目を読んだ順番に並べた、使った reader の番号。
        var serials: [Int] { materializer.readerUses.withLock { $0.filter(\.began).map(\.serial) } }

        /// `readerIdleInterval` の既定は、遅い環境でもテストの途中で reader を手放さない長さにする。
        init(_ archive: URL, in directory: ArchiveTestDirectory, password: String? = nil, maximumIdleReaders: Int = 2,
             readerIdleInterval: Duration = .seconds(600)) throws {
            self.directory = directory
            session = try ArchiveSession(url: archive, password: password)
            materializer = EntryMaterializer(session: session,
                temporaryDirectory: .init(root: directory.url.appendingPathComponent("preview")),
                maximumIdleReaders: maximumIdleReaders, readerIdleInterval: readerIdleInterval)
            references = .init(root: directory.url.appendingPathComponent("reference"))
        }

        /// 今の世代の、プレビューできる項目。
        func payloads() async -> [ArchiveEntryPayload] {
            let snapshot = await session.snapshot()
            return snapshot.entries.filter { EntryReadCapability(entry: $0, isDirectory: false, format: session.format).canPreview }.map {
                ArchiveEntryPayload(archiveURL: session.sourceURL, generation: snapshot.generation,
                                    entryIndex: $0.index, path: $0.name, isDirectory: false)
            }
        }

        func payload(_ name: String) async throws -> ArchiveEntryPayload {
            let payloads = await payloads()
            return try XCTUnwrap(payloads.first { $0.path == name }, name)
        }

        func materialized(_ payload: ArchiveEntryPayload, didWrite: (@Sendable (Int) -> Void)? = nil) async -> Outcome {
            do {
                let url = try await materializer.materialize(payload, progress: Progress(), didWrite: didWrite)
                let data = try Data(contentsOf: url)
                await EntryMaterializer.discard(url)
                return .bytes(data)
            } catch { return .failed(String(describing: error)) }
        }

        /// 同じ reader を、二つの読み取りが同時に使わなかったこと。
        func assertExclusiveUse(file: StaticString = #filePath, line: UInt = #line) {
            var active = Set<ObjectIdentifier>()
            for use in materializer.readerUses.withLock({ $0 }) {
                if use.began { XCTAssertTrue(active.insert(use.reader).inserted, "\(use)", file: file, line: line) }
                else { XCTAssertNotNil(active.remove(use.reader), "\(use)", file: file, line: line) }
            }
            XCTAssertTrue(active.isEmpty, "\(active)", file: file, line: line)
        }

        /// 新しい reader を作って、同じ項目を同じ条件で読む。
        func fresh(_ payload: ArchiveEntryPayload, didWrite: (@Sendable (Int) -> Void)? = nil) async throws -> Outcome {
            let url = try references.create().appendingPathComponent("item")
            do {
                try ArchiveCopyOut.check(try await ExtractionService.extract([payload], from: session, to: url,
                    progress: Progress(), promisedItem: payload, readOnly: true, didWrite: didWrite))
            } catch { return .failed(String(describing: error)) }
            defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            return .bytes(try Data(contentsOf: url))
        }

        func close() async {
            await materializer.close()
            await session.close()
        }
    }

    /// 項目の内容。長さも内容も項目ごとに違い、一割ほど縮む。5 番目は空。
    private static func data(_ index: Int, count: Int? = nil) -> Data {
        var state = UInt32(truncatingIfNeeded: index &+ 1) &* 2_654_435_761 | 1
        return Data((0..<(count ?? (index == 5 ? 0 : 3_001 * (index % 7 + 1)))).map { _ in
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return UInt8(truncatingIfNeeded: state) & 0x7f
        })
    }

    /// 64 byte の `data` の繰り返し。Fixtures/RAR の書庫の項目に使う。
    private static func repeatedData(_ index: Int, count: Int) -> Data {
        let pattern = data(index, count: 64)
        return Data((0..<count).map { pattern[$0 % 64] })
    }

    private static func write(_ items: [(name: String, data: Data)], to url: URL, format: GyoshukuKit.ArchiveFormat,
                              options: WriterOptions = .init()) throws {
        let writer = try ArchiveWriter.create(url: url, format: format, options: options)
        for item in items { try writer.add(data: item.data, as: item.name) }
        try writer.finish()
    }

    /// LZMA2 が 1 MiB ごとに復号を始め直せる solid の 7z。1 MiB の項目が二つ以上あれば、KaitoKit は並列に復号する。
    private static func writeRestartableArchive(_ items: [(name: String, data: Data)], to archive: URL, in directory: ArchiveTestDirectory) throws {
        let files = directory.url.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        for item in items { try item.data.write(to: files.appendingPathComponent(item.name)) }
        try ArchiveTestDirectory.run(ExternalTool.sevenZip, ["a", "-bso0", "-ms=on", "-m0=lzma2:d=1m:c=1m", "-mmt=4", archive.path]
            + items.map(\.name), in: files)
    }

    /// 名前の拡張子の書庫に items を書く。cab だけは、六つの項目が一つの solid folder にある KaitoKit の fixture を使う。
    private static func writeSample(_ items: [(name: String, data: Data)], to archive: URL) throws {
        switch archive.pathExtension {
        case "cab": try fixture("container/cab-mszip.cab").write(to: archive)
        case "7z": try write(items, to: archive, format: .sevenZip, options: .init(sevenZipSolid: .on()))
        default: try write(items, to: archive, format: .zip)
        }
    }

    private static func fixture(_ path: String, in fixtures: URL = TestPaths.kaitoKitFixtures) throws -> Data {
        let url = fixtures.appendingPathComponent(path)
        if FileManager.default.fileExists(atPath: url.path) { return try Data(contentsOf: url) }
        let encoded = try Data(contentsOf: url.appendingPathExtension("b64"))
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), path)
        guard path.hasSuffix(".gz"), !path.hasSuffix(".tar.gz") else { return bytes }
        // 大きなイメージは KaitoKit 側の規約どおり gzip + base64 で収録されている。
        let gzip = try ArchiveReader.open(data: bytes, options: .kaitoFinder())
        return try gzip.read(XCTUnwrap(gzip.entries.first, path))
    }

    /// Fixtures/RAR の書庫を directory に書き出す。
    private static func writeRAR(_ name: String, in directory: ArchiveTestDirectory) throws -> URL {
        let archive = directory.url.appendingPathComponent(name.hasSuffix(".gz") ? String(name.dropLast(3)) : name)
        try fixture("RAR/" + name, in: TestPaths.fixtures).write(to: archive)
        return archive
    }

    /// 順方向、逆方向、同じ項目の繰り返し、離れた項目への行き来のどれでも、作り直した reader と同じ結果になる。
    /// 項目が多い書庫では、先頭と末尾から四つずつを読む。
    @discardableResult private func verify(_ subject: Subject, _ message: String, contents: [String: Data]? = nil,
                                           requiresReadableEntry: Bool = true) async throws -> [Outcome] {
        var payloads = await subject.payloads()
        if payloads.count > 8 { payloads = Array(payloads.prefix(4) + payloads.suffix(4)) }
        var expected: [Outcome] = []
        for payload in payloads { expected.append(try await subject.fresh(payload)) }
        if requiresReadableEntry {
            XCTAssertTrue(expected.contains { if case .bytes = $0 { true } else { false } }, "\(message): \(expected)")
        }
        if let contents {
            XCTAssertEqual(expected, payloads.map { contents[$0.path].map(Outcome.bytes) }, message)
        }
        let forward = Array(payloads.indices)
        let distant = zip(forward, forward.reversed()).prefix((forward.count + 1) / 2).flatMap { [$0, $1] }
        for index in forward + forward.reversed() + [0, 0] + distant where expected.indices.contains(index) {
            let outcome = await subject.materialized(payloads[index])
            XCTAssertEqual(outcome, expected[index], "\(message): \(payloads[index].path)")
        }
        subject.assertExclusiveUse()
        return expected
    }

    // MARK: - 内容

    func testMaterializedBytesMatchTheWrittenContentsInEveryOrder() async throws {
        let items = (0..<12).map { (name: "folder\($0 % 3)/item\($0).bin", data: Self.data($0)) }
        let contents = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.data) })
        let cases: [(name: String, format: GyoshukuKit.ArchiveFormat, options: WriterOptions)] = [
            ("deflate.zip", .zip, .init()),
            ("stored.zip", .zip, .init(compressionMethod: .stored)),
            ("aes.zip", .zip, .init(password: "secret")),
            ("zipcrypto.zip", .zip, .init(password: "secret", zipEncryption: .zipCrypto)),
            ("separate.7z", .sevenZip, .init()),
            ("solid.7z", .sevenZip, .init(sevenZipSolid: .on())),
            ("groups.7z", .sevenZip, .init(sevenZipSolid: .on(filesPerBlock: 3))),
            ("ppmd.7z", .sevenZip, .init(sevenZipMethod: .ppmd, sevenZipSolid: .on())),
            ("copy.7z", .sevenZip, .init(sevenZipMethod: .copy, sevenZipSolid: .on())),
            ("aes.7z", .sevenZip, .init(sevenZipSolid: .on(filesPerBlock: 5), password: "secret", encryptsSevenZipHeaders: true)),
            ("plain.tar", .tar, .init()), ("gzip.tar.gz", .tarGzip, .init()), ("xz.tar.xz", .tarXZ, .init()),
            ("lha.lzh", .lha, .init())
        ]
        for (name, format, options) in cases {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent(name)
            try Self.write(items, to: archive, format: format, options: options)
            for limit in [0, 2] {
                let subject = try Subject(archive, in: directory, password: options.password, maximumIdleReaders: limit)
                try await verify(subject, name, contents: contents)
                await subject.close()
            }
        }
    }

    func testEveryReadableFormatMatchesAFreshReaderInEveryOrder() async throws {
        let cases: [(path: String, password: String?)] = [
            ("rar13/solid.rar", nil), ("rar15/solid.rar", nil), ("rar20/solid.rar", nil), ("rar20/audio.rar", nil),
            ("rar4/solid_lz_rar300.rar", nil), ("rar4/r0-ppmd-solid.rar", nil), ("rar4/solid-stored.rar", nil),
            ("rar4/libarchive_links.rar", nil), ("rar5/file-copy-solid.rar", nil), ("rar5/file-copy.rar", nil),
            ("rar5/lz-small.rar", nil), ("rar5/header_encrypted_method3.rar", "secret"), ("rar4/kaito-password-nonbmp-solid.rar", "key🔑"),
            ("sevenzip-edit/m.7z", nil), ("sevenzip-edit/mix.7z", "secret"), ("sevenzip-edit/z_default.7z", nil),
            ("sevenzip-edit/z_nonsolid.7z", nil), ("sevenzip-edit/bcj2.7z", nil), ("sevenzip-edit/ppmd.7z", nil),
            ("sevenzip-deflate64/deflate64-solid.7z", nil), ("sevenzip-zstd/zstd-l1.7z", nil), ("sevenzip-swap/swap2-plain.7z", nil),
            ("sevenzip-kdf/distinct.7z", "anypw"), ("sevenzip-kdf/shared.7z", "anypw"),
            ("container/cab-mszip.cab", nil), ("container/cab-multiblock.cab", nil), ("container/cab-quantum.cab", nil),
            ("cab-lzx/multi-folder.cab", nil), ("cab-lzx/mixed-blocks.cab", nil),
            ("container/newc.cpio", nil), ("container/ar-sysv.a", nil), ("container/xar-plain.xar", nil), ("container/xar-xz.xar", nil),
            ("container/rpm-gzip.rpm", nil), ("container/rpm-zstd.rpm", nil), ("arj/basic.arj", nil), ("asar/app.asar", nil),
            ("cfb/v3-interleaved.cfb.gz", nil), ("chm/mixed-blocks.chm.gz", nil), ("chm/uncompressed.chm.gz", nil),
            ("dmg/hfs-zlib.dmg.gz", nil), ("dmg/hfs-lzma.dmg.gz", nil), ("dmg/hfs-raw.dmg.gz", nil), ("dmg/iso-zlib.dmg.gz", nil),
            ("iso/rr-joliet.iso.gz", nil), ("iso/zisofs-32k.iso.gz", nil), ("wim/lzx.wim", nil), ("wim/xpress-4k.wim", nil),
            ("lha/lh4-small.lzh", nil), ("lha-raw-layout/names-cp932-mixed.lzh", nil),
            ("stuffit/testfile.stuffit7_dlx.mac9.sit", nil), ("stuffit/testfile.stuffit7_dlx.mac9.sitx", nil),
            ("tar-edit/third-gzip.tar.gz", nil), ("tar-edit/third-xz-crc64.tar.xz", nil), ("brotli/bundle.tar.br", nil),
            ("singlefile/x86.xz", nil), ("appledouble/mac.tar", nil), ("macwrappers/readme.txt.bin", nil)
        ]
        var formats = Set<KaitoKit.ArchiveFormat>()
        for (path, password) in cases {
            do { formats.insert(try await verifyFixture(path, password: password)) }
            catch { XCTFail("\(path): \(error)") }
        }
        XCTAssertGreaterThanOrEqual(formats.count, 18, "\(formats)")
    }

    private func verifyFixture(_ path: String, password: String?) async throws -> KaitoKit.ArchiveFormat {
        let directory = try ArchiveTestDirectory()
        var name = URL(fileURLWithPath: path).lastPathComponent
        if name.hasSuffix(".gz"), !name.hasSuffix(".tar.gz") { name.removeLast(3) }
        let archive = directory.url.appendingPathComponent(name)
        try Self.fixture(path).write(to: archive)
        for limit in [0, 2] {
            let subject = try Subject(archive, in: directory, password: password, maximumIdleReaders: limit)
            try await verify(subject, path)
            await subject.close()
        }
        return try ArchiveSession(url: archive, password: password).format
    }

    // MARK: - 失敗・編集・取り消し

    func testDamagedEntriesFailForTheSameReasonAndLeaveTheOthersReadable() async throws {
        let items = (0..<5).map { (name: "item\($0).bin", data: Self.data($0, count: 40_000 + $0)) }
        let cases: [(name: String, format: GyoshukuKit.ArchiveFormat, options: WriterOptions)] = [
            ("stored.zip", .zip, .init(compressionMethod: .stored)),
            ("copy.7z", .sevenZip, .init(sevenZipMethod: .copy, sevenZipSolid: .on())),
            ("solid.7z", .sevenZip, .init(sevenZipSolid: .on())),
            ("deflate.zip", .zip, .init())
        ]
        for (name, format, options) in cases {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent(name)
            try Self.write(items, to: archive, format: format, options: options)
            var bytes = try Data(contentsOf: archive)
            // 無圧縮なら 2 番目の項目の中央、圧縮してあれば書庫の中央を壊す。
            let damaged = bytes.range(of: items[2].data).map { $0.lowerBound + 20_000 } ?? bytes.count / 2
            bytes[damaged] ^= 0xff
            try bytes.write(to: archive)
            for limit in [0, 2] {
                let subject = try Subject(archive, in: directory, maximumIdleReaders: limit)
                let outcomes = try await verify(subject, name)
                XCTAssertTrue(outcomes.contains { if case .failed = $0 { true } else { false } }, "\(name): \(outcomes)")
                await subject.close()
            }
        }
    }

    /// reader を残す solid の形式のどこが壊れていても、読める項目と失敗の理由は、読む順番によらない。
    func testDamagedSolidFixturesReadTheSameInEveryOrder() async throws {
        var outcomes: [Outcome] = []
        for path in ["rar5/file-copy-solid.rar", "rar20/solid.rar", "container/cab-mszip.cab", "stuffit/testfile.stuffit7_dlx.mac9.sitx"] {
            let original = try Self.fixture(path), directory = try ArchiveTestDirectory()
            for step in 1..<8 {
                var bytes = original
                bytes[original.count * step / 8] ^= 0xff
                let archive = directory.url.appendingPathComponent("\(step)-" + URL(fileURLWithPath: path).lastPathComponent)
                try bytes.write(to: archive)
                // 一覧が壊れて開けない書庫には、読む項目がない。
                guard let subject = try? Subject(archive, in: directory) else { continue }
                if await !subject.payloads().isEmpty {
                    outcomes += try await verify(subject, "\(path): \(step)", requiresReadableEntry: false)
                }
                await subject.close()
            }
        }
        // 読める項目と壊れた項目の両方を確かめている。
        XCTAssertGreaterThanOrEqual(outcomes.count { if case .bytes = $0 { true } else { false } }, 8, "\(outcomes)")
        XCTAssertGreaterThanOrEqual(outcomes.count { if case .failed = $0 { true } else { false } }, 8, "\(outcomes)")
    }

    func testEditedArchiveIsReadAtItsNewGeneration() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("edited.zip")
        let items = (0..<4).map { (name: "item\($0).bin", data: Self.data($0)) }
        try Self.write(items, to: archive, format: .zip)
        let subject = try Subject(archive, in: directory), old = await subject.payloads()
        for (payload, item) in zip(old, items) {
            let outcome = await subject.materialized(payload)
            XCTAssertEqual(outcome, .bytes(item.data), item.name)
        }
        let entries = await subject.session.entries(), first = try XCTUnwrap(entries.first)
        _ = try await subject.session.remove([ArchiveEditSelection(path: first.name, isDirectory: false, entries: [first])], progress: Progress())
        let current = await subject.payloads()
        XCTAssertEqual(current.map(\.path), items.dropFirst().map(\.name))
        XCTAssertNotEqual(current.first?.generation, old.first?.generation)
        // 編集の前に作った選択は、名前で新しい一覧の項目へ解決する。
        for (payload, item) in zip(current + old.dropFirst(), items.dropFirst() + items.dropFirst()) {
            let outcome = await subject.materialized(payload)
            XCTAssertEqual(outcome, .bytes(item.data), item.name)
        }
        let removed = await subject.materialized(old[0]), reference = try await subject.fresh(old[0])
        XCTAssertEqual(removed, reference)
        // 編集の前の reader は使わず、その後は新しい reader を使い回す。
        XCTAssertEqual(subject.serials, [1, 1, 1, 1] + [Int](repeating: 2, count: 6))
        await subject.close()
    }

    @MainActor func testReadsAfterACancelledReadReturnWholeEntries() async throws {
        let items = (0..<4).map { (name: "item\($0).bin", data: Self.data($0, count: 400_000 + $0)) }
        for (name, cancelsTask) in ["cancelled.zip", "cancelled.cab", "cancelled.7z"].flatMap({ [($0, false), ($0, true)] }) {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent(name)
            try Self.writeSample(items, to: archive)
            let subject = try Subject(archive, in: directory), payloads = await subject.payloads()
            var expected: [Outcome] = []
            for payload in payloads.prefix(4) { expected.append(try await subject.fresh(payload)) }
            if archive.pathExtension != "cab" { XCTAssertEqual(expected, items.map { .bytes($0.data) }, name) }
            let before = await subject.materialized(payloads[0])
            XCTAssertEqual(before, expected[0], name)
            try await cancelRead(of: payloads[1], in: subject, cancelsTask: cancelsTask)
            let idle = await subject.materializer.idleReaderCount
            XCTAssertEqual(idle, 0, name)
            for index in [1, 2, 0, 3] {
                let outcome = await subject.materialized(payloads[index])
                XCTAssertEqual(outcome, expected[index], "\(name): \(index)")
            }
            // 取り消した読み取りが使っていた 1 番は、二度と使わない。7z は読み取りのたびに開く。
            if archive.pathExtension == "7z" { XCTAssertEqual(subject.openCount, 6) }
            else { XCTAssertEqual(subject.serials, [1, 1, 2, 2, 2, 2], name) }
            await subject.close()
        }
    }

    /// 最初の書き込みで止めた読み取りを取り消し、終わるまで待つ。
    @MainActor private func cancelRead(of payload: ArchiveEntryPayload, in subject: Subject, cancelsTask: Bool) async throws {
        let gate = ScenarioGate(), progress = Progress()
        defer { gate.release() }
        let task = Task { try await subject.materializer.materialize(payload, progress: progress, didWrite: { _ in gate.pauseOnce() }) }
        try await waitUntil { gate.isEntered }
        if cancelsTask { task.cancel() } else { progress.cancel() }
        gate.release()
        do {
            _ = try await task.value
            XCTFail("取り消した読み取りを公開しない")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    // MARK: - 同時の読み取り

    /// block() してから release() するまで、指定した範囲で始まる読み取りを止める。
    private final class GatedSource: ByteSource {
        private let source: FileByteSource
        private let gated: Range<UInt64>
        private let state = Mutex((waiting: 0, open: true))
        private let opened = DispatchSemaphore(value: 0)
        var length: UInt64 { source.length }
        /// 止めている読み取りの数。
        var waiting: Int { state.withLock { $0.waiting } }

        init(_ url: URL, gated: Range<UInt64>) throws {
            source = try FileByteSource(url: url)
            self.gated = gated
        }

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            let waits = gated.contains(offset) && state.withLock { state in
                if !state.open { state.waiting += 1 }
                return !state.open
            }
            if waits {
                XCTAssertEqual(opened.wait(timeout: .now() + 20), .success, "読み取りの解除待ちが時間切れ")
                opened.signal()
                state.withLock { $0.waiting -= 1 }
            }
            return try source.read(into: buffer, at: offset)
        }

        func block() { state.withLock { $0.open = false } }

        func release() {
            state.withLock { $0.open = true }
            opened.signal()
        }
    }

    /// サムネイル二つとプレビュー一つの本文を同時に読んでも、それぞれの内容になる。
    @MainActor func testTwoThumbnailsAndAPreviewReadAtTheSameTime() async throws {
        // 三つの読み取りは協調スレッドを止めたまま待つ。コアが三つ以下だと、三つ目が始まらないことがある。
        try XCTSkipUnless(ProcessInfo.processInfo.activeProcessorCount > 3, "同時に三つ止めるには、四つ以上のコアが要る")
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("concurrent.zip")
        // 形式の判定と一覧の読み取りが触れる先頭と末尾を、ほかの項目で離しておく。
        let items = [(name: "head.bin", data: Self.data(1, count: 1 << 20)), (name: "a.png", data: Self.data(2, count: 5_000)),
                     (name: "b.png", data: Self.data(3, count: 6_000)), (name: "c.txt", data: Self.data(4, count: 7_000)),
                     (name: "tail.bin", data: Self.data(6, count: 1 << 18))]
        try Self.write(items, to: archive, format: .zip, options: .init(compressionMethod: .stored))
        let bytes = try Data(contentsOf: archive)
        let lower = try XCTUnwrap(bytes.range(of: items[0].data)).upperBound, upper = try XCTUnwrap(bytes.range(of: items[3].data)).upperBound
        let subject = try Subject(archive, in: directory), source = try GatedSource(archive, gated: UInt64(lower)..<UInt64(upper))
        defer { source.release() }
        await subject.session.setPromiseSourceForTesting(source)
        // 残っている reader が一つある状態から始める。
        let warm = await subject.materialized(try await subject.payload("tail.bin"))
        XCTAssertEqual(warm, .bytes(items[4].data))
        source.block()

        let entries = await subject.session.entries(), nodes = EntryNode.tree(from: entries).children
        var thumbnails: [String: Data] = [:]
        let provider = ArchiveThumbnailProvider(materializer: subject.materializer, session: subject.session,
            generation: subject.session.generation, isImage: { $0.hasSuffix(".png") }) { url, _ in
                thumbnails[url.lastPathComponent] = try Data(contentsOf: url)
                return NSImage(size: NSSize(width: 16, height: 16))
            }
        for name in ["a.png", "b.png"] { XCTAssertNil(provider.thumbnail(for: try XCTUnwrap(nodes.first { $0.name == name }))) }
        let payload = try await subject.payload("c.txt"), entry = try XCTUnwrap(entries.first { $0.name == "c.txt" })
        let materializer = subject.materializer
        let preview = ArchiveMaterializationController { try await materializer.materialize($0, progress: $1) }
        let item = ArchivePreviewItem(payload: payload, capability: .init(entry: entry, isDirectory: false, format: .zip), requiresProgress: false)
        preview.setSelection([item])
        preview.display(index: 0) { _ in }
        try await waitUntil("三つの読み取りが同時に本文を読むこと: \(source.waiting)") { source.waiting == 3 }
        // 三つとも本文を読んでいる途中で、それぞれ別の reader を使っている。
        let uses = subject.materializer.readerUses.withLock { $0.dropFirst(2) }
        XCTAssertTrue(uses.allSatisfy(\.began))
        XCTAssertEqual(Set(uses.map(\.serial)), [1, 2, 3])
        XCTAssertEqual(Set(uses.map(\.reader)).count, 3)
        source.release()
        await preview.task?.value
        try await waitUntil { provider.isIdle }
        XCTAssertEqual(thumbnails, ["a.png": items[1].data, "b.png": items[2].data])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(item.previewItemURL)), items[3].data)
        subject.assertExclusiveUse()
        let idle = await subject.materializer.idleReaderCount
        XCTAssertEqual(idle, 2)
        let head = await subject.materialized(try await subject.payload("head.bin"))
        XCTAssertEqual(head, .bytes(items[0].data))
        XCTAssertEqual(subject.openCount, 3)
        await preview.close().value
        await provider.cancelAll().value
        await subject.close()
    }

    func testConcurrentReadsNeverShareAReader() async throws {
        let items = (0..<6).map { (name: "item\($0).bin", data: Self.data($0, count: 90_000 + $0)) }
        for name in ["concurrent.zip", "concurrent.cab", "concurrent.7z"] {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent(name)
            try Self.writeSample(items, to: archive)
            let subject = try Subject(archive, in: directory), payloads = await subject.payloads()
            var expected: [Outcome] = []
            for payload in payloads { expected.append(try await subject.fresh(payload)) }
            if archive.pathExtension != "cab" { XCTAssertEqual(expected, items.map { .bytes($0.data) }, name) }
            await withTaskGroup(of: (Int, Outcome).self) { group in
                for index in (0..<8).flatMap({ _ in payloads.indices }) {
                    group.addTask { (index, await subject.materialized(payloads[index])) }
                }
                for await (index, outcome) in group { XCTAssertEqual(outcome, expected[index], "\(name): \(index)") }
            }
            let idle = await subject.materializer.idleReaderCount
            if archive.pathExtension == "7z" {
                XCTAssertEqual(subject.openCount, 48)
                XCTAssertEqual(idle, 0)
            } else {
                subject.assertExclusiveUse()
                XCTAssertEqual(subject.serials.count, 48, name)
                XCTAssertTrue((1...2).contains(idle), "\(name): \(idle)")
            }
            await subject.close()
        }
    }

    // MARK: - 復号のメモリ予算

    /// process のすべての復号が分け合うメモリ予算の残り。
    private static var availableDecodeMemory: Int { FinderArchiveLimits.decodeMemory.availableBytes }

    /// 前のテストの reader と復号が、予算をすべて返し終えるまで待つ。
    @MainActor private func waitForFreeDecodeMemory() async throws {
        try await waitUntil(timeout: .seconds(30), "復号のメモリ予算が返ること: \(Self.availableDecodeMemory)") {
            Self.availableDecodeMemory == FinderArchiveLimits.decodeMemory.capacity
        }
    }

    /// 7z は、どの順番で読んでも読み取りのたびに一つの reader を開き、作り直した reader と同じ分を予約して復号し、読み終えたら手放す。
    @MainActor func testSevenZipReadsReserveAsMuchAsANewReaderAndHoldNoneAfterwards() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("budget.7z")
        let items = (0..<8).map { (name: "item\($0).bin", data: Self.data($0, count: 1 << 20)) }
        try Self.writeRestartableArchive(items, to: archive, in: directory)
        try await waitForFreeDecodeMemory()
        let capacity = FinderArchiveLimits.decodeMemory.capacity, available = Mutex(capacity)
        let subject = try Subject(archive, in: directory), payloads = await subject.payloads()
        let record: @Sendable (Int) -> Void = { _ in available.withLock { $0 = min($0, Self.availableDecodeMemory) } }
        let direct = try await subject.fresh(payloads[3], didWrite: record), expected = available.withLock { $0 }
        XCTAssertEqual(direct, .bytes(items[3].data))
        // 並列に復号していなければ何も予約せず、下の比較に意味がない。
        XCTAssertLessThan(expected, capacity)
        try await waitForFreeDecodeMemory()
        for (read, index) in [3, 4, 5, 4, 3, 3, 7, 0].enumerated() {
            available.withLock { $0 = capacity }
            let outcome = await subject.materialized(payloads[index], didWrite: record)
            XCTAssertEqual(outcome, .bytes(items[index].data), "\(index)")
            XCTAssertEqual(available.withLock { $0 }, expected, "\(index)")
            XCTAssertEqual(subject.openCount, read + 1)
            let idle = await subject.materializer.idleReaderCount
            XCTAssertEqual(idle, 0)
            try await waitForFreeDecodeMemory()
        }
        await subject.close()
    }

    /// 読み取りのたびに、作り直した reader と同じだけ書庫を読む。前の読み取りから何も引き継がず、余分にも開かない。
    func testSevenZipReadsReadAsMuchAsANewReader() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("solid.7z")
        let items = (0..<4).map { (name: "item\($0).bin", data: Self.data($0, count: 400_000 + $0)) }
        try Self.write(items, to: archive, format: .sevenZip, options: .init(sevenZipSolid: .on()))
        let subject = try Subject(archive, in: directory), payloads = await subject.payloads(), source = try TrackedSource(archive)
        await subject.session.setPromiseSourceForTesting(source)
        for index in [0, 1, 3, 2, 2] {
            let start = source.bytesRead, reference = try await subject.fresh(payloads[index]), middle = source.bytesRead
            let outcome = await subject.materialized(payloads[index])
            XCTAssertEqual(reference, .bytes(items[index].data), "\(index)")
            XCTAssertEqual(outcome, reference, "\(index)")
            XCTAssertGreaterThan(middle, start)
            XCTAssertEqual(source.bytesRead - middle, middle - start, "\(index)")
        }
        await subject.close()
    }

    /// 復号のメモリの予約の最大値を、作ってから stop() まで別の thread で調べ続ける。
    private final class DecodeMemorySampler: Sendable {
        private let state = Mutex((peak: 0, stopped: false))

        init() {
            Thread.detachNewThread { [weak self] in
                while self?.sample() == true { usleep(50) }
            }
        }

        @discardableResult func sample() -> Bool {
            let reserved = FinderArchiveLimits.decodeMemory.capacity - MaterializerReaderPoolTests.availableDecodeMemory
            return state.withLock { $0.peak = max($0.peak, reserved); return !$0.stopped }
        }

        func stop() -> Int { state.withLock { $0.stopped = true; return $0.peak } }
    }

    /// 並列の復号器が使われる大きさの項目。middle.bin の前後に 1 MiB の項目を置く。
    private static var largeItems: [(name: String, data: Data)] {
        ["a.bin", "b.bin", "middle.bin", "x.bin", "y.bin"].enumerated().map { index, name in
            let part = data(index, count: 1 << 20)
            return (name, name == "middle.bin" ? (0..<8).reduce(into: Data()) { data, _ in data += part } : part)
        }
    }

    /// 項目を file に書き、それを引数にした外部ツールで書庫を作る。
    private static func write(_ items: [(name: String, data: Data)], with tool: String, _ arguments: [String],
                              in directory: ArchiveTestDirectory) throws {
        let files = directory.url.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: false)
        for item in items { try item.data.write(to: files.appendingPathComponent(item.name)) }
        try ArchiveTestDirectory.run(tool, arguments, in: files)
    }

    /// archive の中央の項目を一つプレビューし、残った reader が持ち続ける復号のメモリが bound 以下であることを確かめる。
    /// decodesInParallel は、KaitoKit がこの書庫を並列に復号して予算を予約すること。書庫が小さすぎて予約しなければ、
    /// 何も持たないことに意味がないので失敗にする。
    @MainActor private func assertParkedReader(of archive: URL, in directory: ArchiveTestDirectory, password: String? = nil,
                                               reads name: String? = nil, decodesInParallel: Bool, holdsAtMost bound: Int = 0,
                                               file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitForFreeDecodeMemory()
        let title = archive.lastPathComponent, sampler = DecodeMemorySampler()
        let subject = try Subject(archive, in: directory, password: password), payloads = await subject.payloads()
        // 書庫を開いたままの session が持つ分は、残した reader の分に数えない。
        try await waitUntilStable { Self.availableDecodeMemory }
        let opened = Self.availableDecodeMemory
        let payload = try XCTUnwrap(name.map { name in payloads.first { $0.path.hasSuffix(name) } } ?? payloads[payloads.count / 2],
                                    title, file: file, line: line)
        // 項目を読む間の予約は書き出すたびにも調べ、別の thread が動かないうちに読み終えても見落とさない。
        let outcome = await subject.materialized(payload, didWrite: { _ in sampler.sample() })
        guard case .bytes = outcome else { return XCTFail("\(title): \(outcome)", file: file, line: line) }
        // 先読みの予約は読み終えた後も続くので、落ち着くまで調べ続ける。
        try await waitUntilStable { Self.availableDecodeMemory }
        let peak = sampler.stop(), held = opened - Self.availableDecodeMemory, idle = await subject.materializer.idleReaderCount
        let capacity = FinderArchiveLimits.decodeMemory.capacity
        print("RETAINED-DECODE-MEMORY\t\(title)\tcapacity=\(capacity)\treserved=\(peak)\theld=\(held)\tbound=\(bound)\tidle=\(idle)")
        XCTAssertEqual(idle, 1, title, file: file, line: line)
        if decodesInParallel { XCTAssertGreaterThan(peak, 0, "\(title): 並列に復号していない", file: file, line: line) }
        XCTAssertLessThanOrEqual(held, bound, title, file: file, line: line)
        await subject.close()
        try await waitForFreeDecodeMemory()
    }

    @MainActor func testParkedReadersOfWrittenArchivesHoldNoDecodeMemory() async throws {
        // tar は書庫を開くときに、ZIP は項目を読むときに復号する。
        let cases: [(name: String, format: GyoshukuKit.ArchiveFormat, options: WriterOptions, decodesInParallel: Bool)] = [
            ("memory.tar.xz", .tarXZ, .init(prefersSpeed: true), true), ("memory.tar.bz2", .tarBzip2, .init(), true),
            ("memory.tar.zst", .tarZstd, .init(), true), ("memory.tar.lz4", .tarLZ4, .init(), true),
            ("memory.tar.lz", .tarLzip, .init(prefersSpeed: true), true),
            ("xz.zip", .zip, .init(compressionMethod: .xz, prefersSpeed: true), true), ("bzip2.zip", .zip, .init(compressionMethod: .bzip2), true),
            ("zstd.zip", .zip, .init(compressionMethod: .zstd, prefersSpeed: true), true), ("aes.zip", .zip, .init(password: "secret"), false),
            ("memory.aar", .appleArchive, .init(), false)
        ]
        let items = Self.largeItems
        for (name, format, options, decodesInParallel) in cases {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent(name)
            try Self.write(items, to: archive, format: format, options: options)
            do {
                try await assertParkedReader(of: archive, in: directory, password: options.password, reads: "middle.bin",
                                             decodesInParallel: decodesInParallel)
            } catch { XCTFail("\(name): \(error)") }
        }
    }

    /// 一つの file を圧縮しただけの書庫は、項目を読むときに並列に復号する。pbzx だけは書庫を開くときに復号する。
    @MainActor func testParkedReadersOfCompressedFilesHoldNoDecodeMemory() async throws {
        let parts = (0..<8).map { (name: "\($0).bin", data: Self.data($0, count: 1 << 20)) }
        // zst は独立した frame を、pbzx は XZ の chunk をつなげる。lz4 の既定は前の block に続く block なので、独立した block を選ぶ。
        for (name, tool, suffix) in [("content.zst", ExternalTool.zstd, "zst"), ("content.pbzx", ExternalTool.xz, "xz")] {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent(name), isPbzx = suffix == "xz"
            func bigEndian(_ value: Int) -> Data { withUnsafeBytes(of: UInt64(value).bigEndian) { Data($0) } }
            try Self.write(parts, with: tool, ["-q"] + parts.map(\.name), in: directory)
            var bytes = isPbzx ? Data("pbzx".utf8) + bigEndian(1 << 20) : Data()
            for part in parts {
                let compressed = try Data(contentsOf: directory.url.appendingPathComponent("files/\(part.name).\(suffix)"))
                if isPbzx { bytes += bigEndian(part.data.count) + bigEndian(compressed.count) }
                bytes += compressed
            }
            try bytes.write(to: archive)
            try await assertParkedReader(of: archive, in: directory, decodesInParallel: true)
        }
        let whole = [(name: "content.bin", data: parts.reduce(into: Data()) { $0 += $1.data })]
        for (suffix, tool, options) in [("xz", ExternalTool.xz, ["-T4", "--block-size=1MiB"]), ("bz2", ExternalTool.bzip2, []),
                                        ("lz4", ExternalTool.lz4, ["-q", "-m", "-BI"])] {
            let directory = try ArchiveTestDirectory()
            try Self.write(whole, with: tool, options + ["content.bin"], in: directory)
            try await assertParkedReader(of: directory.url.appendingPathComponent("files/content.bin.\(suffix)"), in: directory,
                                         decodesInParallel: true)
        }
    }

    /// 並列の復号器を持たない形式。
    @MainActor func testParkedReadersOfFixturesHoldNoDecodeMemory() async throws {
        for path in ["cab-lzx/multi-folder.cab", "container/cab-mszip.cab", "container/cab-multiblock.cab", "rar4/r0-ppmd-solid.rar",
                     "rar20/solid.rar", "stuffit/testfile.stuffit7_dlx.mac9.sit", "stuffit/testfile.stuffit7_dlx.mac9.sitx",
                     "iso/rr-joliet.iso", "iso/zisofs-32k.iso"] {
            let directory = try ArchiveTestDirectory()
            let archive = directory.url.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
            try Self.fixture(path.hasSuffix(".iso") ? path + ".gz" : path).write(to: archive)
            do { try await assertParkedReader(of: archive, in: directory, decodesInParallel: false) }
            catch { XCTFail("\(path): \(error)") }
        }
    }

    /// 32 KiB の chunk が 16 個以上ある LZX の WIM。書庫は KaitoKit の fixture を作る Python の関数で書く。
    @MainActor func testParkedReaderOfAWIMHoldsNoDecodeMemory() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("lzx.wim")
        let items = [(name: "a.bin", data: Self.data(1, count: 40_000)), (name: "middle.bin", data: Self.data(2, count: 24 * 32_768)),
                     (name: "z.bin", data: Self.data(3, count: 40_000))]
        let script = """
        import pathlib, sys
        sys.path.insert(0, sys.argv[1])
        import generate
        files = {path.name: path.read_bytes() for path in pathlib.Path(".").iterdir()}
        pathlib.Path(sys.argv[2]).write_bytes(generate.build_wim([(files, {})], "lzx"))
        """
        try Self.write(items, with: ExternalTool.python3, ["-I", "-B", "-c", script,
            TestPaths.kaitoKitFixtures.appendingPathComponent("wim").path, archive.path], in: directory)
        try await assertParkedReader(of: archive, in: directory, reads: "middle.bin", decodesInParallel: true)
    }

    /// middle.bin は圧縮した長さが 64 KiB を超えるので、KaitoKit が並列に復号する。
    @MainActor func testParkedReaderOfASolidRAR5ArchiveHoldsNoDecodeMemory() async throws {
        let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR("solid-rar5.rar.gz", in: directory)
        try await assertParkedReader(of: archive, in: directory, reads: "middle.bin", decodesInParallel: true)
    }

    @MainActor func testParkedReaderOfASolidRAR4ArchiveHoldsNoDecodeMemory() async throws {
        let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR("solid-rar4.rar.gz", in: directory)
        try await assertParkedReader(of: archive, in: directory, reads: "middle.bin", decodesInParallel: false)
    }

    /// solid でない RAR は、7z と同じように読み取りのたびに reader を開く。reader は読んだ項目の先を復号しておくが、読み終えたら
    /// 手放すので、先に復号した項目の予約は残らない。
    @MainActor func testNonSolidRARReadsOpenAReaderEachAndHoldNoDecodeMemoryAfterwards() async throws {
        // 先読みは続く項目を二つずつまとめて復号する。worker が 32 あっても、すべてに行き渡る数にする。
        let items = (0..<68).map { (name: String(format: "item%03d.bin", $0), count: $0 < 3 ? 9_000 + $0 : (1 << 20) - $0) }
        for name in ["independent-rar5.rar.gz", "independent-rar4.rar.gz"] {
            let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR(name, in: directory)
            try await waitForFreeDecodeMemory()
            let capacity = FinderArchiveLimits.decodeMemory.capacity, available = Mutex(capacity)
            let subject = try Subject(archive, in: directory), entries = await subject.session.entries()
            XCTAssertEqual(entries.map(\.solidGroup), items.map { _ in -1 }, name)
            for (read, index) in [2, 3, 1, 1, 0].enumerated() {
                available.withLock { $0 = capacity }
                let outcome = await subject.materialized(try await subject.payload(items[index].name), didWrite: { _ in
                    available.withLock { $0 = min($0, Self.availableDecodeMemory) }
                })
                XCTAssertEqual(outcome, .bytes(Self.repeatedData(1, count: items[index].count)), "\(name): \(index)")
                // 先読みを始めていなければ、読み終えた後に何も残らないことに意味がない。最初に読む小さな項目の復号は、何も予約しない。
                XCTAssertLessThan(available.withLock { $0 }, capacity, "\(name): \(index)")
                XCTAssertEqual(subject.openCount, read + 1, name)
                let idle = await subject.materializer.idleReaderCount
                XCTAssertEqual(idle, 0, name)
            }
            try await waitForFreeDecodeMemory()
            await subject.close()
        }
    }

    /// DMG の reader は、復号した chunk を 64 MiB まで残し、続きの chunk を worker の数まで先に復号しておく。LZFSE の chunk は
    /// 圧縮された入力も数えて 2 MiB までになる。ISO 9660 は復号しない。
    @MainActor func testParkedReadersOfDiskImagesHoldOnlyTheirChunkCache() async throws {
        let directory = try ArchiveTestDirectory(), part = Self.data(1, count: 1 << 20)
        let items = [(name: "a.bin", data: part), (name: "middle.bin", data: (0..<80).reduce(into: Data()) { data, _ in data += part }),
                     (name: "z.bin", data: part)]
        let raw = directory.url.appendingPathComponent("raw.dmg"), iso = directory.url.appendingPathComponent("large.iso")
        try Self.write(items, with: ExternalTool.hdiutil, ["makehybrid", "-quiet", "-hfs", "-o", raw.path, "."], in: directory)
        try ArchiveTestDirectory.run(ExternalTool.hdiutil, ["makehybrid", "-quiet", "-iso", "-joliet", "-o", iso.path, "."],
                                     in: directory.url.appendingPathComponent("files", isDirectory: true))
        for format in ["UDZO", "ULFO"] {
            let archive = directory.url.appendingPathComponent(format + ".dmg")
            try directory.run(ExternalTool.hdiutil, ["convert", raw.path, "-quiet", "-format", format, "-o", archive.path])
            try await assertParkedReader(of: archive, in: directory, reads: "middle.bin", decodesInParallel: true,
                                         holdsAtMost: (64 << 20) + ProcessInfo.processInfo.activeProcessorCount * (2 << 20))
        }
        try await assertParkedReader(of: iso, in: directory, reads: "middle.bin", decodesInParallel: false)
    }

    // MARK: - reader の使い回しと後始末

    /// 読んだ byte 数を数え、壊したことにした後は読み取りを失敗させる。reader が残っているかどうかは、弱参照で確かめる。
    private final class TrackedSource: ByteSource {
        private let source: FileByteSource
        private let state = Mutex((bytes: UInt64(0), broken: false))
        var length: UInt64 { source.length }
        /// これまでに読んだ byte 数。
        var bytesRead: UInt64 { state.withLock { $0.bytes } }

        init(_ url: URL) throws { source = try FileByteSource(url: url) }

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            if state.withLock({ $0.broken }) { throw POSIXError(.EIO) }
            let count = try source.read(into: buffer, at: offset)
            state.withLock { $0.bytes += UInt64(count) }
            return count
        }

        func breakReads() { state.withLock { $0.broken = true } }
    }

    func testConsecutiveReadsReuseARetainedReader() async throws {
        let items = (0..<12).map { (name: "item\($0).bin", data: Self.data($0)) }
        let contents = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.data) })
        // opens は、順方向と逆方向に一度ずつ読む間に開く数。7z は reader を残さず、読むたびに開く。
        let cases: [(name: String, format: GyoshukuKit.ArchiveFormat, options: WriterOptions, opens: Int)] = [
            ("deflate.zip", .zip, .init(), 1), ("aes.zip", .zip, .init(password: "secret"), 1),
            ("separate.7z", .sevenZip, .init(), 24), ("solid.7z", .sevenZip, .init(sevenZipSolid: .on()), 24),
            ("groups.7z", .sevenZip, .init(sevenZipSolid: .on(filesPerBlock: 3)), 24),
            ("gzip.tar.gz", .tarGzip, .init(), 1), ("lha.lzh", .lha, .init(), 1)
        ]
        for (name, format, options, opens) in cases {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent(name)
            try Self.write(items, to: archive, format: format, options: options)
            for limit in [0, 2] {
                let subject = try Subject(archive, in: directory, password: options.password, maximumIdleReaders: limit)
                let payloads = await subject.payloads()
                XCTAssertEqual(payloads.count, items.count)
                for payload in payloads + payloads.reversed() {
                    let outcome = await subject.materialized(payload)
                    XCTAssertEqual(outcome, contents[payload.path].map(Outcome.bytes), "\(name): \(payload.path)")
                    let idle = await subject.materializer.idleReaderCount
                    XCTAssertLessThanOrEqual(idle, limit)
                }
                XCTAssertEqual(subject.openCount, limit == 0 ? 2 * payloads.count : opens, name)
                await subject.close()
            }
        }
    }

    /// 複数の group がある書庫でも、最後の group だけを持つ形式は一つの reader で読む。
    func testReaderThatKeepsOneSolidGroupServesEveryGroup() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("multi-folder.cab")
        try Self.fixture("cab-lzx/multi-folder.cab").write(to: archive)
        let subject = try Subject(archive, in: directory), entries = await subject.session.entries()
        XCTAssertGreaterThan(Set(entries.map(\.solidGroup)).count, 1)
        try await verify(subject, "multi-folder.cab")
        XCTAssertEqual(subject.openCount, 1)
        await subject.close()
    }

    /// RAR は、どの世代でも、solid group の項目だけを残した reader で続けて読み、solid でなければ読み取りのたびに開く。
    func testRARReadsReuseAReaderOnlyInsideASolidGroup() async throws {
        let cases: [(path: String, isSolid: Bool)] = [
            ("rar13/normal.rar", false), ("rar13/solid.rar", true), ("rar15/normal.rar", false), ("rar15/solid.rar", true),
            ("rar20/audio.rar", false), ("rar20/solid.rar", true), ("rar4/libarchive_links.rar", false), ("rar4/r0-ppmd-solid.rar", true),
            ("rar5/file-copy.rar", false), ("rar5/file-copy-solid.rar", true)
        ]
        for (path, isSolid) in cases {
            let directory = try ArchiveTestDirectory()
            let archive = directory.url.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
            try Self.fixture(path).write(to: archive)
            let subject = try Subject(archive, in: directory), payloads = await subject.payloads(), entries = await subject.session.entries()
            XCTAssertEqual(Set(entries.filter { $0.kind == .file }.map { $0.solidGroup >= 0 }), [isSolid], path)
            for payload in payloads + payloads.reversed() {
                let outcome = await subject.materialized(payload), reference = try await subject.fresh(payload)
                XCTAssertEqual(outcome, reference, "\(path): \(payload.path)")
            }
            XCTAssertEqual(subject.openCount, isSolid ? 1 : 2 * payloads.count, path)
            let idle = await subject.materializer.idleReaderCount
            XCTAssertEqual(idle, isSolid ? 1 : 0, path)
            await subject.close()
        }
    }

    /// solid group の外の項目を読む間も、残してある reader は使わず、手放しもしない。その後の group の項目は、その reader で読む。
    func testRARReadsOutsideASolidGroupLeaveTheRetainedReader() async throws {
        let items = (0..<5).map { (name: "item\($0).bin", data: Self.repeatedData($0 + 7, count: 1_000 + $0)) }
        for name in ["groups-rar5.rar", "groups-rar4.rar"] {
            let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR(name, in: directory)
            for limit in [1, 2] {
                let subject = try Subject(archive, in: directory, maximumIdleReaders: limit), entries = await subject.session.entries()
                XCTAssertEqual(entries.map(\.solidGroup), [0, 0, 2, 2, -1], name)
                for (index, opens, idle) in [(4, 1, 0), (0, 2, 1), (4, 3, 1), (1, 3, 1), (4, 4, 1), (3, 4, 1), (4, 5, 1), (0, 5, 1)] {
                    let outcome = await subject.materialized(try await subject.payload(items[index].name))
                    XCTAssertEqual(outcome, .bytes(items[index].data), "\(name): \(index)")
                    XCTAssertEqual(subject.openCount, opens, "\(name): \(index)")
                    let retained = await subject.materializer.idleReaderCount
                    XCTAssertEqual(retained, idle, "\(name): \(index)")
                }
                // group の項目は、すべて 2 番目に開いた reader で読んだ。
                XCTAssertEqual(subject.serials, [2, 2, 2, 2], name)
                await subject.close()
            }
        }
    }

    /// StuffIt X の reader は、途中まで読んだ solid group の復号の状態をすべて持ち続ける。一つの reader には一つの group だけを読ませる。
    func testReaderThatKeepsEverySolidGroupServesOnlyOne() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("groups.sitx")
        try Self.fixture("stuffit/testfile.stuffit7_dlx.mac9.sitx").write(to: archive)
        // 残せる reader が二つなら前の group へ戻っても使い回し、一つなら前の group の reader を手放す。
        for (limit, serials) in [(2, [1, 2, 2, 1, 1]), (1, [1, 2, 2, 3, 3])] {
            let subject = try Subject(archive, in: directory, maximumIdleReaders: limit), entries = await subject.session.entries()
            let payloads = Dictionary(grouping: await subject.payloads()) { payload in
                entries.first { $0.index == payload.entryIndex }?.solidGroup ?? -1
            }
            let groups = payloads.filter { $0.key >= 0 && $0.value.count >= 2 }.sorted { $0.key < $1.key }.map(\.value)
            guard groups.count >= 2, let single = payloads[-1]?.first else { return XCTFail("\(payloads)") }
            for payload in [groups[0][0], groups[1][0], groups[1][1], groups[0][1], single] {
                let outcome = await subject.materialized(payload), reference = try await subject.fresh(payload)
                XCTAssertEqual(outcome, reference, payload.path)
            }
            XCTAssertEqual(subject.serials, serials)
            await subject.close()
        }
    }

    func testReaderOfAFailedReadIsNotReused() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("damaged.zip")
        let items = (0..<4).map { (name: "item\($0).bin", data: Self.data($0, count: 40_000 + $0)) }
        try Self.write(items, to: archive, format: .zip, options: .init(compressionMethod: .stored))
        var bytes = try Data(contentsOf: archive)
        bytes[try XCTUnwrap(bytes.range(of: items[2].data)).lowerBound + 20_000] ^= 0xff
        try bytes.write(to: archive)
        let subject = try Subject(archive, in: directory), payloads = await subject.payloads()
        let first = await subject.materialized(payloads[0]), damaged = await subject.materialized(payloads[2])
        let reference = try await subject.fresh(payloads[2]), last = await subject.materialized(payloads[3])
        XCTAssertEqual(first, .bytes(items[0].data))
        XCTAssertEqual(damaged, reference)
        guard case .failed = damaged else { return XCTFail("項目の CRC の不一致を見逃さない") }
        XCTAssertEqual(last, .bytes(items[3].data))
        // 1 番で失敗した項目を 2 番で確かめ、どちらも残さない。
        XCTAssertEqual(subject.serials, [1, 1, 2, 3])
        await subject.close()
    }

    /// 残しておいた reader だけの理由で読めないときは、要求ごとに開くときと同じように読める。
    func testReadThatFailsOnlyWithTheRetainedReaderUsesANewOne() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("retry.zip")
        let items = (0..<3).map { (name: "item\($0).bin", data: Self.data($0, count: 400_000 + $0)) }
        try Self.write(items, to: archive, format: .zip)
        let subject = try Subject(archive, in: directory), payloads = await subject.payloads(), source = try TrackedSource(archive)
        await subject.session.setPromiseSourceForTesting(source)
        let first = await subject.materialized(payloads[0])
        XCTAssertEqual(first, .bytes(items[0].data))
        source.breakReads()
        await subject.session.setPromiseSourceForTesting(try TrackedSource(archive))
        for index in [1, 2] {
            let outcome = await subject.materialized(payloads[index])
            XCTAssertEqual(outcome, .bytes(items[index].data), "\(index)")
        }
        XCTAssertEqual(subject.serials, [1, 1, 2, 2])
        await subject.close()
    }

    func testPasswordEnteredAfterAReadReplacesTheRetainedReader() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("mixed.zip")
        let plain = Self.data(0), secret = Self.data(1)
        try plain.write(to: directory.url.appendingPathComponent("plain.bin"))
        try secret.write(to: directory.url.appendingPathComponent("secret.bin"))
        try directory.run(ExternalTool.zip, ["-q", archive.path, "plain.bin"])
        try directory.run(ExternalTool.zip, ["-q", "-P", "secret", archive.path, "secret.bin"])
        let subject = try Subject(archive, in: directory)
        subject.session.setPasswordPrompt(PasswordPrompts.fixed("secret"))
        for (name, data) in [("plain.bin", plain), ("secret.bin", secret), ("plain.bin", plain), ("secret.bin", secret)] {
            let outcome = await subject.materialized(try await subject.payload(name))
            XCTAssertEqual(outcome, .bytes(data), name)
        }
        XCTAssertEqual(subject.serials, [1, 2, 2, 2])
        await subject.close()
    }

    /// 項目を一つ読み、使った書庫の source を弱参照で返す。session は別の source に替えるので、残るのは reader からの参照だけになる。
    @MainActor private func readEntry(of subject: Subject, from archive: URL) async throws -> () -> TrackedSource? {
        let source = try TrackedSource(archive)
        await subject.session.setPromiseSourceForTesting(source)
        let payloads = await subject.payloads(), outcome = await subject.materialized(try XCTUnwrap(payloads.first))
        guard case .bytes = outcome else { XCTFail("\(outcome)"); return { nil } }
        XCTAssertGreaterThan(source.bytesRead, 0)
        await subject.session.setPromiseSourceForTesting(try TrackedSource(archive))
        return { [weak source] in source }
    }

    @MainActor func testClosingReleasesTheRetainedReaders() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("closed.zip")
        let items = (0..<2).map { (name: "item\($0).bin", data: Self.data($0, count: 400_000 + $0)) }
        try Self.write(items, to: archive, format: .zip)
        let subject = try Subject(archive, in: directory), source = try await readEntry(of: subject, from: archive)
        XCTAssertNotNil(source())
        await subject.materializer.close()
        try await waitUntil("close() で reader を手放すこと") { source() == nil }
        let payload = try await subject.payload("item1.bin"), outcome = await subject.materialized(payload)
        XCTAssertEqual(outcome, .failed(String(describing: CancellationError())))
        await subject.session.close()
    }

    /// 読み取りの途中で閉じても、終わった読み取りの reader を残さない。
    @MainActor func testReadFinishingAfterCloseDoesNotRetainItsReader() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("closing.zip")
        let items = (0..<2).map { (name: "item\($0).bin", data: Self.data($0, count: 400_000 + $0)) }
        try Self.write(items, to: archive, format: .zip)
        let subject = try Subject(archive, in: directory), source = try await readEntry(of: subject, from: archive)
        let payload = try await subject.payload("item1.bin"), gate = ScenarioGate(), materializer = subject.materializer
        defer { gate.release() }
        let task = Task { _ = try? await materializer.materialize(payload, progress: Progress(), didWrite: { _ in gate.pauseOnce() }) }
        try await waitUntil { gate.isEntered }
        await materializer.close()
        XCTAssertNotNil(source())
        gate.release()
        await task.value
        let idle = await materializer.idleReaderCount
        XCTAssertEqual(idle, 0)
        try await waitUntil("閉じた後に終わった読み取りも reader を手放すこと") { source() == nil }
        await subject.session.close()
    }

    @MainActor func testRetainedReadersAreReleasedAfterTheIdleInterval() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("idle.zip")
        let items = (0..<2).map { (name: "item\($0).bin", data: Self.data($0, count: 400_000 + $0)) }
        try Self.write(items, to: archive, format: .zip)
        let subject = try Subject(archive, in: directory, readerIdleInterval: .milliseconds(50))
        let source = try await readEntry(of: subject, from: archive)
        try await waitUntil("使わない reader を手放すこと") { source() == nil }
        let outcome = await subject.materialized(try await subject.payload("item1.bin"))
        XCTAssertEqual(outcome, .bytes(items[1].data))
        XCTAssertEqual(subject.openCount, 2)
        await subject.close()
    }

    // MARK: - solid の RAR の直近の出力

    /// Fixtures/RAR の solid の書庫。a・b・x・y は 1 MiB、間の middle は RAR5 で 18.6 MiB、RAR4 で 8 MiB。
    private static let solidRARs = ["solid-rar5.rar.gz", "solid-rar4.rar.gz"]
    private static func solidRARItem(_ name: String) throws -> Outcome {
        .bytes(repeatedData(try XCTUnwrap(["a.bin": 0, "b.bin": 1, "x.bin": 3, "y.bin": 4][name]), count: 1 << 20))
    }

    /// 残した reader が、直近の出力のために予約している byte 数。
    private static var reservedHistory: Int {
        FinderArchiveLimits.previewSolidHistory.capacity - FinderArchiveLimits.previewSolidHistory.availableBytes
    }

    @MainActor private func waitForFreeHistory(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil(timeout: .seconds(30), "直近の出力の予約が返ること: \(Self.reservedHistory)", file: file, line: line) {
            Self.reservedHistory == 0
        }
    }

    /// reader を作ったときの、直近の出力の予算。KaitoKit は公開していないので、保存値から読む。
    private static func historyBudget(_ reader: ArchiveReader, file: StaticString = #filePath, line: UInt = #line) throws -> ParallelDecodeMemoryBudget? {
        let options = Mirror(reflecting: reader).children.first { $0.label == "options" }?.value as? ReaderOptions
        return try XCTUnwrap(options, "KaitoKit の reader の指定を読めない", file: file, line: line).solidHistoryBudget
    }

    /// 末尾の項目を読んだ後に、近くの前の項目へ戻るか同じ項目を読み直しても、書庫を読まず、直近に復号した出力を使う。
    private func assertGoingBackUsesTheRecentOutput(_ name: String) async throws {
        let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR(name, in: directory)
        let subject = try Subject(archive, in: directory), source = try TrackedSource(archive)
        await subject.session.setPromiseSourceForTesting(source)
        for (read, item) in ["y.bin", "x.bin", "y.bin", "y.bin", "x.bin"].enumerated() {
            let outcome = await subject.materialized(try await subject.payload(item))
            XCTAssertEqual(outcome, try Self.solidRARItem(item), item)
            guard read == 0 else { continue }
            // この後に書庫を読めば残した reader は失敗し、別の source を使う 2 番の reader で読み直すことになる。
            source.breakReads()
            await subject.session.setPromiseSourceForTesting(try TrackedSource(archive))
        }
        XCTAssertEqual(subject.serials, [1, 1, 1, 1, 1])
        await subject.close()
    }

    func testGoingBackInASolidRAR5GroupUsesTheRecentOutput() async throws { try await assertGoingBackUsesTheRecentOutput("solid-rar5.rar.gz") }
    func testGoingBackInASolidRAR4GroupUsesTheRecentOutput() async throws { try await assertGoingBackUsesTheRecentOutput("solid-rar4.rar.gz") }

    /// 4 MiB 以上の項目は直近の出力に残らず、その前の項目も押し出す。どちらも、書庫を読んで復号し直す。
    func testItemsOutsideTheRecentOutputAreDecodedAgain() async throws {
        for name in Self.solidRARs {
            let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR(name, in: directory)
            let subject = try Subject(archive, in: directory), middle = try await subject.payload("middle.bin")
            let reference = try await subject.fresh(middle)
            var source = try TrackedSource(archive)
            await subject.session.setPromiseSourceForTesting(source)
            func replaceSource() async throws {
                source.breakReads()
                source = try TrackedSource(archive)
                await subject.session.setPromiseSourceForTesting(source)
            }
            // y の後に middle へ戻ると、group の先頭から復号し直す。
            for item in ["y.bin", "middle.bin"] {
                let outcome = await subject.materialized(try await subject.payload(item))
                XCTAssertEqual(outcome, item == "middle.bin" ? reference : try Self.solidRARItem(item), "\(name): \(item)")
            }
            XCTAssertEqual(subject.serials, [1, 1], name)
            try await replaceSource()
            let again = await subject.materialized(middle)
            XCTAssertEqual(again, reference, name)
            XCTAssertEqual(subject.serials, [1, 1, 1, 2], name)
            try await replaceSource()
            let previous = await subject.materialized(try await subject.payload("b.bin"))
            XCTAssertEqual(previous, try Self.solidRARItem("b.bin"), name)
            XCTAssertEqual(subject.serials, [1, 1, 1, 2, 2, 3], name)
            await subject.close()
        }
    }

    /// 健全な書庫でも、どこが壊れた書庫でも、どの項目の後にどの項目を読んでも、新しい reader と同じ内容と失敗の理由になる。
    @MainActor func testSolidRARItemsReadTheSameAsWithANewReaderAfterAnyOtherItem() async throws {
        // 前のテストが残した reader は、最長 15 秒、予約を持ち続ける。
        try await waitForFreeHistory()
        var outcomes: [Outcome] = []
        for path in ["rar13/solid.rar", "rar15/solid.rar", "rar20/solid.rar", "rar4/solid_lz_rar300.rar", "rar4/r0-ppmd-solid.rar",
                     "rar5/file-copy-solid.rar"] {
            let original = try Self.fixture(path), directory = try ArchiveTestDirectory()
            for step in 0..<8 {
                var bytes = original
                if step > 0 { bytes[original.count * step / 8] ^= 0xff }
                let archive = directory.url.appendingPathComponent("\(step)-" + URL(fileURLWithPath: path).lastPathComponent)
                try bytes.write(to: archive)
                // 一覧が壊れて開けない書庫には、読む項目がない。
                guard let subject = try? Subject(archive, in: directory) else {
                    XCTAssertGreaterThan(step, 0, path)
                    continue
                }
                let payloads = Array(await subject.payloads().prefix(6))
                var expected: [Outcome] = []
                for payload in payloads { expected.append(try await subject.fresh(payload)) }
                for first in payloads.indices {
                    for second in payloads.indices {
                        for index in [first, second] {
                            let outcome = await subject.materialized(payloads[index])
                            XCTAssertEqual(outcome, expected[index], "\(path): \(step): \(payloads[index].path)")
                        }
                    }
                }
                // RAR 1.3 の reader だけは、直近の出力を持つ仕組みがない。
                if step == 0 { XCTAssertEqual(Self.reservedHistory > 0, path != "rar13/solid.rar", path) }
                subject.assertExclusiveUse()
                outcomes += expected
                await subject.close()
                try await waitForFreeHistory()
            }
        }
        // 読める項目と壊れた項目の両方を確かめている。
        XCTAssertGreaterThanOrEqual(outcomes.count { if case .bytes = $0 { true } else { false } }, 8, "\(outcomes)")
        XCTAssertGreaterThanOrEqual(outcomes.count { if case .failed = $0 { true } else { false } }, 8, "\(outcomes)")
    }

    /// 出力が直近の範囲に収まらない書庫も、健全でも後ろの項目が壊れていても、どの順番でも新しい reader と同じに読む。
    func testLargeSolidRARsReadTheSameInEveryOrder() async throws {
        for name in Self.solidRARs {
            let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR(name, in: directory)
            let subject = try Subject(archive, in: directory)
            try await verify(subject, name)
            XCTAssertEqual(subject.openCount, 1, name)
            await subject.close()
            // 末尾の近くは、x か y の圧縮したデータ。
            var bytes = try Data(contentsOf: archive)
            bytes[bytes.count - 300] ^= 0xff
            try bytes.write(to: archive)
            let damaged = try Subject(archive, in: directory), outcomes = try await verify(damaged, "damaged " + name)
            XCTAssertTrue(outcomes.contains { if case .failed = $0 { true } else { false } }, "\(name): \(outcomes)")
            await damaged.close()
        }
    }

    /// 直近の出力は一つの reader に 4 MiB まで。reader を手放すとき（文書を閉じる、時間切れ、取り消し）に、すべて返す。
    @MainActor func testReleasingTheReadersReturnsTheRecentOutput() async throws {
        for name in Self.solidRARs {
            try await waitForFreeHistory()
            let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR(name, in: directory)
            let subject = try Subject(archive, in: directory), materializer = subject.materializer
            let x = try await subject.payload("x.bin"), y = try await subject.payload("y.bin")
            XCTAssertEqual(Self.reservedHistory, 0, name)
            let first = await subject.materialized(y)
            XCTAssertEqual(first, try Self.solidRARItem("y.bin"), name)
            XCTAssertEqual(Self.reservedHistory, SolidOutputHistory.maximumPerGroup, name)
            // 一つ目を書き出している間に読み、二つの reader を残す。
            let gate = ScenarioGate()
            defer { gate.release() }
            let task = Task { await subject.materialized(x, didWrite: { _ in gate.pauseOnce() }) }
            try await waitUntil { gate.isEntered }
            let second = await subject.materialized(y)
            gate.release()
            let paused = await task.value, idle = await materializer.idleReaderCount
            XCTAssertEqual(second, first, name)
            XCTAssertEqual(paused, try Self.solidRARItem("x.bin"), name)
            XCTAssertEqual(idle, 2, name)
            XCTAssertEqual(Self.reservedHistory, 2 * SolidOutputHistory.maximumPerGroup, name)
            await subject.close()
            try await waitForFreeHistory()

            let expiring = try Subject(archive, in: directory, readerIdleInterval: .milliseconds(50)), reserved = Mutex(0)
            let outcome = await expiring.materialized(try await expiring.payload("y.bin"), didWrite: { _ in
                reserved.withLock { $0 = max($0, Self.reservedHistory) }
            })
            XCTAssertEqual(outcome, first, name)
            XCTAssertEqual(reserved.withLock { $0 }, SolidOutputHistory.maximumPerGroup, name)
            try await waitForFreeHistory()
            let remaining = await expiring.materializer.idleReaderCount
            XCTAssertEqual(remaining, 0, name)

            let progress = Progress(), cancelled = try await expiring.payload("x.bin")
            do {
                let url = try await expiring.materializer.materialize(cancelled, progress: progress, didWrite: { _ in progress.cancel() })
                XCTFail("取り消した読み取りが終わった: \(url)")
            } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            try await waitForFreeHistory()
            await expiring.close()
        }
    }

    /// すべての文書を合わせて 16 MiB まで。取れなかった文書も、直近の出力を持たずに同じ内容を読む。
    @MainActor func testDocumentsShareOneBudgetForTheRecentOutput() async throws {
        try await waitForFreeHistory()
        let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR("solid-rar4.rar.gz", in: directory)
        let subjects = try (0..<5).map { index in
            let copy = directory.url.appendingPathComponent("copy\(index).rar")
            try FileManager.default.copyItem(at: archive, to: copy)
            return try Subject(copy, in: directory)
        }
        let capacity = FinderArchiveLimits.previewSolidHistory.capacity
        XCTAssertEqual(capacity, 16 << 20)
        for (round, item) in ["y.bin", "x.bin", "a.bin", "y.bin"].enumerated() {
            for (index, subject) in subjects.enumerated() {
                let outcome = await subject.materialized(try await subject.payload(item))
                XCTAssertEqual(outcome, try Self.solidRARItem(item), "\(index): \(item)")
                let readers = round == 0 ? index + 1 : subjects.count
                XCTAssertEqual(Self.reservedHistory, min(capacity, readers * SolidOutputHistory.maximumPerGroup), "\(index): \(item)")
            }
        }
        for subject in subjects {
            XCTAssertEqual(subject.openCount, 1)
            await subject.close()
        }
        try await waitForFreeHistory()
    }

    /// 直近の出力の予算を渡すのは、EntryMaterializer が残す reader だけ。session が渡すほかの reader は、どれも持たない。
    func testOnlyMaterializedReadersAreGivenTheHistoryBudget() async throws {
        for name in Self.solidRARs + ["independent-rar4.rar.gz"] {
            let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR(name, in: directory)
            let subject = try Subject(archive, in: directory), session = subject.session
            let payloads = Array(await subject.payloads().prefix(2))
            let previewed = try await session.resolveForPromiseExtraction(payloads, reusing: nil, solidHistory: FinderArchiveLimits.previewSolidHistory)
            XCTAssertTrue(try Self.historyBudget(XCTUnwrap(previewed.reader)) === FinderArchiveLimits.previewSolidHistory, name)
            let dragged = try await session.resolveForPromiseExtraction(payloads, reusing: nil)
            XCTAssertNil(try Self.historyBudget(XCTUnwrap(dragged.reader)), name)
            let extracted = try await session.resolveForExtraction(payloads)
            XCTAssertNil(try Self.historyBudget(extracted.reader), name)
            // 並列の展開の worker は、展開の reader から作る。
            XCTAssertNil(try Self.historyBudget(extracted.reader.reopenForFinder(workers: 2)), name)
            let snapshot = try await session.extractionSnapshot(), copy = try await session.extractionReader()
            XCTAssertNil(try Self.historyBudget(snapshot.reader), name)
            XCTAssertNil(try Self.historyBudget(copy), name)
            await subject.close()
        }
    }

    /// 書き出す間に予約された、直近の出力の最大値を返す。
    private func peakHistory(during body: (@escaping @Sendable (Int) -> Void) async throws -> Void) async throws -> Int {
        let peak = Mutex((writes: 0, reserved: 0))
        try await body { _ in peak.withLock { $0 = ($0.writes + 1, max($0.reserved, Self.reservedHistory)) } }
        let result = peak.withLock { $0 }
        XCTAssertGreaterThan(result.writes, 0)
        return max(result.reserved, Self.reservedHistory)
    }

    /// 全体の展開、drag、残さない reader での読み取りは、直近の出力を持たない。同じ書庫のプレビューは持つ。
    @MainActor func testExtractionAndDragKeepNoRecentOutput() async throws {
        for name in Self.solidRARs {
            try await waitForFreeHistory()
            let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR(name, in: directory)
            let subject = try Subject(archive, in: directory), session = subject.session, payloads = await subject.payloads()
            let entries = await session.entries(), last = try await subject.payload("y.bin")
            func output(_ name: String) throws -> URL {
                let url = directory.url.appendingPathComponent(name, isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                return url
            }
            let whole = try output("whole"), extraction = try await peakHistory { didWrite in
                let result = try await ExtractionService.extract(ExtractionSelection(entries: entries), from: session, to: whole, didWrite: didWrite)
                XCTAssertTrue(result.failures.isEmpty, "\(name): \(result.failures)")
            }
            XCTAssertEqual(extraction, 0, name)
            let single = try await peakHistory { didWrite in
                let outcome = try await subject.fresh(last, didWrite: didWrite)
                XCTAssertEqual(outcome, try Self.solidRARItem("y.bin"), name)
            }
            XCTAssertEqual(single, 0, name)

            // 末尾から逆に積み、worker が残した reader で前の項目へ戻る drag も含める。
            let dragged = try output("dragged"), queue = ArchivePromiseExtractionQueue()
            for order in [payloads, payloads.reversed()] {
                let folder = dragged.appendingPathComponent(order.first?.path ?? "", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                for payload in order {
                    let reserved = try await peakHistory { didWrite in
                        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                            queue.enqueue(.init(payload: payload, session: session, url: folder.appendingPathComponent(payload.path),
                                                progress: Progress(), didWrite: didWrite, completion: { error in
                                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                            }))
                        }
                    }
                    XCTAssertEqual(reserved, 0, "\(name): \(payload.path)")
                }
            }
            XCTAssertEqual(queue.readerReopenCount.withLock { $0 }, 1, name)

            // 残さない reader には渡さない。
            let unretained = try Subject(archive, in: directory, maximumIdleReaders: 0), item = try await unretained.payload("y.bin")
            let once = try await peakHistory { didWrite in
                let outcome = await unretained.materialized(item, didWrite: didWrite)
                XCTAssertEqual(outcome, try Self.solidRARItem("y.bin"), name)
            }
            XCTAssertEqual(once, 0, name)
            await unretained.close()

            let preview = try await peakHistory { didWrite in
                let outcome = await subject.materialized(last, didWrite: didWrite)
                XCTAssertEqual(outcome, try Self.solidRARItem("y.bin"), name)
            }
            XCTAssertEqual(preview, SolidOutputHistory.maximumPerGroup, name)
            await subject.close()
        }
        try await waitForFreeHistory()
    }

    /// 7z と、solid group の外の RAR の項目は、プレビューでも直近の出力を持たない。
    @MainActor func testPreviewsOutsideSolidRARGroupsKeepNoRecentOutput() async throws {
        try await waitForFreeHistory()
        let directory = try ArchiveTestDirectory(), sevenZip = directory.url.appendingPathComponent("solid.7z")
        try Self.write((0..<4).map { (name: "item\($0).bin", data: Self.data($0, count: 400_000 + $0)) }, to: sevenZip, format: .sevenZip,
                       options: .init(sevenZipSolid: .on()))
        for archive in [sevenZip, try Self.writeRAR("independent-rar5.rar.gz", in: directory), try Self.writeRAR("independent-rar4.rar.gz", in: directory)] {
            let subject = try Subject(archive, in: directory), payloads = Array(await subject.payloads().prefix(2)), title = archive.lastPathComponent
            for payload in payloads.reversed() {
                let reserved = try await peakHistory { didWrite in
                    let outcome = await subject.materialized(payload, didWrite: didWrite), reference = try await subject.fresh(payload)
                    XCTAssertEqual(outcome, reference, "\(title): \(payload.path)")
                }
                XCTAssertEqual(reserved, 0, "\(title): \(payload.path)")
            }
            await subject.close()
        }
    }

    /// 暗号化した項目の出力は残さない。パスワードを開くときに渡しても、後から入力しても、新しい reader と同じに読む。
    @MainActor func testEncryptedSolidRARKeepsNoRecentOutput() async throws {
        let password = "key🔑", directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("encrypted.rar")
        try Self.fixture("rar4/kaito-password-nonbmp-solid.rar").write(to: archive)
        for asks in [false, true] {
            try await waitForFreeHistory()
            let subject = try Subject(archive, in: directory, password: asks ? nil : password)
            subject.session.setPasswordPrompt(PasswordPrompts.fixed(password))
            let entries = await subject.session.entries(), payloads = await subject.payloads()
            XCTAssertTrue(entries.allSatisfy(\.isEncrypted))
            XCTAssertGreaterThanOrEqual(entries.count { $0.solidGroup == 0 }, 2)
            for payload in payloads + payloads.reversed() {
                let reserved = try await peakHistory { didWrite in
                    let outcome = await subject.materialized(payload, didWrite: didWrite), reference = try await subject.fresh(payload)
                    XCTAssertEqual(outcome, reference, payload.path)
                    guard case .bytes = outcome else { return XCTFail("\(outcome)") }
                }
                XCTAssertEqual(reserved, 0, payload.path)
            }
            XCTAssertEqual(subject.openCount, 1)
            await subject.close()
        }
    }

    /// session が reader を開き直した後（変更後の再読込、分割巻の移動）も、残した reader は直近の出力を持つ。
    @MainActor func testReadersOpenedAfterTheSessionReopensKeepTheRecentOutput() async throws {
        let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR("solid-rar4.rar.gz", in: directory)
        let parts = directory.url.appendingPathComponent("parts", isDirectory: true)
        try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: false)
        let bytes = try Data(contentsOf: archive), half = bytes.count / 2
        try bytes.prefix(half).write(to: parts.appendingPathComponent("split.rar.001"))
        try bytes.dropFirst(half).write(to: parts.appendingPathComponent("split.rar.002"))
        func check(_ subject: Subject, _ message: String) async throws {
            try await waitForFreeHistory()
            for item in ["y.bin", "x.bin"] {
                let outcome = await subject.materialized(try await subject.payload(item))
                XCTAssertEqual(outcome, try Self.solidRARItem(item), "\(message): \(item)")
                XCTAssertEqual(Self.reservedHistory, SolidOutputHistory.maximumPerGroup, "\(message): \(item)")
            }
            XCTAssertEqual(Set(subject.serials.suffix(2)).count, 1, message)
        }
        let reloaded = try Subject(archive, in: directory)
        try await check(reloaded, "opened")
        try await reloaded.session.reloadAfterMutation()
        // 前の世代の reader は、次に読むときに手放す。
        for item in ["y.bin", "x.bin"] {
            let outcome = await reloaded.materialized(try await reloaded.payload(item))
            XCTAssertEqual(outcome, try Self.solidRARItem(item), item)
            XCTAssertEqual(Self.reservedHistory, SolidOutputHistory.maximumPerGroup, item)
        }
        XCTAssertEqual(reloaded.serials, [1, 1, 2, 2])
        await reloaded.close()

        let moved = directory.url.appendingPathComponent("moved", isDirectory: true)
        let split = try Subject(parts.appendingPathComponent("split.rar.001"), in: directory)
        XCTAssertNotNil(split.session.volumeLayout)
        try FileManager.default.moveItem(at: parts, to: moved)
        let followed = try await split.session.followDeferredMove(to: moved.appendingPathComponent("split.rar.001"))
        XCTAssertTrue(followed)
        try await check(split, "moved")
        await split.close()
        try await waitForFreeHistory()
    }

    /// 開いたときと違う指定では KaitoKit が拒否する。直近の出力を持たない reader で、同じ内容を読む。
    func testReaderReopenedWithOtherOpeningOptionsReadsWithoutTheRecentOutput() throws {
        let directory = try ArchiveTestDirectory(), archive = try Self.writeRAR("solid-rar4.rar.gz", in: directory)
        let options = ReaderOptions.kaitoFinder(), reader = try ArchiveReader.openForFinder(url: archive, options: options)
        let budget = FinderArchiveLimits.previewSolidHistory, entry = try XCTUnwrap(reader.entries.first { $0.name == "y.bin" })
        var smaller = options, encrypted = options
        smaller.limits.maxDictionarySize /= 2
        encrypted.password = "secret"
        for (openingOptions, keeps) in [(options, true), (smaller, false), (encrypted, false)] {
            let reopened = try reader.reopenForFinder(openingOptions: openingOptions, solidHistory: budget)
            let actual = try Self.historyBudget(reopened)
            XCTAssertTrue(keeps ? actual === budget : actual == nil)
            XCTAssertEqual(.bytes(try reopened.read(entry)), try Self.solidRARItem("y.bin"))
        }
    }
}
