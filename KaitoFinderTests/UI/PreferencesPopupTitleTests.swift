import AppKit
import GyoshukuKit
import UniformTypeIdentifiers
import XCTest
@testable import KaitoFinder

/// ポップアップの項目名と並びを、製品側の表を読まずに固定する。項目の番号がそのまま保存する値を選ぶため、
/// 名前だけでなく並びの変化も検出する。
nonisolated final class PreferencesPopupTitleTests: XCTestCase {
    private struct Titles {
        let ja: [String], en: [String]

        init(ja: [String], en: [String]) { self.ja = ja; self.en = en }
        init(_ both: [String]) { self.init(ja: both, en: both) }

        subscript(_ language: String) -> [String] { language == "ja" ? ja : en }
    }

    private static let formats = ["ZIP", "tar", "tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tar.lz", "tar.lzma", "tar.lz4", "tar.br",
                                  "tar.lzfse", "tar.Z", "Apple Archive", "7z", "LHA"]
    private static let filters = Titles(ja: ["なし", "自動", "x86 (BCJ)", "ARM64", "Delta"], en: ["None", "Automatic", "x86 (BCJ)", "ARM64", "Delta"])
    /// 無圧縮と 0〜9。
    private static let levelsFromNone = Titles(
        ja: ["圧縮しない", "0（最速）", "1", "2", "3", "4", "5", "6（デフォルト）", "7", "8", "9（最高）"],
        en: ["None", "0 (Fastest)", "1", "2", "3", "4", "5", "6 (Default)", "7", "8", "9 (Maximum)"])
    /// 無圧縮と 1〜9。
    private static let levelsFromNoneToOne = Titles(
        ja: ["圧縮しない", "1（最速）", "2", "3", "4", "5", "6（デフォルト）", "7", "8", "9（最高）"],
        en: ["None", "1 (Fastest)", "2", "3", "4", "5", "6 (Default)", "7", "8", "9 (Maximum)"])
    private static let levelsFromZero = Titles(ja: Array(levelsFromNone.ja.dropFirst()), en: Array(levelsFromNone.en.dropFirst()))
    private static let levelsFromOne = Titles(ja: Array(levelsFromNoneToOne.ja.dropFirst()), en: Array(levelsFromNoneToOne.en.dropFirst()))
    private static let zstdLevels = Titles(
        ja: ["1（最速）", "2", "3（デフォルト）"] + (4...18).map(String.init) + ["19（最高）"],
        en: ["1 (Fastest)", "2", "3 (Default)"] + (4...18).map(String.init) + ["19 (Maximum)"])

    @MainActor func testEveryPreferencesPopupKeepsItsTitlesAndOrder() throws {
        for language in ["ja", "en"] {
            let suite = try ArchivePreferencesTestDefaults()
            let controller = PreferencesWindowController(store: ArchivePreferencesStore(defaults: suite.defaults),
                bundle: try LocalizationAcceptance.bundle(language),
                hardware: ArchiveHardware(processors: 3, memory: 64 << 30, automaticThreads: 2))
            defer { controller.close() }
            let popups: [(String, NSPopUpButton, Titles)] = [
                ("defaultFormat", controller.defaultFormatPopup, Titles(Self.formats)),
                ("saveBehavior", controller.saveBehaviorPopup,
                 Titles(ja: ["すぐに書き込む", "保存時にまとめて書き込む"], en: ["Immediately", "Together When Saving"])),
                ("openingBehavior", controller.openingBehaviorPopup,
                 Titles(ja: ["macOSの設定に従う", "新しいタブ", "新しいウインドウ"], en: ["Follow macOS Settings", "New Tab", "New Window"])),
                ("folderOpening", controller.folderOpeningPopup,
                 Titles(ja: ["フォルダに移動", "その場で展開"], en: ["Enter Folder", "Expand in Place"])),
                ("additionPosition", controller.additionPositionPopup,
                 Titles(ja: ["末尾", "先頭（編集のたびに全体を書き直す）"], en: ["At the end", "At the beginning (rewrite the entire archive on every edit)"])),
                ("tarCarriedOwnerIDs", controller.tarCarriedOwnerIDsPopup,
                 Titles(ja: ["そのまま保つ", "0に戻す（編集のたびに全体を書き直す）"], en: ["Keep unchanged", "Reset to 0 (rewrite the entire archive on every edit)"])),
                ("zipMethod", controller.zipMethodPopup,
                 Titles(ja: ["Deflate（デフォルト）", "無圧縮", "BZip2", "LZMA", "XZ", "Zstandard", "PPMd"],
                        en: ["Deflate (Default)", "No compression", "BZip2", "LZMA", "XZ", "Zstandard", "PPMd"])),
                ("sevenZipMethod", controller.sevenZipMethodPopup,
                 Titles(ja: ["LZMA2（デフォルト）", "LZMA", "Deflate", "BZip2", "PPMd"], en: ["LZMA2 (Default)", "LZMA", "Deflate", "BZip2", "PPMd"])),
                ("sevenZipFilter", controller.sevenZipFilterPopup,
                 Titles(ja: ["なし（デフォルト）"] + Self.filters.ja.dropFirst(), en: ["None (Default)"] + Self.filters.en.dropFirst())),
                ("lhaMethod", controller.lhaMethodPopup, Titles(ja: ["lh5（デフォルト）", "lh6", "lh7"], en: ["lh5 (Default)", "lh6", "lh7"])),
                ("sevenZipLevel", controller.sevenZipLevelPopup, Self.levelsFromNone),
                ("lhaLevel", controller.lhaLevelPopup, Self.levelsFromNoneToOne),
                ("tarXZLevel", controller.tarXZLevelPopup, Self.levelsFromZero),
                ("tarZstdLevel", controller.tarZstdLevelPopup, Self.zstdLevels),
                ("tarLzipLevel", controller.tarLzipLevelPopup, Self.levelsFromZero),
                ("tarLZMALevel", controller.tarLZMALevelPopup, Self.levelsFromZero),
                ("extractionDestination", controller.extractionDestinationPopup,
                 Titles(ja: ["アーカイブと同じディレクトリ内", "場所を選択…"], en: ["In the same directory as the archive", "into…"])),
                ("folderPolicy", controller.folderPolicyPopup,
                 Titles(ja: ["常に", "複数の項目があるとき", "作らない"], en: ["Always", "When there are multiple top-level items", "Never"])),
                ("afterExpansion", controller.afterExpansionPopup,
                 Titles(ja: ["アーカイブをそのままにする", "アーカイブをゴミ箱に入れる"], en: ["Leave the archive alone", "Move the archive to the Trash"])),
                ("compressionThreads", controller.compressionThreadsPopup,
                 Titles(ja: ["自動（2）", "1", "2", "3"], en: ["Automatic (2)", "1", "2", "3"])),
                ("dictionaryLimit", controller.dictionaryLimitPopup, Titles(["1 GiB", "8 GiB"])),
                ("powerPolicy", controller.powerPolicyPopup,
                 Titles(ja: ["低電力モードで並列数を減らす", "低電力モードや高温時に並列数を減らす", "常にすべてのコアを使う"],
                        en: ["Reduce threads in Low Power Mode", "Reduce threads in Low Power Mode or when hot", "Always use all cores"]))
            ]
            for (name, popup, titles) in popups {
                XCTAssertEqual(popup.itemTitles, titles[language], "\(language) \(name)")
            }
            // 一覧に加え忘れたポップアップも検出する。
            var views = controller.tabController.tabViewItems.compactMap(\.viewController?.view), found = Set<ObjectIdentifier>()
            views += controller.compressionTabView.tabViewItems.compactMap(\.view)
            while let view = views.popLast() {
                if let popup = view as? NSPopUpButton { found.insert(ObjectIdentifier(popup)) }
                views += view.subviews
            }
            XCTAssertEqual(found, Set(popups.map { ObjectIdentifier($0.1) }), language)
        }
    }

    @MainActor func testLevelPopupFollowsEverySelectedMethod() throws {
        for language in ["ja", "en"] {
            let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
            let controller = PreferencesWindowController(store: store, bundle: try LocalizationAcceptance.bundle(language))
            defer { controller.close() }
            for method in ArchivePreferences.SevenZipMethod.allCases {
                store.preferences.sevenZipMethod = method
                let expected = [.lzma2, .lzma, .copy].contains(method) ? Self.levelsFromNone : Self.levelsFromNoneToOne
                XCTAssertEqual(controller.sevenZipLevelPopup.itemTitles, expected[language], "\(language) \(method)")
            }
            for method in ArchivePreferences.LhaMethod.allCases {
                store.preferences.lhaMethod = method
                XCTAssertEqual(controller.lhaLevelPopup.itemTitles, Self.levelsFromNoneToOne[language], "\(language) \(method)")
            }
        }
    }

    @MainActor func testSavePanelPopupsKeepTheirTitlesAndOrder() throws {
        let directory = try ArchiveTestDirectory(), source = directory.url.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        for language in ["ja", "en"] {
            let suite = try ArchivePreferencesTestDefaults()
            let save = ArchiveSavePanel(sources: [source], defaults: suite.defaults, bundle: try LocalizationAcceptance.bundle(language))
            let streams = [".gz", ".bz2", ".xz", ".zst", ".lz", ".lzma", ".lz4", ".br", ".lzfse", ".Z"]
            XCTAssertEqual(save.formatPopup.itemTitles,
                           Self.formats + ["", language == "ja" ? "1 ファイルの圧縮" : "Single-file compression"] + streams, language)
            XCTAssertEqual(save.sevenZipFilterPopup.itemTitles, Self.filters[language], language)
            func select(_ format: String) throws {
                save.formatPopup.selectItem(at: try XCTUnwrap(Self.formats.firstIndex(of: format)))
                save.changeFormat(save.formatPopup)
            }
            func checkLevels(_ methods: [(String, Titles)], _ format: String) throws {
                try select(format)
                XCTAssertEqual(save.methodPopup.itemTitles, methods.map(\.0), "\(language) \(format)")
                for (index, (method, levels)) in methods.enumerated() {
                    save.methodPopup.selectItem(at: index)
                    save.changeMethod(save.methodPopup)
                    XCTAssertEqual(save.levelPopup.itemTitles, levels[language], "\(language) \(format) \(method)")
                }
            }
            try checkLevels([("Deflate", Self.levelsFromNoneToOne), ("BZip2", Self.levelsFromNoneToOne), ("LZMA", Self.levelsFromNone),
                             ("XZ", Self.levelsFromNone), ("Zstandard", Self.zstdLevels), ("PPMd", Self.levelsFromNoneToOne)], "ZIP")
            try checkLevels([("LZMA2", Self.levelsFromNone), ("LZMA", Self.levelsFromNone), ("Deflate", Self.levelsFromNoneToOne),
                             ("BZip2", Self.levelsFromNoneToOne), ("PPMd", Self.levelsFromNoneToOne)], "7z")
            try checkLevels([("lh5", Self.levelsFromNoneToOne), ("lh6", Self.levelsFromNoneToOne), ("lh7", Self.levelsFromNoneToOne)], "LHA")
            for (format, levels) in [("tar.gz", Self.levelsFromOne), ("tar.bz2", Self.levelsFromOne), ("tar.xz", Self.levelsFromZero),
                                     ("tar.zst", Self.zstdLevels), ("tar.lz", Self.levelsFromZero), ("tar.lzma", Self.levelsFromZero)] {
                try checkLevels([], format)
                XCTAssertEqual(save.levelPopup.itemTitles, levels[language], "\(language) \(format)")
            }
        }
    }

    @MainActor func testViewOptionsPopupsKeepTheirTitlesAndOrder() throws {
        for language in ["ja", "en"] {
            let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
            let controller = ArchiveViewOptionsController(store: store, bundle: try LocalizationAcceptance.bundle(language), mainWindow: { nil })
            controller.window?.setFrameAutosaveName("")
            defer { controller.close() }
            XCTAssertEqual(controller.iconSizePopup.itemTitles, language == "ja" ? ["小", "大"] : ["Small", "Large"], language)
            XCTAssertEqual(controller.textSizePopup.itemTitles, ["10", "11", "12", "13", "14", "15", "16"], language)
            for (index, size) in [ArchivePreferences.ListIconSize.small, .large].enumerated() {
                store.preferences.listIconSize = size
                XCTAssertEqual(controller.iconSizePopup.indexOfSelectedItem, index, "\(language) \(size)")
                controller.iconSizePopup.selectItem(at: 1 - index)
                controller.iconSizePopup.sendAction(controller.iconSizePopup.action, to: controller.iconSizePopup.target)
                XCTAssertEqual(store.preferences.listIconSize, size == .small ? .large : .small, "\(language) \(size)")
            }
        }
    }

    /// 形式・方式・内部タブの名前は、どの言語でも同じ表記を使う。
    @MainActor func testFormatAndMethodNamesAreTheSameInEveryLanguage() throws {
        let methods: [(CompressionCapability.Method, String)] = [
            (.deflate, "Deflate"), (.bzip2, "BZip2"), (.lzma, "LZMA"), (.xz, "XZ"), (.lzma2, "LZMA2"), (.zstd, "Zstandard"), (.ppmd, "PPMd"),
            (.lh5, "lh5"), (.lh6, "lh6"), (.lh7, "lh7")
        ]
        for language in LocalizationAcceptance.languages {
            let bundle = try LocalizationAcceptance.bundle(language)
            XCTAssertEqual(ArchiveSavePanelController.formats.map { ArchiveSavePanelController.title(for: $0, bundle: bundle) }, Self.formats, language)
            XCTAssertEqual(methods.map { $0.0.title(bundle: bundle) }, methods.map(\.1), language)
        }
        XCTAssertEqual(PreferencesViewModel.CompressionTab.allCases.map(\.title), ["ZIP", "7z", "tar", "LHA"])
    }

    /// 保存パネルへ渡す種類。拡張子が二重の tar 系には、保存用に宣言した専用の種類を使う。
    @MainActor func testSavePanelContentTypesStayFixed() throws {
        let formats: [(GyoshukuKit.ArchiveFormat, type: String, explicit: String)] = [
            (.zip, "public.zip-archive", "public.zip-archive"),
            (.tar, "public.tar-archive", "public.tar-archive"),
            (.tarGzip, "com.shunnag.KaitoFinder.save-tar-gzip", "org.gnu.gnu-zip-archive"),
            (.tarBzip2, "com.shunnag.KaitoFinder.save-tar-bzip2", "public.bzip2-archive"),
            (.tarXZ, "com.shunnag.KaitoFinder.save-tar-xz", "org.tukaani.xz-archive"),
            (.tarZstd, "com.shunnag.KaitoFinder.save-tar-zstd", "org.zstandard.zstd-archive"),
            (.tarLzip, "com.shunnag.KaitoFinder.save-tar-lzip", "com.shunnag.KaitoFinder.lzip-archive"),
            (.tarLZMA, "com.shunnag.KaitoFinder.save-tar-lzma", "org.tukaani.lzma-archive"),
            (.tarLZ4, "com.shunnag.KaitoFinder.save-tar-lz4", "com.shunnag.KaitoFinder.lz4-archive"),
            (.tarBrotli, "com.shunnag.KaitoFinder.save-tar-brotli", "com.shunnag.KaitoFinder.brotli-archive"),
            (.tarLZFSE, "com.shunnag.KaitoFinder.save-tar-lzfse", "com.shunnag.KaitoFinder.lzfse-archive"),
            (.tarCompress, "com.shunnag.KaitoFinder.save-tar-compress", "public.z-archive"),
            (.appleArchive, "com.apple.archive", "com.apple.archive"),
            (.sevenZip, "org.7-zip.7-zip-archive", "org.7-zip.7-zip-archive"),
            (.lha, "com.shunnag.KaitoFinder.lzh-archive", "com.shunnag.KaitoFinder.lzh-archive")
        ]
        XCTAssertEqual(formats.map(\.0), ArchiveSavePanelController.formats)
        for (format, type, explicit) in formats {
            XCTAssertEqual(ArchiveSavePanelController.contentType(for: format), try XCTUnwrap(UTType(type), type))
            XCTAssertEqual(ArchiveSavePanelController.explicitFilenameContentType(for: format), try XCTUnwrap(UTType(explicit), explicit))
        }
        let streams: [(SingleStreamFormat, String)] = [
            (.gzip, "org.gnu.gnu-zip-archive"), (.bzip2, "public.bzip2-archive"), (.xz, "org.tukaani.xz-archive"), (.zstd, "org.zstandard.zstd-archive"),
            (.lzip, "com.shunnag.KaitoFinder.lzip-archive"), (.lzma, "org.tukaani.lzma-archive"), (.lz4, "com.shunnag.KaitoFinder.lz4-archive"),
            (.brotli, "com.shunnag.KaitoFinder.brotli-archive"), (.lzfse, "com.shunnag.KaitoFinder.lzfse-archive"), (.compress, "public.z-archive")
        ]
        XCTAssertEqual(streams.map(\.0), ArchiveCreationPlan.singleStreamFormats)
        for (format, type) in streams {
            XCTAssertEqual(ArchiveSavePanelController.contentType(for: format), try XCTUnwrap(UTType(type), type))
        }
        // 一覧だけに加える別名。名前欄で選べる種類として渡し、出力の種類には使わない。
        let aliases = try ["public.lha-archive", "org.gnu.gnu-zip-tar-archive", "com.shunnag.KaitoFinder.save-tbz", "org.tukaani.tar-xz-archive",
                           "com.shunnag.KaitoFinder.save-taz"].map { try XCTUnwrap(UTType($0), $0) }
        XCTAssertEqual(ArchiveSavePanelController.panelContentTypes,
                       try (formats.map(\.type) + streams.map(\.1)).map { try XCTUnwrap(UTType($0), $0) } + aliases)
    }
}
