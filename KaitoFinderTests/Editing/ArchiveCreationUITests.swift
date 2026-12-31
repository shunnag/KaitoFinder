import AppKit
import GyoshukuKit
import KaitoKit
import UniformTypeIdentifiers
import XCTest
@testable import KaitoFinder

/// 新規作成と変換の保存パネル（ArchiveSavePanelController・ArchiveSavePanel）の形式・圧縮レベル・拡張子、Finder のサービスからの
/// 圧縮、変換の通知、独立した進捗パネルを確かめる。設定は ArchivePreferencesTestDefaults に分ける。Presented… のテストは
/// KAITOFINDER_NATIVE_SAVE_REQUEST があるときだけ実際のパネルを操作する。観測点は presentationHandlerForTesting ほか。
nonisolated final class ArchiveCreationUITests: XCTestCase {
    @MainActor func testCompressionLevelMappingRoundTripsEveryChoice() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        let save = ArchiveSavePanel(sources: [], store: store)
        let creator = ArchiveCreationController(store: store)
        for (index, level) in save.controller.levels.enumerated() {
            save.levelPopup.selectItem(at: index)
            XCTAssertTrue(save.levelPopup.sendAction(save.levelPopup.action, to: save.levelPopup.target))
            XCTAssertEqual(save.controller.level, level)
            XCTAssertEqual(save.controller.selectedLevelIndex, index)
            let plan = creator.creationPlan(sources: [], destination: URL(fileURLWithPath: "/tmp/test.zip"),
                                             format: .zip, level: save.controller.level)
            XCTAssertEqual(plan.options.compressionMethod, level == .none ? .stored : .deflate)
            XCTAssertEqual(plan.options.deflateLevel, level == .none ? 6 : level.rawValue)
        }
        XCTAssertEqual(store.preferences.zipLevel, 6)
        XCTAssertEqual(store.preferences.zipMethod, .deflate)
    }

    @MainActor func testInitialCompressionLevelUsesExactPreference() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        let expected: [ArchiveSavePanelController.Level] = (1...9).map { ArchiveSavePanelController.Level(rawValue: $0)! }
        for value in 1...9 {
            for format in [GyoshukuKit.ArchiveFormat.zip, .tarGzip, .tarBzip2] {
                store.preferences.defaultFormat = format
                store.preferences.zipLevel = value
                store.preferences.tarGzipLevel = value
                store.preferences.tarBzip2Level = value
                let controller = ArchiveSavePanelController(store: store)
                XCTAssertEqual(controller.level, expected[value - 1])
                XCTAssertEqual(controller.levels[controller.selectedLevelIndex], expected[value - 1])
            }
        }
        store.preferences.defaultFormat = .zip
        store.preferences.zipMethod = .stored
        XCTAssertEqual(ArchiveSavePanelController(store: store).level, .none)
    }

    @MainActor func testFormatChangeRemembersLevelsAndDisablesFormatsWithoutLevels() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        store.preferences.zipLevel = 9
        store.preferences.tarGzipLevel = 1
        let save = ArchiveSavePanel(sources: [], store: store)
        XCTAssertEqual(save.controller.level, .maximum)
        save.controller.selectLevel(at: 2)
        for (index, format) in ArchiveSavePanelController.formats.enumerated() {
            save.formatPopup.selectItem(at: index)
            XCTAssertTrue(save.formatPopup.sendAction(save.formatPopup.action, to: save.formatPopup.target))
            XCTAssertEqual(save.levelPopup.isEnabled, ![.tar, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive].contains(format))
            XCTAssertEqual(save.levelPopup.numberOfItems, save.controller.levels.count)
            XCTAssertEqual(save.levelPopup.indexOfSelectedItem, save.controller.selectedLevelIndex)
            switch format {
            case .zip: XCTAssertEqual(save.controller.level, .two)
            case .tarGzip:
                XCTAssertEqual(save.controller.level, .fast)
                XCTAssertFalse(save.controller.levels.contains(.none))
            case .tarBzip2:
                XCTAssertEqual(save.controller.level, .maximum)
                XCTAssertFalse(save.controller.levels.contains(.none))
            case .tarZstd:
                XCTAssertEqual(save.controller.level, .three)
                XCTAssertFalse(save.controller.levels.contains(.none))
            case .tar, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive: XCTAssertEqual(save.controller.level, .normal)
            case .tarXZ, .tarLzip, .tarLZMA, .sevenZip, .lha:
                XCTAssertEqual(save.controller.level, .normal)
                save.controller.selectLevel(at: 0)
                XCTAssertEqual(save.controller.level, format == .sevenZip || format == .lha ? .none : .zero)
            }
        }
        XCTAssertEqual(store.preferences.zipLevel, 9)
        XCTAssertEqual(store.preferences.tarGzipLevel, 1)
    }

    @MainActor func testPanelLevelOverridesStoredZIPAndPreservesOtherWriterPreferences() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        store.preferences.zipMethod = .stored
        store.preferences.zipSkipsCompressedTypes = false
        store.preferences.tarPreservesOwnerIDs = true
        let creator = ArchiveCreationController(store: store)
        let zip = creator.creationPlan(sources: [], destination: URL(fileURLWithPath: "/tmp/test.zip"), format: .zip, level: .high)
        XCTAssertEqual(zip.options.compressionMethod, .deflate)
        XCTAssertEqual(zip.options.deflateLevel, 8)
        XCTAssertFalse(zip.options.useCompressionHeuristic)
        for level in [ArchiveSavePanelController.Level.fast, .normal, .high, .maximum] {
            let tar = creator.creationPlan(sources: [], destination: URL(fileURLWithPath: "/tmp/test.tar.gz"), format: .tarGzip, level: level)
            XCTAssertEqual(tar.options.deflateLevel, level.rawValue)
            XCTAssertTrue(tar.options.preserveOwnerIDs)
        }
    }

    @MainActor func testCreationUsesConfirmedPanelChoiceWithoutPersistingLevel() async throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        let directory = try ArchiveTestDirectory(), creator = ArchiveCreationController(store: store)
        let source = directory.url.appendingPathComponent("repeated.txt")
        let bytes = Data(repeating: 0x61, count: 8192)
        try bytes.write(to: source)
        let destination = directory.url.appendingPathComponent("stored.zip")
        creator.destinationHandler = { save, _ in
            save.levelPopup.selectItem(at: 0)
            save.changeLevel(save.levelPopup)
            return destination
        }
        let result = try await creator.create(sources: [source])
        XCTAssertEqual(result, destination)
        let entry = try XCTUnwrap(ArchiveReader.open(url: destination).entries.first)
        XCTAssertEqual(entry.compressedSize, UInt64(bytes.count))
        XCTAssertEqual(store.preferences.zipMethod, .deflate)
        XCTAssertEqual(store.preferences.zipLevel, 6)
    }

    private final class Preferences {
        let name = "KaitoFinder-CreationTests-" + UUID().uuidString
        let defaults: UserDefaults
        init() throws { defaults = try XCTUnwrap(UserDefaults(suiteName: name)) }
        deinit { defaults.removePersistentDomain(forName: name) }
    }

    @MainActor func testSavePanelPopupUpdatesTheSelectedContentType() throws {
        let preferences = try Preferences()
        let save = ArchiveSavePanel(sources: [URL(fileURLWithPath: "/tmp/a.jpg")], defaults: preferences.defaults)
        let cases: [(GyoshukuKit.ArchiveFormat, String, String)] = [
            (.zip, "zip", "public.zip-archive"), (.tar, "tar", "public.tar-archive"),
            (.tarGzip, "tar.gz", "com.shunnag.KaitoFinder.save-tar-gzip"),
            (.tarBzip2, "tar.bz2", "com.shunnag.KaitoFinder.save-tar-bzip2"), (.tarXZ, "tar.xz", "com.shunnag.KaitoFinder.save-tar-xz"),
            (.tarZstd, "tar.zst", "com.shunnag.KaitoFinder.save-tar-zstd"),
            (.tarLzip, "tar.lz", "com.shunnag.KaitoFinder.save-tar-lzip"),
            (.tarLZMA, "tar.lzma", "com.shunnag.KaitoFinder.save-tar-lzma"),
            (.tarLZ4, "tar.lz4", "com.shunnag.KaitoFinder.save-tar-lz4"),
            (.tarBrotli, "tar.br", "com.shunnag.KaitoFinder.save-tar-brotli"),
            (.tarLZFSE, "tar.lzfse", "com.shunnag.KaitoFinder.save-tar-lzfse"),
            (.tarCompress, "tar.Z", "com.shunnag.KaitoFinder.save-tar-compress"),
            (.appleArchive, "aar", "com.apple.archive"),
            (.sevenZip, "7z", "org.7-zip.7-zip-archive"), (.lha, "lzh", "com.shunnag.KaitoFinder.lzh-archive")
        ]
        XCTAssertTrue(save.formatPopup.target === save)
        for (index, value) in cases.enumerated() {
            let (format, suffix, identifier) = value
            save.formatPopup.selectItem(at: index)
            XCTAssertTrue(save.formatPopup.sendAction(save.formatPopup.action, to: save.formatPopup.target))
            let type = try XCTUnwrap(UTType(identifier) ?? UTType(filenameExtension: suffix))
            XCTAssertNotEqual(type, .data)
            XCTAssertEqual(save.controller.format, format)
            XCTAssertEqual(save.controller.allowedContentTypes, [type])
            XCTAssertEqual(save.panel.currentContentType, type)
            XCTAssertEqual(save.panel.allowedContentTypes,
                           ArchiveSavePanelController.panelContentTypes)
        }
        XCTAssertEqual(save.formatPopup.itemTitles, ["ZIP", "tar", "tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tar.lz", "tar.lzma", "tar.lz4", "tar.br", "tar.lzfse", "tar.Z", "Apple Archive", "7z", "LHA"])
    }

    @MainActor func testSavePanelValidatesTarGzipFilenameExtensions() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        store.preferences.defaultFormat = .tarGzip
        let save = ArchiveSavePanel(sources: [], store: store), list = ".tar.gz, .tgz"
        XCTAssertThrowsError(try save.panel(save.panel, validate: URL(fileURLWithPath: "/tmp/result.gz"))) {
            XCTAssertEqual(($0 as NSError).userInfo[NSLocalizedDescriptionKey] as? String,
                           String(localized: "この形式のファイル名は次の拡張子で終わる必要があります: \(list)"))
        }
        for name in ["result.tar.gz", "result.tgz", "result.TAR.GZ", "result.TGZ"] {
            XCTAssertNoThrow(try save.panel(save.panel, validate: URL(fileURLWithPath: "/tmp/" + name)))
        }
    }

    @MainActor func testSavePanelRemembersEveryFormatInAnIsolatedDefaultsSuite() throws {
        let preferences = try Preferences()
        let suffixes = ArchivePreferences.formats.map { ArchiveCreationPlan.filenameExtension(for: $0) }
        let controller = ArchiveSavePanelController(defaults: preferences.defaults)
        XCTAssertEqual(controller.format, .zip)
        for (index, format) in ArchiveSavePanelController.formats.enumerated() {
            controller.selectFormat(at: index)
            XCTAssertEqual(preferences.defaults.string(forKey: "ArchiveCreationFormat"), suffixes[index])
            let restored = ArchiveSavePanelController(defaults: preferences.defaults)
            XCTAssertEqual(restored.format, format)
            XCTAssertEqual(restored.selectedIndex, index)
        }
    }

    @MainActor func testSavePanelUnknownRememberedFormatFallsBackToZIP() throws {
        let preferences = try Preferences()
        preferences.defaults.set("rar", forKey: "ArchiveCreationFormat")
        let controller = ArchiveSavePanelController(defaults: preferences.defaults)
        XCTAssertEqual(controller.format, .zip)
        XCTAssertEqual(controller.allowedContentTypes, [.zip])
        XCTAssertEqual(controller.selectedIndex, 0)
    }

    @MainActor func testFormatSwitchIgnoresInvalidIndices() throws {
        let preferences = try Preferences(), controller = ArchiveSavePanelController(defaults: preferences.defaults)
        controller.selectFormat(at: ArchivePreferences.formats.count - 1)
        controller.selectFormat(at: -1)
        controller.selectFormat(at: ArchivePreferences.formats.count)
        XCTAssertEqual(controller.format, .lha)
    }

    @MainActor func testSharedSavePanelDefaultsAndConversionName() throws {
        let directory = try ArchiveTestDirectory(), preferences = try Preferences()
        let source = directory.url.appendingPathComponent("a.jpg")
        try Data("image".utf8).write(to: source)
        let save = ArchiveSavePanel(sources: [source], defaults: preferences.defaults)
        XCTAssertEqual(save.panel.directoryURL?.standardizedFileURL.resolvingSymlinksInPath(), directory.url.resolvingSymlinksInPath())
        XCTAssertEqual(save.panel.nameFieldStringValue, "a.jpg.zip")
        XCTAssertTrue(save.panel.canCreateDirectories)
        XCTAssertTrue(save.panel.isExtensionHidden)
        let accessory = try XCTUnwrap(save.panel.accessoryView)
        var pending = [accessory], labels: [String] = []
        while let view = pending.popLast() {
            if let field = view as? NSTextField { labels.append(field.stringValue) }
            pending.append(contentsOf: view.subviews)
        }
        XCTAssertTrue(labels.contains(String(localized: "tar と LHA は暗号化できません")))
        XCTAssertEqual(labels.filter { $0 == String(localized: "フォーマット:") }, [String(localized: "フォーマット:")])
        XCTAssertEqual(save.formatPopup.accessibilityLabel(), String(localized: "フォーマット"))
        preferences.defaults.set("tar.gz", forKey: "ArchiveCreationFormat")
        let conversion = ArchiveSavePanel(sources: [source], existingURL: directory.url.appendingPathComponent("Original.tar.bz2"),
                                          defaults: preferences.defaults)
        XCTAssertEqual(conversion.panel.nameFieldStringValue, "Original.gz")
        XCTAssertEqual(conversion.controller.format, .tarGzip)
        XCTAssertEqual(conversion.formatPopup.indexOfSelectedItem, 2)
    }

    @MainActor func testSavePanelRowsUseColonsAndAccessibilityLabelsDoNot() throws {
        for language in ["ja", "en"] {
            let bundle = try LocalizationAcceptance.bundle(language)
            let fields = ArchivePasswordFields(format: .sevenZip,
                minimumLabelWidth: ArchiveSavePanel.minimumLabelWidth(bundle: bundle), bundle: bundle)
            let formats = NSPopUpButton(), levels = NSPopUpButton(), methods = NSPopUpButton(), filters = NSPopUpButton()
            let split = ArchiveSaveSplitControls(layout: nil, bundle: bundle)
            func note() -> NSTextField { ArchiveSavePanel.makeNote("", width: fields.width) }
            let accessory = ArchiveSavePanel.makeAccessoryView(formatPopup: formats, methodPopup: methods, levelPopup: levels,
                fixedLevelNote: note(), compatibilityNote: note(),
                sevenZipSolidCheckbox: NSButton(), sevenZipFilterPopup: filters, sevenZipSolidNote: note(),
                encryptionCheckbox: NSButton(), passwordFields: fields, encryptionNote: note(), splitControls: split, bundle: bundle)
            func labels(in view: NSView) -> [String] {
                (view as? NSTextField).map { [$0.stringValue] } ?? view.subviews.flatMap { labels(in: $0) }
            }
            let expected = language == "ja" ? ["フォーマット:", "圧縮方式:", "圧縮レベル:", "フィルタ:", "分割:"]
                : ["Format:", "Compression method:", "Compression level:", "Filter:", "Split:"]
            let visibleLabels = labels(in: accessory)
            for (popup, rowLabel) in zip([formats, methods, levels, filters, split.choices], expected) {
                XCTAssertEqual(visibleLabels.filter { $0 == rowLabel }, [rowLabel], language)
                XCTAssertTrue(rowLabel.hasSuffix(":"), language)
                let spoken = try XCTUnwrap(popup.accessibilityLabel(), language)
                XCTAssertEqual(spoken, String(rowLabel.dropLast()), language)
                XCTAssertFalse(spoken.contains(":"), language)
                XCTAssertFalse(spoken.contains("："), language)
            }
        }
    }

    @MainActor func testSavePanelAccessibilityLabelsStripLocalizedTrailingColons() {
        for label in ["Method:", "Method :", "Method\u{00a0}:", "Method："] {
            XCTAssertEqual(ArchiveSavePanel.accessibilityLabel(for: label), "Method")
        }
        XCTAssertEqual(ArchiveSavePanel.accessibilityLabel(for: "Method"), "Method")
        XCTAssertEqual(ArchiveSavePanel.accessibilityLabel(for: "Method: ZIP"), "Method: ZIP")
    }

    @MainActor func testFileMenuStartsWithCommandNAndDoesNotOpenUntitledDocuments() throws {
        preserveApplicationMenus()
        let delegate = AppDelegate(), menu = delegate.makeMenu()
        let file = try XCTUnwrap(menu.items.compactMap(\.submenu).first { $0.title == String(localized: "ファイル") })
        let first = try XCTUnwrap(file.items.first)
        XCTAssertEqual(first.title, String(localized: "新規アーカイブ…"))
        XCTAssertEqual(first.action, #selector(AppDelegate.newArchive(_:)))
        XCTAssertTrue(first.target === delegate)
        XCTAssertEqual(first.keyEquivalent, "n")
        XCTAssertEqual(first.keyEquivalentModifierMask, [.command])
        XCTAssertFalse(delegate.applicationShouldOpenUntitledFile(.shared))
    }

    @MainActor func testFinderServicesDeclarationAndObjectiveCSelector() throws {
        let root = TestPaths.repositoryRoot
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: root.appendingPathComponent("KaitoFinder/Info.plist")), format: nil) as? [String: Any])
        let services = try XCTUnwrap(plist["NSServices"] as? [[String: Any]])
        let service = try XCTUnwrap(services.first { $0["NSMessage"] as? String == "compressFiles" })
        XCTAssertEqual(service["NSSendFileTypes"] as? [String], ["public.item"])
        XCTAssertEqual(service["NSPortName"] as? String, "KaitoFinder")
        XCTAssertEqual(service["NSMenuItem"] as? [String: String], ["default": "KaitoFinderで圧縮"])
        XCTAssertEqual(service["NSRequiredContext"] as? [String: String], ["NSApplicationIdentifier": "com.apple.finder"])
        XCTAssertNil(plist["LSFileQuarantineEnabled"])
        XCTAssertTrue(AppDelegate().responds(to: #selector(AppDelegate.compressFiles(_:userData:error:))))
    }

    @MainActor func testFinderServicesReadFileAndFolderURLsFromPasteboard() throws {
        let directory = try ArchiveTestDirectory(), pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        guard pasteboard.setString("probe", forType: .string) else {
            throw XCTSkip("Named pasteboard service is unavailable in this environment")
        }
        let file = directory.url.appendingPathComponent("file.txt"), folder = directory.url.appendingPathComponent("folder", isDirectory: true)
        try Data("file".utf8).write(to: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL, folder as NSURL, NSURL(string: "https://example.com/archive.zip")!]))
        XCTAssertEqual(AppDelegate.filesToCompress(from: pasteboard), [file, folder])
    }

    @MainActor func testFinderCompressionRemovesDuplicateURLsPreservingOrder() throws {
        let directory = try ArchiveTestDirectory(), pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        guard pasteboard.setString("probe", forType: .string) else { throw XCTSkip("名前付きペーストボードを利用できない") }
        let first = directory.url.appendingPathComponent("first.txt"), second = directory.url.appendingPathComponent("second.txt")
        try Data().write(to: first)
        try Data().write(to: second)
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([first as NSURL, second as NSURL, first as NSURL]))
        XCTAssertEqual(AppDelegate.filesToCompress(from: pasteboard), [first, second])
    }

    @MainActor func testFinderCompressionDeduplicatesStandardizedSymlinkPathsKeepingFirstURL() throws {
        let directory = try ArchiveTestDirectory(), pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        guard pasteboard.setString("probe", forType: .string) else { throw XCTSkip("名前付きペーストボードを利用できない") }
        let file = directory.url.appendingPathComponent("file.txt"), link = directory.url.appendingPathComponent("link.txt")
        let second = directory.url.appendingPathComponent("second.txt")
        try Data().write(to: file)
        try Data().write(to: second)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let normalized = directory.url.appendingPathComponent("./file.txt")
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([link as NSURL, second as NSURL, file as NSURL, normalized as NSURL]))
        XCTAssertEqual(AppDelegate.filesToCompress(from: pasteboard), [link, second])
    }

    private func entry(encrypted: Bool) -> ArchiveEntry {
        archiveColumnEntry("file.txt", size: 1, compressed: 1, encrypted: encrypted, method: "stored")
    }

    @MainActor func testConversionNoticeIncludesFormatAndEncryptionParagraphOnlyWhenNeeded() throws {
        let app = Bundle(for: ArchiveDocument.self)
        for language in ["ja", "en"] {
            let bundle = try XCTUnwrap(Bundle(url: XCTUnwrap(app.url(forResource: language, withExtension: "lproj"))))
            let normal = ArchiveConversionNotice(formatName: "tar.bz2", entries: [entry(encrypted: false)], bundle: bundle)
            let encrypted = ArchiveConversionNotice(formatName: "7z", entries: [entry(encrypted: false), entry(encrypted: true)], bundle: bundle)
            let paragraph = String(localized: "新しいアーカイブの暗号化設定は、保存時に変更できます。", bundle: bundle)
            XCTAssertTrue(normal.messageText.contains("tar.bz2"))
            XCTAssertTrue(encrypted.messageText.contains("7z"))
            XCTAssertFalse(normal.informativeText.contains(paragraph))
            XCTAssertEqual(encrypted.informativeText, normal.informativeText + "\n\n" + paragraph)
            if language == "ja" {
                XCTAssertEqual(normal.messageText, "このtar.bz2アーカイブは変更できません")
                XCTAssertEqual(normal.informativeText, "中身と追加する項目で新しいアーカイブを作れます。元のアーカイブは変わりません。")
                XCTAssertEqual(String(localized: "アーカイブ", bundle: bundle) + ".zip", "アーカイブ.zip")
                XCTAssertEqual(ArchiveAlertText.informativeText("詳細", bundle: bundle), "詳細。")
                XCTAssertEqual(ArchiveAlertText.informativeText("詳細。\n", bundle: bundle), "詳細。")
                XCTAssertEqual(ArchiveAlertText.informativeText("Details.", bundle: bundle), "Details。")
                XCTAssertEqual(ArchiveAlertText.informativeText(".hidden.\n", bundle: bundle), ".hidden。")
            } else {
                XCTAssertEqual(normal.messageText, "This tar.bz2 archive cannot be modified")
                XCTAssertEqual(paragraph, "You can change the new archive’s encryption settings when you save it.")
                XCTAssertEqual(ArchiveAlertText.informativeText("Details", bundle: bundle), "Details.")
                XCTAssertEqual(ArchiveAlertText.informativeText("Details.\n", bundle: bundle), "Details.")
                XCTAssertEqual(ArchiveAlertText.informativeText(".hidden.\n", bundle: bundle), ".hidden.")
            }
            XCTAssertEqual(ArchiveAlertText.informativeText(" \n", bundle: bundle), "")
        }
    }

    @MainActor func testStandaloneProgressPanelFloatsAndFinishesWithoutAParent() throws {
        let progress = Progress(totalUnitCount: 2)
        let sheet = ExtractionProgressSheet(progress: progress, title: String(localized: "アーカイブを作成中…"), revealDelay: .zero)
        defer { sheet.finish() }
        sheet.beginStandalone()
        let panel = try XCTUnwrap(sheet.window)
        XCTAssertNil(panel.sheetParent)
        XCTAssertEqual(panel.level, .floating)
        XCTAssertTrue(panel.isVisible)
        XCTAssertEqual(panel.title, String(localized: "アーカイブを作成中…"))
        sheet.cancelExtraction(nil)
        XCTAssertTrue(progress.isCancelled)
        sheet.finish()
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor func testCompressedTarAliasesValidateAndPreserveDottedStems() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        for (format, extensions) in [(GyoshukuKit.ArchiveFormat.tarBzip2, ["tar.bz2", "tbz2", "tbz"]), (.tarXZ, ["tar.xz", "txz"])] {
            for ext in extensions {
                store.preferences.defaultFormat = format
                let save = ArchiveSavePanel(sources: [], store: store)
                let name = "photos.backup." + ext.uppercased()
                XCTAssertNoThrow(try save.panel(save.panel, validate: URL(fileURLWithPath: "/tmp/" + name)))
                XCTAssertThrowsError(try save.panel(save.panel, validate: URL(fileURLWithPath: "/tmp/plain." + (format == .tarXZ ? "xz" : "bz2"))))
                XCTAssertEqual(ArchiveSavePanelController.filenameStem(name, format: format), "photos.backup")
            }
        }
        for level in [ArchiveSavePanelController.Level.fast, .normal, .high, .maximum] {
            let base = WriterOptions(deflateLevel: 3, bzip2Level: 9, preserveOwnerIDs: true)
            let selected = level.applying(to: base, format: .tarBzip2)
            XCTAssertEqual(selected.bzip2Level, level.rawValue)
            XCTAssertEqual(selected.deflateLevel, 3)
            XCTAssertTrue(selected.preserveOwnerIDs)
        }
    }

    @MainActor func testFormatChangesReplaceOneWholeArchiveExtension() {
        for initial in ArchivePreferences.formats {
            for suffix in ArchiveCreationPlan.acceptedExtensions(for: initial) {
                for spelling in [suffix, suffix.uppercased()] {
                    for target in ArchivePreferences.formats {
                        XCTAssertEqual(ArchiveSavePanelController.filenameByChangingFormat(
                            "写真.2026.backup." + spelling, to: target),
                            "写真.2026.backup." + ArchiveCreationPlan.filenameExtension(for: target))
                    }
                }
            }
        }
        for name in ["photo.jpg", "report.backup", ".gitignore", ".zip", ".tar.gz", "日本語🗃️"] {
            XCTAssertEqual(ArchiveSavePanelController.filenameByChangingFormat(name, to: .tarXZ), name + ".tar.xz")
        }
        XCTAssertEqual(ArchiveSavePanelController.filenameByChangingFormat("source.zip.zip", to: .tarGzip), "source.zip.tar.gz")
        XCTAssertEqual(ArchiveSavePanelController.filenameByChangingFormat("source.tar.gz.zip", to: .sevenZip), "source.tar.gz.7z")
        XCTAssertEqual(ArchiveSavePanelController.filenameByChangingFormat("", to: .tarXZ), "")
    }

    @MainActor func testPresentedCompressedTarSavePanelAcceptsExactFilenameAndSwitchesFromEncryption() async throws {
        guard let request = TestEnvironment.value(.nativeSaveRequest) else {
            throw XCTSkip("Run Tools/verify_ui_integration.py for native Save confirmation")
        }
        let directory = try ArchiveTestDirectory()
        for format in [GyoshukuKit.ArchiveFormat.tarBzip2, .tarXZ, .tarGzip] {
            let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
            let save = ArchiveSavePanel(sources: [], store: store, reducesMotion: { false })
            save.panel.directoryURL = directory.url
            save.panel.prompt = "Save"
            save.panel.nameFieldStringValue = "review.zip"
            let accessory = try XCTUnwrap(save.panel.accessoryView)
            var response: NSApplication.ModalResponse?
            let initialHeight = accessory.fittingSize.height
            save.begin { response = $0 }
            defer { save.cancel() }
            try await scenarioWait { save.panel.isVisible && abs(accessory.frame.height - initialHeight) < 0.5 }
            save.encryptionCheckbox.performClick(nil)
            try await scenarioWait { save.passwordFields.passwordField.currentEditor() != nil }
            save.passwordFields.passwordField.stringValue = "temporary"
            save.formatPopup.selectItem(at: try XCTUnwrap(ArchivePreferences.formats.firstIndex(of: format)))
            save.changeFormat(save.formatPopup)
            try await scenarioWait {
                save.passwordFields.view.isHidden
                    && abs(accessory.frame.height - (accessory.subviews.first?.fittingSize.height ?? 0)) < 0.5
                    && UISnapshot.overflowViolations(in: accessory).isEmpty
            }
            XCTAssertNil(save.encryptionSettings.password)
            XCTAssertFalse(save.passwordFields.passwordField.isEnabled)
            XCTAssertNil(save.passwordFields.passwordField.currentEditor())
            XCTAssertTrue(save.levelPopup.isEnabled)
            XCTAssertTrue(UISnapshot.overflowViolations(in: accessory).isEmpty)
            let name = "review." + ArchiveCreationPlan.filenameExtension(for: format)
            try UISnapshot.render(accessory, name: "save-" + ArchiveCreationPlan.filenameExtension(for: format))
            NSApp.activate()
            let payload = try JSONSerialization.data(withJSONObject: ["pid": getpid(), "saveTitle": try XCTUnwrap(save.panel.prompt),
                                                                    "expectedName": "review"])
            try payload.write(to: URL(fileURLWithPath: request), options: .atomic)
            try await scenarioWait { response != nil }
            XCTAssertEqual(response, .OK)
            XCTAssertEqual(save.panel.url?.lastPathComponent, name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.url.appendingPathComponent(name).path))
        }
    }


    @MainActor func testPresentedSavePanelSwitchesEveryFormatWithoutDuplicatingExtensions() async throws {
        guard let request = TestEnvironment.value(.nativeSaveRequest) else {
            throw XCTSkip("Run Tools/verify_ui_integration.py for native Save confirmation")
        }
        let directory = try ArchiveTestDirectory()
        // file として圧縮した書庫は名前をそのまま残し、開いている書庫を変換するときは書庫の拡張子だけを置き換える。
        for (initial, conversion) in ArchivePreferences.formats.flatMap({ [($0, true), ($0, false)] }) {
            let originalName = initial == .tarXZ ? "review.TXZ" : initial == .tarBzip2 ? "review.TBZ"
                : "review." + ArchiveCreationPlan.filenameExtension(for: initial)
            let stem = conversion ? "review" : originalName
            let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
            store.preferences.defaultFormat = initial
            let source = directory.url.appendingPathComponent(originalName)
            let finalName = stem + "." + ArchiveCreationPlan.filenameExtension(for: initial)
            let destination = directory.url.appendingPathComponent(finalName)
            let original = Data("Source archive name verification".utf8)
            let existing = Data("Existing destination verification".utf8)
            if !conversion {
                try original.write(to: source)
                try existing.write(to: destination)
            }
            let save = ArchiveSavePanel(sources: conversion ? [] : [source], existingURL: conversion ? source : nil,
                                        store: store, reducesMotion: { false })
            save.panel.directoryURL = directory.url
            save.panel.prompt = "Save"
            let accessory = try XCTUnwrap(save.panel.accessoryView), height = accessory.fittingSize.height
            var response: NSApplication.ModalResponse?
            save.begin { response = $0 }
            defer { save.cancel() }
            try await scenarioWait { save.panel.isVisible && abs(accessory.frame.height - height) < 0.5 }
            for format in ArchivePreferences.formats + [.tarGzip, .tarXZ, .tarBzip2, .zip, initial] {
                save.formatPopup.selectItem(at: try XCTUnwrap(ArchivePreferences.formats.firstIndex(of: format)))
                save.changeFormat(save.formatPopup)
                try await scenarioWait {
                    abs(accessory.frame.height - (accessory.subviews.first?.fittingSize.height ?? 0)) < 0.5
                        && UISnapshot.overflowViolations(in: accessory).isEmpty
                }
                XCTAssertEqual(save.panel.currentContentType, ArchiveSavePanelController.contentType(for: format))
                XCTAssertFalse(save.encryptionSettings.password != nil)
                XCTAssertTrue(save.passwordFields.view.isHidden)
            }
            var confirmation: [String: Any] = ["pid": getpid(), "saveTitle": "Save", "expectedName": stem]
            if !conversion { confirmation["confirmationText"] = finalName }
            let payload = try JSONSerialization.data(withJSONObject: confirmation)
            try payload.write(to: URL(fileURLWithPath: request), options: .atomic)
            try await scenarioWait { response != nil }
            XCTAssertEqual(response, .OK)
            XCTAssertEqual(save.panel.url?.lastPathComponent, finalName)
            if !conversion {
                XCTAssertEqual(try Data(contentsOf: source), original)
                XCTAssertEqual(try Data(contentsOf: destination), existing)
            }
        }
    }

    @MainActor func testPresentedSavePanelPreservesTypedNamesAndConfirmsTheExactOverwrite() async throws {
        guard let request = TestEnvironment.value(.nativeSaveRequest) else {
            throw XCTSkip("Run Tools/verify_ui_integration.py for native Save confirmation")
        }
        for format in ArchivePreferences.formats {
            let extensions = ArchiveCreationPlan.acceptedExtensions(for: format)
            for suffix in extensions + extensions.map({ $0.uppercased() }) {
                let directory = try ArchiveTestDirectory()
                let enteredName = "report.backup." + suffix
                let destination = directory.url.appendingPathComponent(enteredName)
                let original = Data("Existing verification file".utf8)
                let overwrite = (format == .tarBzip2 && suffix == "tar.bz2") || (format == .tarXZ && suffix == "txz")
                if overwrite { try original.write(to: destination) }
                let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
                store.preferences.defaultFormat = format
                let save = ArchiveSavePanel(sources: [URL(fileURLWithPath: "/tmp/review")], store: store)
                save.panel.directoryURL = directory.url
                save.panel.prompt = "Save"
                var response: NSApplication.ModalResponse?
                save.begin { response = $0 }
                defer { save.cancel() }
                try await scenarioWait { save.panel.isVisible }
                var payload: [String: Any] = ["pid": getpid(), "saveTitle": "Save", "expectedName": "review", "enteredName": enteredName]
                if overwrite { payload["confirmationText"] = enteredName }
                try JSONSerialization.data(withJSONObject: payload).write(to: URL(fileURLWithPath: request), options: .atomic)
                try await scenarioWait { response != nil }
                XCTAssertEqual(response, .OK)
                XCTAssertEqual(save.panel.url?.lastPathComponent, enteredName)
                if overwrite { XCTAssertEqual(try Data(contentsOf: destination), original) }
                else { XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path)) }
            }
        }
    }

    @MainActor func testPresentedSavePanelSwitchesFormatsAfterEditingTheName() async throws {
        guard let path = TestEnvironment.value(.nativeSaveRequest) else {
            throw XCTSkip("Run Tools/verify_ui_integration.py for native Save confirmation")
        }
        let request = URL(fileURLWithPath: path), completed = request.deletingPathExtension().appendingPathExtension("done")
        let part = TestEnvironment.value(.nativeSavePart)?.split(separator: "/").compactMap { Int($0) } ?? [0, 1]
        guard part.count == 2, part[1] > 0 else { return XCTFail("Invalid part of the format pairs: \(part)") }
        let initials = ArchivePreferences.formats.enumerated().filter { $0.offset % part[1] == part[0] }.map(\.element)
        XCTAssertFalse(initials.isEmpty, "This part has no formats to check")
        // 拡張子全体を置き換えたあとに実際に見える名前と確定した URL を、ネイティブの上書き確認も含めて確かめる。
        for initial in initials {
            for target in ArchivePreferences.formats where target != initial {
                let outputExtension = ArchiveCreationPlan.filenameExtension(for: target)
                let enteredStem = initial == .sevenZip && target == .lha ? "写真.2026🗃️" : "edited.report"
                let enteredSuffix: String
                if target == .zip {
                    enteredSuffix = try XCTUnwrap(ArchiveCreationPlan.acceptedExtensions(for: initial).last).uppercased()
                } else if initial == .tarBzip2 && target == .tarXZ {
                    enteredSuffix = "TBZ2"
                } else {
                    enteredSuffix = ArchiveCreationPlan.filenameExtension(for: initial).uppercased()
                }
                let directory = try ArchiveTestDirectory()
                let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
                store.preferences.defaultFormat = initial
                let save = ArchiveSavePanel(sources: [directory.url.appendingPathComponent("review")], store: store)
                save.panel.prompt = "Save"
                save.panel.tagNames = ["Archive verification"]
                var response: NSApplication.ModalResponse?
                save.begin { response = $0 }
                defer { save.cancel() }
                try await scenarioWait { save.panel.isVisible }
                let payload: [String: Any] = ["pid": getpid(), "saveTitle": "Save", "expectedName": "review", "editOnly": true,
                                             "initialFormat": ArchiveSavePanelController.title(for: initial),
                                             "selectedFormat": ArchiveSavePanelController.title(for: target),
                                             "enteredName": enteredStem + "." + enteredSuffix]
                try JSONSerialization.data(withJSONObject: payload).write(to: request, options: .atomic)
                try await scenarioWait { FileManager.default.fileExists(atPath: completed.path) }
                try FileManager.default.removeItem(at: completed)
                try await scenarioWait { save.controller.format == target && !save.isReconfiguring && save.panel.isVisible }
                XCTAssertEqual(save.controller.format, target)
                XCTAssertNil(response, "Changing formats must not end the save operation")
                XCTAssertEqual(save.panel.directoryURL?.reportedPath, directory.url.resolvingSymlinksInPath().reportedPath)
                XCTAssertEqual(save.panel.tagNames, ["Archive verification"])
                if initial == .zip, target == .tarGzip {
                    var selected = target
                    for next in [GyoshukuKit.ArchiveFormat.tarBzip2, .tarXZ, .tarGzip] {
                        let change: [String: Any] = ["pid": getpid(), "saveTitle": "Save", "editOnly": true,
                                                   "expectedName": "edited.report." + ArchiveCreationPlan.filenameExtension(for: selected),
                                                   "initialFormat": ArchiveSavePanelController.title(for: selected),
                                                   "selectedFormat": ArchiveSavePanelController.title(for: next)]
                        try JSONSerialization.data(withJSONObject: change).write(to: request, options: .atomic)
                        try await scenarioWait { FileManager.default.fileExists(atPath: completed.path) }
                        try FileManager.default.removeItem(at: completed)
                        try await scenarioWait { save.controller.format == next && !save.isReconfiguring && save.panel.isVisible }
                        selected = next
                    }
                }
                let renameWithoutExtension = (initial == .zip && target == .tarXZ)
                    || (initial == .tarGzip && target == .tarBzip2)
                if renameWithoutExtension {
                    let edit: [String: Any] = ["pid": getpid(), "saveTitle": "Save", "editOnly": true,
                                              "expectedName": enteredStem + "." + outputExtension,
                                              "enteredName": "retitled"]
                    try JSONSerialization.data(withJSONObject: edit).write(to: request, options: .atomic)
                    try await scenarioWait { FileManager.default.fileExists(atPath: completed.path) }
                    try FileManager.default.removeItem(at: completed)
                    // 名前は、別プロセスから少し遅れてパネルに届き、それを受けて形式が決まる。届くのと同時に「保存」を押すと、
                    // システムが前の形式のまま名前を断ることがあるので、どちらも揃ってから押す。
                    try await scenarioWait {
                        save.panel.nameFieldStringValue == "retitled" && save.panel.isExtensionHidden
                            && save.panel.currentContentType == save.controller.allowedContentTypes.first
                    }
                }
                let finalName = (renameWithoutExtension ? "retitled" : enteredStem) + "." + outputExtension
                let destination = directory.url.appendingPathComponent(finalName)
                let overwrite = initial == .tarBzip2 && target == .tarXZ
                let sentinel = Data("Original verification file".utf8)
                if overwrite { try sentinel.write(to: destination) }
                var confirmation: [String: Any] = ["pid": getpid(), "saveTitle": "Save",
                    "expectedName": renameWithoutExtension ? "retitled" : finalName, "expectedTag": "Archive verification"]
                if overwrite { confirmation["confirmationText"] = finalName }
                try JSONSerialization.data(withJSONObject: confirmation)
                    .write(to: request, options: .atomic)
                try await scenarioWait { response != nil }
                XCTAssertEqual(response, .OK)
                XCTAssertEqual(save.panel.url?.lastPathComponent, finalName)
                XCTAssertEqual(save.panel.url?.deletingLastPathComponent().reportedPath, directory.url.resolvingSymlinksInPath().reportedPath)
                if overwrite { XCTAssertEqual(try Data(contentsOf: destination), sentinel) }
            }
        }
    }

    /// 拡張子を隠している間の名前欄は、最後の拡張子だけか、本体だけを返す。そこから分割を始めても、保存する名前には拡張子がすべて付く。
    @MainActor func testPresentedSplitKeepsTheWholeExtensionThatWasHidden() async throws {
        guard let path = TestEnvironment.value(.nativeSaveRequest) else {
            throw XCTSkip("Run Tools/verify_ui_integration.py for native Save confirmation")
        }
        let request = URL(fileURLWithPath: path), completed = request.deletingPathExtension().appendingPathExtension("done")
        // 分割するまでに選ぶ形式と、分割してから選ぶ形式。typed は拡張子を付けずに入力する名前。
        let cases: [(source: String, initial: GyoshukuKit.ArchiveFormat, typed: String?, before: GyoshukuKit.ArchiveFormat?,
                     after: GyoshukuKit.ArchiveFormat?, endsSplit: Bool, name: String)] = [
            ("review.zip", .tarGzip, nil, nil, nil, true, "review.tar.gz.001"),
            ("review.zip", .tarXZ, nil, nil, .sevenZip, false, "review.7z"),
            ("photos.gz.zip", .tarCompress, nil, nil, .tarGzip, true, "photos.gz.tar.gz.001"),
            ("review.tar.gz", .zip, "edited.v2", .tarBzip2, nil, true, "edited.v2.tar.bz2.001")]
        for (source, initial, typed, before, after, endsSplit, name) in cases {
            let directory = try ArchiveTestDirectory(), existing = directory.url.appendingPathComponent(source)
            try Data(count: 100_000).write(to: existing)
            let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
            store.preferences.defaultFormat = initial
            let save = ArchiveSavePanel(sources: [], existingURL: existing, store: store)
            let choices = try XCTUnwrap(save.splitControls).choices
            save.panel.prompt = "Save"
            let parent = documentWindow()
            var response: NSApplication.ModalResponse?
            save.begin(on: parent) { response = $0 }
            defer { save.cancel(); parent.close() }
            func settle() async throws {
                try await scenarioWait { !save.isReconfiguring && save.panel.isVisible && save.panel.sheetParent === parent }
                XCTAssertNil(response, "Changing the choices must not end the save operation")
            }
            func choose(_ popup: NSPopUpButton, _ index: Int) async throws {
                popup.selectItem(at: index)
                XCTAssertTrue(popup.sendAction(popup.action, to: popup.target))
                try await settle()
            }
            try await settle()
            if let typed {
                let payload: [String: Any] = ["pid": getpid(), "saveTitle": "Save", "editOnly": true, "enteredName": typed,
                                             "expectedName": ArchiveCreationPlan.archiveStem(for: existing)]
                try JSONSerialization.data(withJSONObject: payload).write(to: request, options: .atomic)
                try await scenarioWait { FileManager.default.fileExists(atPath: completed.path) }
                try FileManager.default.removeItem(at: completed)
                try await scenarioWait { save.panel.nameFieldStringValue == typed }
            }
            XCTAssertTrue(save.panel.isExtensionHidden, source)
            if let before { try await choose(save.formatPopup, try XCTUnwrap(ArchivePreferences.formats.firstIndex(of: before))) }
            try await choose(choices, choices.numberOfItems - 1)
            if let after { try await choose(save.formatPopup, try XCTUnwrap(ArchivePreferences.formats.firstIndex(of: after))) }
            if !endsSplit { try await choose(choices, 0) }
            let confirmation: [String: Any] = ["pid": getpid(), "saveTitle": "Save", "expectedName": name]
            try JSONSerialization.data(withJSONObject: confirmation).write(to: request, options: .atomic)
            try await scenarioWait { response != nil }
            XCTAssertEqual(response, .OK)
            let url = try XCTUnwrap(save.panel.url)
            XCTAssertEqual(url.lastPathComponent, name)
            XCTAssertEqual(url.deletingLastPathComponent().reportedPath, directory.url.resolvingSymlinksInPath().reportedPath)
        }
    }

    /// 分割の切り替えと形式の変更は、どちらも名前を変えて開き直す。.001 を付け外ししながら続けても、見える名前と確定した URL が合う。
    /// 分割は開いている書庫の保存でだけ選べるので、実際と同じく、書庫のウインドウのシートで確かめる。
    @MainActor func testPresentedSplitSavePanelRenamesTheFirstVolumeAcrossChanges() async throws {
        guard let path = TestEnvironment.value(.nativeSaveRequest) else {
            throw XCTSkip("Run Tools/verify_ui_integration.py for native Save confirmation")
        }
        let request = URL(fileURLWithPath: path), completed = request.deletingPathExtension().appendingPathExtension("done")
        for (initial, target, endsSplit, retypes) in [(GyoshukuKit.ArchiveFormat.tarGzip, GyoshukuKit.ArchiveFormat.sevenZip, true, false),
                                                      (.zip, .tarXZ, true, false), (.tarBzip2, .zip, false, false), (.zip, .tarGzip, false, true)] {
            let directory = try ArchiveTestDirectory(), source = directory.url.appendingPathComponent("review.zip")
            try Data(count: 100_000).write(to: source)
            let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
            store.preferences.defaultFormat = initial
            let save = ArchiveSavePanel(sources: [], existingURL: source, store: store)
            let choices = try XCTUnwrap(save.splitControls).choices
            save.panel.prompt = "Save"
            save.panel.tagNames = ["Archive verification"]
            let parent = documentWindow()
            var response: NSApplication.ModalResponse?
            save.begin(on: parent) { response = $0 }
            defer { save.cancel(); parent.close() }
            try await scenarioWait { save.panel.isVisible && save.panel.sheetParent === parent }
            func edit(_ values: [String: Any]) async throws {
                let payload = values.merging(["pid": getpid(), "saveTitle": "Save", "editOnly": true]) { value, _ in value }
                try JSONSerialization.data(withJSONObject: payload).write(to: request, options: .atomic)
                try await scenarioWait { FileManager.default.fileExists(atPath: completed.path) }
                try FileManager.default.removeItem(at: completed)
            }
            func split(_ index: Int) async throws {
                choices.selectItem(at: index)
                XCTAssertTrue(choices.sendAction(choices.action, to: choices.target))
                try await scenarioWait { !save.isReconfiguring && save.panel.isVisible && save.panel.sheetParent === parent }
                XCTAssertNil(response, "Changing the split must not end the save operation")
            }
            let typed = "edited.report." + ArchiveCreationPlan.filenameExtension(for: initial).uppercased()
            let renamed = "edited.report." + ArchiveCreationPlan.filenameExtension(for: target)
            try await edit(["expectedName": "review", "enteredName": typed])
            // 入力した名前は、別プロセスから少し遅れてパネルに届く。届く前に切り替えると、元の名前で開き直してしまう。
            try await scenarioWait { save.panel.nameFieldStringValue == typed && !save.panel.isExtensionHidden }
            try await split(choices.numberOfItems - 1)
            try await edit(["expectedName": typed + ".001",
                            "initialFormat": ArchiveSavePanelController.title(for: initial),
                            "selectedFormat": ArchiveSavePanelController.title(for: target)])
            try await scenarioWait {
                save.controller.format == target && !save.isReconfiguring && save.panel.isVisible && save.panel.sheetParent === parent
            }
            if retypes {
                // .001 を付けずに入力した名前は、分割をやめても変わらない。それでも開き直さないと、拡張子が重なる。
                try await edit(["expectedName": renamed + ".001", "enteredName": renamed])
                try await scenarioWait { save.panel.nameFieldStringValue == renamed }
            }
            if !endsSplit { try await split(0) }
            let finalName = endsSplit ? renamed + ".001" : renamed
            let confirmation: [String: Any] = ["pid": getpid(), "saveTitle": "Save", "expectedName": finalName,
                                               "expectedTag": "Archive verification"]
            try JSONSerialization.data(withJSONObject: confirmation).write(to: request, options: .atomic)
            try await scenarioWait { response != nil }
            XCTAssertEqual(response, .OK)
            let url = try XCTUnwrap(save.panel.url)
            XCTAssertEqual(url.lastPathComponent, finalName)
            XCTAssertEqual(url.deletingLastPathComponent().reportedPath, directory.url.resolvingSymlinksInPath().reportedPath)
            XCTAssertEqual(save.baseDestination(url).lastPathComponent, renamed)
        }
    }

    /// 書庫のウインドウの代わりに、保存パネルをシートで付ける親。
    @MainActor private func documentWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 800, height: 550),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.center()
        window.makeKeyAndOrderFront(nil)
        return window
    }

    @MainActor func testPresentedSavePanelPreservesSettingsAndCancellationAcrossFilenameChanges() async throws {
        guard let path = TestEnvironment.value(.nativeSaveRequest) else {
            throw XCTSkip("Run Tools/verify_ui_integration.py for native Save confirmation")
        }
        let request = URL(fileURLWithPath: path), completed = request.deletingPathExtension().appendingPathExtension("done")
        func edit(_ values: [String: Any]) async throws {
            var payload = values
            payload["pid"] = getpid()
            payload["saveTitle"] = "Save"
            payload["editOnly"] = true
            try JSONSerialization.data(withJSONObject: payload).write(to: request, options: .atomic)
            try await scenarioWait { FileManager.default.fileExists(atPath: completed.path) }
            try FileManager.default.removeItem(at: completed)
        }
        let defaults = UserDefaults.standard
        let registration = defaults.volatileDomain(forName: UserDefaults.registrationDomain)
        defaults.register(defaults: ["NSAutomaticWindowAnimationsEnabled": true])
        defer { defaults.setVolatileDomain(registration, forName: UserDefaults.registrationDomain) }
        let expandedKey = "NSNavPanelExpandedStateForSaveMode", previousExpanded = defaults.object(forKey: "NSNavPanelExpandedStateForSaveMode")
        defer {
            if let previousExpanded { defaults.set(previousExpanded, forKey: expandedKey) }
            else { defaults.removeObject(forKey: expandedKey) }
            defaults.synchronize()
        }
        // 一往復したあとの単独パネルとシートの取り消し、および再構成のために古いパネルを閉じている間の
        // Task の取り消しと親の close。
        for ending in 0..<6 {
            defaults.set(ending == 2 || ending == 3, forKey: expandedKey)
            defaults.synchronize()
            let directory = try ArchiveTestDirectory(), suite = try ArchivePreferencesTestDefaults()
            let store = ArchivePreferencesStore(defaults: suite.defaults)
            store.preferences.defaultFormat = .zip
            let save = ArchiveSavePanel(sources: [directory.url.appendingPathComponent("review")], store: store,
                                        encryption: .init(password: "Archive verification password"))
            save.panel.prompt = "Save"
            save.panel.tagNames = ["Archive verification"]
            let parent = ending.isMultiple(of: 2) ? nil : documentWindow()
            var returned = false
            let destination = Task {
                defer { returned = true }
                return try await save.destination(on: parent)
            }
            defer { destination.cancel(); save.cancel(); parent?.close() }
            try await scenarioWait { save.panel.isVisible }
            // 現れる動きは frame に出ない部分もあるので、作り直した後より長く落ち着くのを待つ。
            try await waitUntilStable([save.panel, parent].compactMap { $0 }, for: .milliseconds(500))
            if parent == nil {
                let origin = save.panel.frame.origin
                save.panel.setFrameOrigin(NSPoint(x: origin.x + 24, y: origin.y - 16))
            }
            let initialFrame = save.panel.frame, expanded = save.panel.isExpanded
            try await edit(["expectedName": "review", "enteredName": "keep.tar.gz"])
            if ending < 4 {
                let changes: [(GyoshukuKit.ArchiveFormat, GyoshukuKit.ArchiveFormat)] = [(.zip, .tarGzip), (.tarGzip, .zip)]
                for (from, to) in changes {
                    try await edit(["expectedName": "keep.tar.gz",
                                    "initialFormat": ArchiveSavePanelController.title(for: from),
                                    "selectedFormat": ArchiveSavePanelController.title(for: to)])
                    try await scenarioWait { save.controller.format == to && !save.isReconfiguring && save.panel.isVisible }
                    XCTAssertFalse(returned)
                }
                try await waitUntilStable([save.panel, parent].compactMap { $0 }, for: .milliseconds(400))
                XCTAssertEqual(save.encryptionSettings.password, "Archive verification password")
                XCTAssertEqual(save.passwordFields.verifyField.stringValue, "Archive verification password")
                XCTAssertEqual(save.panel.directoryURL?.reportedPath, directory.url.resolvingSymlinksInPath().reportedPath)
                XCTAssertEqual(save.panel.tagNames, ["Archive verification"])
                XCTAssertEqual(save.panel.isExpanded, expanded)
                XCTAssertEqual(save.panel.frame.width, initialFrame.width, accuracy: 1)
                XCTAssertEqual(save.panel.frame.height, initialFrame.height, accuracy: 1, "Reopening must not add blank space")
                XCTAssertTrue(UISnapshot.overflowViolations(in: try XCTUnwrap(save.panel.accessoryView)).isEmpty)
                XCTAssertEqual(save.panel.frame.minX, initialFrame.minX, accuracy: 1)
                XCTAssertEqual(save.panel.frame.maxY, initialFrame.maxY, accuracy: 1)
                if let parent { XCTAssertTrue(save.panel.sheetParent === parent) }
                else { XCTAssertNil(save.panel.sheetParent) }
                save.cancel()
            } else {
                save.formatPopup.selectItem(at: try XCTUnwrap(ArchivePreferences.formats.firstIndex(of: .tarXZ)))
                XCTAssertTrue(save.formatPopup.sendAction(save.formatPopup.action, to: save.formatPopup.target))
                XCTAssertTrue(save.isReconfiguring)
                if ending == 4 { destination.cancel() }
                else { parent?.close() }
            }
            do {
                let result = try await destination.value
                XCTAssertNotEqual(ending, 4, "Task cancellation must propagate")
                XCTAssertNil(result)
            } catch is CancellationError {
                XCTAssertEqual(ending, 4)
            }
            try await scenarioWait { !save.panel.isVisible && !save.isReconfiguring }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertFalse(save.panel.isVisible, "A canceled panel must not reopen")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.url.path), ["tmp"])
        }
    }

}


extension ArchiveCreationUITests {
    /// 閉じたパネルは、別プロセスの片付けが終わるまで名前を設定し直せず、片付けで設定が消えることもある。閉じる前に読んだ設定を、新しいパネルに引き継ぐ。
    @MainActor func testFilenameChangeReopensInANewPanelWithTheSameSettings() async throws {
        let directory = try ArchiveTestDirectory(), suite = try ArchivePreferencesTestDefaults()
        let save = ArchiveSavePanel(sources: [directory.url.appendingPathComponent("review")], store: ArchivePreferencesStore(defaults: suite.defaults))
        save.formatPopup.selectItem(at: try XCTUnwrap(ArchivePreferences.formats.firstIndex(of: .tarGzip)))
        save.changeFormat(save.formatPopup)
        let closed = save.panel, accessory = try XCTUnwrap(closed.accessoryView)
        closed.prompt = "Save"
        closed.tagNames = ["Archive verification"]
        closed.showsHiddenFiles = true
        var ended: [(NSApplication.ModalResponse) -> Void] = [], responses: [NSApplication.ModalResponse] = []
        save.presentationHandlerForTesting = { ended.append($0) }
        save.begin { responses.append($0) }
        save.stageFilenameChangeForTesting()
        // 片付けで設定が消えたパネルと同じように、開き直す前に、閉じたパネルの設定を変える。
        closed.prompt = "Reset"
        closed.tagNames = []
        closed.showsHiddenFiles = false
        closed.directoryURL = directory.url.deletingLastPathComponent()
        try XCTUnwrap(ended.first)(.cancel)
        try await waitUntil { ended.count == 2 }
        XCTAssertFalse(save.panel === closed, "A closed panel can still drop the new name")
        XCTAssertNil(closed.delegate)
        XCTAssertNil(closed.accessoryView)
        XCTAssertTrue(save.panel.delegate === save)
        XCTAssertTrue(save.panel.accessoryView === accessory)
        XCTAssertEqual(save.panel.nameFieldStringValue, "review.tar.gz")
        XCTAssertFalse(save.panel.isExtensionHidden)
        XCTAssertEqual(save.panel.directoryURL?.resolvingSymlinksInPath(), directory.url.resolvingSymlinksInPath())
        XCTAssertEqual(save.panel.tagNames, ["Archive verification"])
        XCTAssertEqual(save.panel.prompt, "Save", "Read before the panel closes")
        XCTAssertTrue(save.panel.showsHiddenFiles, "Read before the panel closes")
        XCTAssertTrue(save.panel.canCreateDirectories)
        XCTAssertEqual(save.panel.allowedContentTypes, ArchiveSavePanelController.panelContentTypes)
        XCTAssertEqual(save.panel.currentContentType, save.controller.explicitFilenameContentType)
        XCTAssertEqual(responses, [])
        ended[1](.OK)
        XCTAssertEqual(responses, [.OK])
    }

    /// タグの入力欄に残っていた編集は、パネルが閉じるときに確定して届く。続けて片付けが空の値を届けるので、空の値ではタグを消さない。
    @MainActor func testFilenameChangeKeepsTheTagsThatTheClosingPanelReports() async throws {
        let directory = try ArchiveTestDirectory(), suite = try ArchivePreferencesTestDefaults()
        let kept = ["Archive verification"]
        for (reported, expected) in [([], kept), ([[]], kept), ([kept + ["typed"], []], kept + ["typed"]), ([kept + ["typed"]], kept + ["typed"]),
                                     ([["typed"], []], ["typed"])] as [([[String]], [String])] {
            let save = ArchiveSavePanel(sources: [directory.url.appendingPathComponent("review")], store: ArchivePreferencesStore(defaults: suite.defaults))
            let closed = save.panel
            closed.tagNames = kept
            var ended: [(NSApplication.ModalResponse) -> Void] = []
            save.presentationHandlerForTesting = { ended.append($0) }
            save.begin { _ in }
            save.stageFilenameChangeForTesting()
            try XCTUnwrap(ended.first)(.cancel)
            for tags in reported { closed.tagNames = tags }
            try await waitUntil { ended.count == 2 }
            XCTAssertFalse(save.panel === closed)
            XCTAssertEqual(save.panel.tagNames, expected, "\(reported)")
            ended[1](.cancel)
        }
    }

    @MainActor func testCancelExtractionFinishesReconfiguringSavePanelExactlyOnce() async throws {
        let fixture = try ArchiveTestDirectory(), archive = fixture.url.appendingPathComponent("source.zip")
        try ReleaseReviewFixtures.zip([("a.txt", Data("a".utf8))]).write(to: archive)
        let document = ArchiveDocument()
        try document.read(from: archive, ofType: "zip")
        let session = try XCTUnwrap(document.session), controller = ArchiveWindowController()
        document.addWindowController(controller)
        controller.display(EntryNode.tree(from: await session.entries()), session: session)
        let creator = ArchiveCreationController()
        creator.destinationHandler = { save, _ in
            var presentations = 0, responses: [NSApplication.ModalResponse] = []
            var ended: ((NSApplication.ModalResponse) -> Void)?
            save.presentationHandlerForTesting = { completed in presentations += 1; ended = completed }
            save.begin { responses.append($0) }
            save.stageFilenameChangeForTesting()
            ended?(.cancel) // 実際の完了処理は main queue での再表示を予約する。
            XCTAssertTrue(save.isReconfiguring)
            controller.cancelExtraction()
            XCTAssertFalse(save.isReconfiguring, "cancelExtraction must finish a pending filename change synchronously")
            XCTAssertEqual(responses, [.cancel], "Save completion must be called once with cancel")
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            XCTAssertEqual(presentations, 1, "A cancelled save panel must not re-present")
            XCTAssertEqual(responses, [.cancel])
            save.cancel()
            return nil
        }
        try await controller.saveArchiveAs(using: creator)
        document.close()
        await document.sessionCleanup?.value
        await document.undoCleanup?.value
    }
}

nonisolated private extension URL {
    /// 表示中のパネルが返す場所を比べるためのパス。パネルは一時的に「書類」を返すことがあり、`resolvingSymlinksInPath()` はその
    /// フォルダを読んでしまうので、テストのフォルダに付く `/private` だけを文字列として外す。
    var reportedPath: String { path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path }
}
