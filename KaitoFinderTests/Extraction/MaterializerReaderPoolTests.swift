import AppKit
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 一つの文書の項目を続けて実体化したとき（クイックルック・サイドバー・サムネイル・「開く」）に、どの順番で読んでも、項目ごとに
/// reader を作り直して読むのと同じ内容と失敗の理由になることを確かめる。
/// 書庫は GyoshukuKit の writer で作り、ほかの形式は KaitoKit の Fixtures（TestPaths.kaitoKitFixtures）を使う。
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

        init(_ archive: URL, in directory: ArchiveTestDirectory, password: String? = nil) throws {
            self.directory = directory
            session = try ArchiveSession(url: archive, password: password)
            materializer = EntryMaterializer(session: session,
                temporaryDirectory: .init(root: directory.url.appendingPathComponent("preview")))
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

        func materialized(_ payload: ArchiveEntryPayload) async -> Outcome {
            do {
                let url = try await materializer.materialize(payload, progress: Progress())
                let data = try Data(contentsOf: url)
                await EntryMaterializer.discard(url)
                return .bytes(data)
            } catch { return .failed(String(describing: error)) }
        }

        /// 新しい reader を作って、同じ項目を同じ条件で読む。
        func fresh(_ payload: ArchiveEntryPayload) async throws -> Outcome {
            let url = try references.create().appendingPathComponent("item")
            do {
                try ArchiveCopyOut.check(try await ExtractionService.extract([payload], from: session, to: url,
                    progress: Progress(), promisedItem: payload, readOnly: true))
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

    private static func write(_ items: [(name: String, data: Data)], to url: URL, format: GyoshukuKit.ArchiveFormat,
                              options: WriterOptions = .init()) throws {
        let writer = try ArchiveWriter.create(url: url, format: format, options: options)
        for item in items { try writer.add(data: item.data, as: item.name) }
        try writer.finish()
    }

    private static func fixture(_ path: String) throws -> Data {
        let url = TestPaths.kaitoKitFixtures.appendingPathComponent(path)
        if FileManager.default.fileExists(atPath: url.path) { return try Data(contentsOf: url) }
        let encoded = try Data(contentsOf: url.appendingPathExtension("b64"))
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), path)
        guard path.hasSuffix(".gz"), !path.hasSuffix(".tar.gz") else { return bytes }
        // 大きなイメージは KaitoKit 側の規約どおり gzip + base64 で収録されている。
        let gzip = try ArchiveReader.open(data: bytes, options: .kaitoFinder())
        return try gzip.read(XCTUnwrap(gzip.entries.first, path))
    }

    /// 順方向、逆方向、同じ項目の繰り返し、離れた項目への行き来のどれでも、作り直した reader と同じ結果になる。
    /// 項目が多い書庫では、先頭と末尾から四つずつを読む。
    @discardableResult private func verify(_ subject: Subject, _ message: String, contents: [String: Data]? = nil) async throws -> [Outcome] {
        var payloads = await subject.payloads()
        if payloads.count > 8 { payloads = Array(payloads.prefix(4) + payloads.suffix(4)) }
        var expected: [Outcome] = []
        for payload in payloads { expected.append(try await subject.fresh(payload)) }
        XCTAssertTrue(expected.contains { if case .bytes = $0 { true } else { false } }, "\(message): \(expected)")
        if let contents {
            XCTAssertEqual(expected, payloads.map { contents[$0.path].map(Outcome.bytes) }, message)
        }
        let forward = Array(payloads.indices)
        let distant = zip(forward, forward.reversed()).prefix((forward.count + 1) / 2).flatMap { [$0, $1] }
        for index in forward + forward.reversed() + [0, 0] + distant where expected.indices.contains(index) {
            let outcome = await subject.materialized(payloads[index])
            XCTAssertEqual(outcome, expected[index], "\(message): \(payloads[index].path)")
        }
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
            let subject = try Subject(archive, in: directory, password: options.password)
            try await verify(subject, name, contents: contents)
            await subject.close()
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
        let subject = try Subject(archive, in: directory, password: password)
        try await verify(subject, path)
        await subject.close()
        return subject.session.format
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
            let subject = try Subject(archive, in: directory)
            let outcomes = try await verify(subject, name)
            XCTAssertTrue(outcomes.contains { if case .failed = $0 { true } else { false } }, "\(name): \(outcomes)")
            await subject.close()
        }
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
        await subject.close()
    }

    @MainActor func testReadsAfterACancelledReadReturnWholeEntries() async throws {
        let items = (0..<4).map { (name: "item\($0).bin", data: Self.data($0, count: 400_000 + $0)) }
        for cancelsTask in [false, true] {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("solid.7z")
            try Self.write(items, to: archive, format: .sevenZip, options: .init(sevenZipSolid: .on()))
            let subject = try Subject(archive, in: directory), payloads = await subject.payloads()
            let before = await subject.materialized(payloads[0])
            XCTAssertEqual(before, .bytes(items[0].data))
            try await cancelRead(of: payloads[1], in: subject, cancelsTask: cancelsTask)
            for index in [1, 2, 0, 3] {
                let outcome = await subject.materialized(payloads[index])
                XCTAssertEqual(outcome, .bytes(items[index].data), "\(index)")
            }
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

    /// 指定した範囲の読み取りを、release() するまで止める。
    private final class GatedSource: ByteSource {
        private let source: FileByteSource
        private let gated: Range<UInt64>
        private let state = Mutex((waiting: 0, open: false))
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

        func release() {
            state.withLock { $0.open = true }
            opened.signal()
        }
    }

    /// サムネイル二つとプレビュー一つの本文を同時に読んでも、それぞれの内容になる。
    @MainActor func testTwoThumbnailsAndAPreviewReadAtTheSameTime() async throws {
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
        source.release()
        await preview.task?.value
        try await waitUntil { provider.isIdle }
        XCTAssertEqual(thumbnails, ["a.png": items[1].data, "b.png": items[2].data])
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(item.previewItemURL)), items[3].data)
        await preview.close().value
        await provider.cancelAll().value
        await subject.close()
    }
}
