import Foundation
import GyoshukuKit
import KaitoKit
import XCTest
@testable import KaitoFinder

/// 出力形式ごとの答えを、一つの表と今ある入口だけで固定する。製品側の一覧や switch のまとめ方が変わっても、この表は変えない。
/// 形式を足すと row の switch が compile error になり、表へ答えを書くまで通らない。
nonisolated final class ArchiveFormatTraitsTests: XCTestCase {
    private typealias Format = GyoshukuKit.ArchiveFormat

    /// `ArchiveImportTransaction.publish` が `.update` で選ぶ経路。
    private enum Route { case updater, spliced, refused }

    private struct Row {
        let primary: String
        let accepted: [String]
        let reader: KaitoKit.ArchiveFormat
        /// tar 系。`:` と `\` を名前に許すのも、今は tar 系だけ（Apple Archive は許さない）。
        var isTar = false
        /// 拡張子が違っても、公開後の名前で検証した reader を引き継ぐ。
        var adoptsAnyName = false
        var route = Route.refused
        var drainsBeforeCommit = false
        var commitCopiesAdditions = false
        let single: ArchiveCapabilities.Mode?
        let split: ArchiveCapabilities.Mode?
        var stream: SingleStreamFormat? = nil
    }

    private static let formats: [Format] = [.zip, .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLzip, .tarLZMA, .tarLZ4,
                                            .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive, .sevenZip, .lha]

    private static func row(_ format: Format) -> Row {
        switch format {
        case .zip: .init(primary: "zip", accepted: ["zip"], reader: .zip, adoptsAnyName: true, drainsBeforeCommit: true,
                         single: .inPlace, split: .inPlace)
        case .tar: .init(primary: "tar", accepted: ["tar"], reader: .tar, isTar: true, route: .updater,
                         single: .update(.tar), split: .rewrite(.tar))
        case .tarGzip: .init(primary: "tar.gz", accepted: ["tar.gz", "tgz"], reader: .tar, isTar: true, route: .spliced,
                             commitCopiesAdditions: true, single: .update(.tarGzip), split: .rewrite(.tarGzip), stream: .gzip)
        case .tarBzip2: .init(primary: "tar.bz2", accepted: ["tar.bz2", "tbz2", "tbz"], reader: .tar, isTar: true, route: .spliced,
                              commitCopiesAdditions: true, single: .update(.tarBzip2), split: .rewrite(.tarBzip2), stream: .bzip2)
        case .tarXZ: .init(primary: "tar.xz", accepted: ["tar.xz", "txz"], reader: .tar, isTar: true, route: .spliced,
                           commitCopiesAdditions: true, single: .update(.tarXZ), split: .rewrite(.tarXZ), stream: .xz)
        case .tarZstd: .init(primary: "tar.zst", accepted: ["tar.zst", "tzst"], reader: .tar, isTar: true,
                             commitCopiesAdditions: true, single: .rewrite(.tarZstd), split: .rewrite(.tarZstd), stream: .zstd)
        case .tarLzip: .init(primary: "tar.lz", accepted: ["tar.lz"], reader: .tar, isTar: true,
                             commitCopiesAdditions: true, single: .rewrite(.tarLzip), split: .rewrite(.tarLzip), stream: .lzip)
        case .tarLZMA: .init(primary: "tar.lzma", accepted: ["tar.lzma"], reader: .tar, isTar: true,
                             commitCopiesAdditions: true, single: .rewrite(.tarLZMA), split: .rewrite(.tarLZMA), stream: .lzma)
        case .tarLZ4: .init(primary: "tar.lz4", accepted: ["tar.lz4"], reader: .tar, isTar: true,
                            commitCopiesAdditions: true, single: .rewrite(.tarLZ4), split: .rewrite(.tarLZ4), stream: .lz4)
        case .tarBrotli: .init(primary: "tar.br", accepted: ["tar.br", "tbr"], reader: .tar, isTar: true,
                               commitCopiesAdditions: true, single: .rewrite(.tarBrotli), split: .rewrite(.tarBrotli), stream: .brotli)
        case .tarLZFSE: .init(primary: "tar.lzfse", accepted: ["tar.lzfse"], reader: .tar, isTar: true,
                              commitCopiesAdditions: true, single: .rewrite(.tarLZFSE), split: .rewrite(.tarLZFSE), stream: .lzfse)
        // 既定の拡張子は大文字の Z、受理する拡張子は小文字で持つ。
        case .tarCompress: .init(primary: "tar.Z", accepted: ["tar.z", "taz"], reader: .tar, isTar: true,
                                 commitCopiesAdditions: true, single: .rewrite(.tarCompress), split: .rewrite(.tarCompress), stream: .compress)
        case .appleArchive: .init(primary: "aar", accepted: ["aar", "yaa"], reader: .appleArchive, adoptsAnyName: true,
                                  single: nil, split: nil)
        case .sevenZip: .init(primary: "7z", accepted: ["7z"], reader: .sevenZip, adoptsAnyName: true, route: .updater,
                              drainsBeforeCommit: true, single: .update(.sevenZip), split: .rewrite(.sevenZip))
        case .lha: .init(primary: "lzh", accepted: ["lzh", "lha"], reader: .lha, route: .updater,
                         drainsBeforeCommit: true, commitCopiesAdditions: true, single: .update(.lha), split: .rewrite(.lha))
        }
    }

    private static let table = formats.map { ($0, row($0)) }

    private func url(_ name: String) -> URL { URL(fileURLWithPath: "/tmp/" + name) }

    private func archive(_ format: Format, in directory: ArchiveTestDirectory, name: String? = nil) throws -> URL {
        let url = directory.url.appendingPathComponent(name ?? "sample." + Self.row(format).primary)
        let writer = try ArchiveWriter.create(url: url, format: format)
        try writer.add(data: Data("payload".utf8), as: "file.txt")
        try writer.finish()
        return url
    }

    // MARK: 拡張子

    func testTableCoversEveryOutputFormat() {
        XCTAssertEqual(Set(Self.formats).count, Self.formats.count)
        XCTAssertEqual(Self.formats, ArchivePreferences.formats)
    }

    func testExtensionsAndNameRules() {
        let spellings = Self.table.flatMap { $0.1.accepted } + ["gz", "bz2", "xz", "zst", "lz", "lzma", "lz4", "br", "lzfse", "z", "tlz", "tar.sz", "cpio.gz"]
        XCTAssertEqual(Set(spellings).count, spellings.count, "一つの拡張子を二つの形式で受理しない")
        for (format, row) in Self.table {
            XCTAssertEqual(ArchiveCreationPlan.filenameExtension(for: format), row.primary)
            XCTAssertEqual(ArchiveCreationPlan(sources: [], destination: url("x"), format: format).filenameExtension, row.primary)
            XCTAssertEqual(ArchiveCreationPlan.acceptedExtensions(for: format), row.accepted)
            for spelling in spellings {
                for name in ["x." + spelling, "x." + spelling.uppercased()] {
                    XCTAssertEqual(ArchiveCreationPlan.hasAcceptedExtension(url(name), for: format), row.accepted.contains(spelling),
                                   "\(format): \(name)")
                }
            }
            XCTAssertEqual(format.isTarFamily, row.isTar, "\(format)")
            XCTAssertEqual(format.allowsColonsAndBackslashes, row.isTar, "\(format)")
        }
    }

    @MainActor func testFormatFromExtension() throws {
        for (format, row) in Self.table {
            guard let stream = row.stream else { continue }
            XCTAssertEqual(ArchiveCreationPlan.archiveFormat(for: stream), format)
            XCTAssertEqual("tar." + ArchiveCreationPlan.filenameExtension(for: stream), row.primary)
        }
        XCTAssertEqual(Set(Self.table.compactMap { $0.1.stream }), Set(ArchiveCreationPlan.singleStreamFormats))
        // 作成形式の設定は既定の拡張子で保存し、大文字と小文字も区別して読み戻す。
        let defaults = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: defaults.defaults)
        for (format, row) in Self.table {
            defaults.defaults.set(row.primary, forKey: ArchivePreferencesStore.Key.defaultFormat)
            XCTAssertEqual(store.preferences.defaultFormat, format)
        }
        defaults.defaults.set("tar.z", forKey: ArchivePreferencesStore.Key.defaultFormat)
        XCTAssertEqual(store.preferences.defaultFormat, .zip)
    }

    func testArchiveStemRemovesOneWrapper() {
        let outer = ["gz", "bz2", "xz", "zst", "lz4", "lzma", "lz", "br", "lzfse", "sz", "Z"]
        let wrappers = outer.map { "tar." + $0 } + outer.map { "cpio." + $0 }
        for wrapper in wrappers {
            for spelling in [wrapper, wrapper.lowercased(), wrapper.uppercased()] {
                XCTAssertEqual(ArchiveCreationPlan.archiveStem(for: url("photos.2024." + spelling)), "photos.2024", spelling)
                // 名前が拡張子だけなら空になるので、既定の名前を使う。
                XCTAssertEqual(ArchiveCreationPlan.archiveStem(for: url("." + spelling)), String(localized: "アーカイブ"), spelling)
            }
        }
        for single in Self.table.flatMap({ $0.1.accepted }).filter({ !$0.contains(".") }) + ["cpio", "gz", "rar"] {
            XCTAssertEqual(ArchiveCreationPlan.archiveStem(for: url("photos.2024." + single)), "photos.2024", single)
            // 単独の拡張子は Foundation の規則で外す。ドットで始まる名前だけのファイルは名前のまま残る。
            XCTAssertEqual(ArchiveCreationPlan.archiveStem(for: url("." + single)), "." + single)
        }
        for name in ["photos.tar.gz.bak", "photos.zip.gz", "photostar.gz"] {
            XCTAssertEqual(ArchiveCreationPlan.archiveStem(for: url(name)), url(name).deletingPathExtension().lastPathComponent)
        }
    }

    // MARK: 検証と引き継ぎ

    func testPublishedNames() {
        for (format, row) in Self.table {
            for spelling in row.accepted + [row.primary] {
                XCTAssertTrue(ArchiveVerifiedOutput.usesPublishedName(url("x." + spelling), format: format), "\(format): \(spelling)")
            }
            for name in ["x", "x.bin", "x.gz"] {
                XCTAssertEqual(ArchiveVerifiedOutput.usesPublishedName(url(name), format: format), row.adoptsAnyName, "\(format): \(name)")
            }
            for name in ["x." + row.primary + ".001", "x.z01", "x.cue"] {
                XCTAssertFalse(ArchiveVerifiedOutput.usesPublishedName(url(name), format: format), "\(format): \(name)")
            }
        }
    }

    func testVerificationExpectsTheReaderFormatOfEveryOutput() throws {
        let directory = try ArchiveTestDirectory()
        for source: Format in [.zip, .tar, .tarGzip, .appleArchive, .sevenZip, .lha] {
            let reader = try ArchiveReader.open(url: archive(source, in: directory))
            XCTAssertEqual(reader.format, Self.row(source).reader)
            let projection = ArchiveOutputProjection(projected: reader.entries, mode: .inPlace)
            for (format, row) in Self.table {
                XCTAssertEqual(projection.validationFailure(reader, format: format), row.reader == reader.format ? nil
                    : .format(expected: String(describing: row.reader), actual: String(describing: reader.format)), "\(source) → \(format)")
            }
        }
    }

    func testProjectionAcceptsUpdateOnlyForFormatsWithAnUpdater() {
        for (format, row) in Self.table {
            let updating = ArchiveOutputProjection(projected: [], mode: .update(format))
            if row.route == .refused {
                XCTAssertThrowsError(try updating.validate(entries: []), "\(format)") {
                    XCTAssertEqual($0 as? ArchiveEditError, .staleSelection)
                }
            } else {
                XCTAssertNoThrow(try updating.validate(entries: []), "\(format)")
            }
            XCTAssertNoThrow(try ArchiveOutputProjection(projected: [], mode: .rewrite(format)).validate(entries: []), "\(format)")
        }
    }

    // MARK: 更新の経路と進捗

    func testUpdateRouteOfEveryFormat() throws {
        struct Opened: Error {}
        for (format, row) in Self.table {
            let directory = try ArchiveTestDirectory(), archive = try archive(format, in: directory)
            let original = try Data(contentsOf: archive)
            // 区切り単位の更新だけが session の reader を要る。updater のない形式は、どちらでも開く前に断る。
            func opensUpdater(_ reader: sending ArchiveReader?) throws -> Bool {
                do {
                    try ArchiveImportTransaction.publish(archive: archive, mode: .update(format), options: .init(), progress: Progress(),
                        ledger: ArchiveWriteProgress.forTesting(plan: .init(counted: 0, additions: [], itemCount: 0, carriedBytes: 0, changesExisting: false)),
                        willOpenUpdater: { throw Opened() }, willPublish: nil, sessionReader: reader,
                        expectedOutput: .init(projected: [], mode: .update(format))) { _ in XCTFail("\(format)") }
                    XCTFail("\(format)")
                } catch is Opened { return true }
                catch ArchiveEditError.staleSelection { return false }
                return false
            }
            XCTAssertEqual(try opensUpdater(nil), row.route == .updater, "\(format)")
            XCTAssertEqual(try opensUpdater(CompressedTarFixture.open(archive)), row.route != .refused, "\(format)")
            XCTAssertEqual(ArchiveCapabilities.Mode.update(format).reusesSessionReader, row.route == .spliced, "\(format)")
            XCTAssertFalse(ArchiveCapabilities.Mode.rewrite(format).reusesSessionReader, "\(format)")
            XCTAssertEqual(try Data(contentsOf: archive), original)
        }
    }

    func testProgressBudgetsOfEveryFormat() {
        let added: UInt64 = 40 << 20, carried: UInt64 = 12 << 20, archive: UInt64 = 8 << 20
        let options = WriterOptions(compressionThreads: 4)
        for (format, row) in Self.table {
            func total(_ branch: ArchiveWriteProgress.Branch, changesExisting: Bool = true) -> UInt64 {
                let progress = Progress()
                ArchiveWriteProgress.forTesting(progress: progress, plan: .init(counted: 2, additions: [added], itemCount: 3,
                    carriedBytes: carried, changesExisting: changesExisting)).begin(branch, archiveBytes: archive, options: options)
                // 件数の 2 と公開の 1 を除く。
                return UInt64(progress.totalUnitCount) - 3
            }
            let limit = options.maximumPendingInputBytes(for: format), drain = max(1, min(added, limit))
            let copied = row.commitCopiesAdditions ? added : 0
            XCTAssertEqual(total(.writer(format)), added + drain, "\(format)")
            XCTAssertEqual(total(.updater(format, processesAdditionsAtCommit: false)),
                           added + (row.drainsBeforeCommit ? drain : 0) + copied + archive, "\(format)")
            XCTAssertEqual(total(.updater(format, processesAdditionsAtCommit: true)), added + copied + archive, "\(format)")
            XCTAssertEqual(total(.updater(format, processesAdditionsAtCommit: true), changesExisting: false),
                           added + max(1_000, copied), "\(format)")
            XCTAssertEqual(total(.rewriter(format, readsAdditionsDuringCommit: true)),
                           1 + carried + added + min(carried + added, limit), "\(format)")
            XCTAssertEqual(total(.rewriter(format, readsAdditionsDuringCommit: false)),
                           added + carried + min(carried + added, limit), "\(format)")
        }
    }

    // MARK: 編集可否

    func testNoticesAndResolvedModes() {
        for (format, row) in Self.table {
            let update = ArchiveCapabilities(mode: .update(format)), rewrite = ArchiveCapabilities(mode: .rewrite(format))
            // 検査の結果がない圧縮 tar と 7z は、全体を再圧縮すると知らせる。ほかの更新は知らせない。
            let notifies = row.route == .spliced || format == .sevenZip
            for onSave in [false, true] {
                let notice = onSave ? String(localized: "保存するとアーカイブ全体を再圧縮します")
                    : String(localized: "編集するとアーカイブ全体を再圧縮します")
                XCTAssertEqual(update.editNotice(options: .init(), onSave: onSave), notifies ? notice : nil, "\(format)")
                XCTAssertEqual(rewrite.editNotice(options: .init(), onSave: onSave), notice, "\(format)")
            }
            XCTAssertEqual(ArchiveCapabilities.Mode.update(format).resolved(with: .init()), .update(format))
            XCTAssertEqual(ArchiveCapabilities.Mode.update(format).resolved(with: .init(carriedTarOwnerIDs: .reset)),
                           row.isTar ? .rewrite(format) : .update(format))
            XCTAssertEqual(ArchiveCapabilities.Mode.update(format).resolved(with: .init(additionPlacement: .beginning)), .rewrite(format))
        }
    }

    func testInspectionOfSingleArchives() throws {
        for (format, row) in Self.table {
            let directory = try ArchiveTestDirectory(), archive = try archive(format, in: directory)
            let reader = try ArchiveReader.open(url: archive, options: .kaitoFinder())
            XCTAssertEqual(reader.format, row.reader)
            for capability in [ArchiveCapabilities.inspect(reader: reader, url: archive),
                               ArchiveCapabilities.inspect(url: archive, format: reader.format)] {
                XCTAssertEqual(capability.mode, row.single, "\(format)")
                XCTAssertEqual(capability.refusal, row.single == nil ? .format(row.reader.displayName) : nil, "\(format)")
                XCTAssertEqual(capability.compressedTarAssessment != nil, row.route == .spliced, "\(format)")
                XCTAssertEqual(capability.sevenZipAssessment != nil, format == .sevenZip, "\(format)")
                XCTAssertFalse(capability.splitSave)
            }
        }
    }

    /// 分割巻の名前を持つ一巻だけの tar は書き直す。圧縮 tar はこの名前でも更新する。
    func testInspectionOfALoneVolumeName() throws {
        for format: Format in [.tar, .tarGzip, .tarBzip2, .tarXZ] {
            let directory = try ArchiveTestDirectory()
            let archive = try archive(format, in: directory, name: "single." + Self.row(format).primary + ".001")
            let capability = ArchiveCapabilities.inspect(url: archive, format: .tar)
            XCTAssertEqual(capability.mode, format == .tar ? .rewrite(.tar) : .update(format), "\(format)")
            XCTAssertNil(capability.refusal)
        }
    }

    func testInspectionOfSplitArchives() throws {
        for (format, row) in Self.table {
            let fixture = try SplitArchiveFixture(format)
            let reader = try ArchiveReader.open(url: fixture.archive, options: .kaitoFinder())
            XCTAssertEqual(reader.format, row.reader, "\(format)")
            XCTAssertNotNil(reader.volumeSet, "\(format)")
            let capability = ArchiveCapabilities.inspect(reader: reader, url: fixture.archive, splitEditing: .onSave)
            XCTAssertEqual(capability.mode, row.split, "\(format)")
            XCTAssertEqual(capability.refusal, row.split == nil ? .format(row.reader.displayName) : nil, "\(format)")
            XCTAssertEqual(capability.splitSave, row.split != nil, "\(format)")
            XCTAssertNil(capability.compressedTarAssessment)
        }
    }

    /// 書き手のない外側の圧縮は、単一の書庫でも分割セットでも、内側の tar ではなく外側を含む名前で断る。
    func testInspectionRefusesAnOuterFormatWithoutAWriter() throws {
        let directory = try ArchiveTestDirectory(), tar = try archive(.tar, in: directory)
        let bytes = try FramedSnappyFixture.frame(Data(contentsOf: tar))
        let single = directory.url.appendingPathComponent("wrapped.tar.sz")
        try bytes.write(to: single)
        let reader = try ArchiveReader.open(url: single, options: .kaitoFinder())
        XCTAssertEqual(reader.format, .tar)
        XCTAssertEqual(ArchiveCapabilities.inspect(reader: reader, url: single).refusal, .format("tar.sz"))
        let size = (bytes.count + 1) / 2
        for (index, offset) in stride(from: 0, to: bytes.count, by: size).enumerated() {
            try bytes.subdata(in: offset..<min(offset + size, bytes.count))
                .write(to: directory.url.appendingPathComponent("split.tar.sz.00\(index + 1)"))
        }
        let first = directory.url.appendingPathComponent("split.tar.sz.001")
        let split = try ArchiveReader.open(url: first, options: .kaitoFinder())
        XCTAssertEqual(split.format, .tar)
        XCTAssertNotNil(split.volumeSet)
        XCTAssertEqual(ArchiveCapabilities.inspect(reader: split, url: first, splitEditing: .onSave).refusal, .format("tar.sz"))
    }
}
