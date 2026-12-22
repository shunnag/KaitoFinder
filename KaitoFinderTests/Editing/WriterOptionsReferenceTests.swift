import AppKit
import CoreFoundation
import GyoshukuKit
import XCTest
@testable import KaitoFinder

/// WriterOptions の導出・保存値の検査・保存パネルと設定画面の選択を、整理前の写し（ReferenceCompressionOptions）と照合する。
/// 画面からは届かない範囲外の値と、作成計画の省略可能な引数の組み合わせも含める。
nonisolated final class WriterOptionsReferenceTests: XCTestCase {
    private typealias Panel = ArchiveSavePanelController
    private typealias Reference = ReferenceCompressionOptions
    private typealias Key = ReferenceArchivePreferencesStore.Key

    /// 各レベルの範囲の内側・境界・外側。
    private static let levels = [Int.min, -2, -1, 0, 1, 2, 3, 5, 6, 7, 8, 9, 10, 18, 19, 20, 42, Int.max]

    // MARK: - WriterOptions

    func testComparisonCoversInternalWriterOptions() {
        let names = Set(Self.fields(WriterOptions()).keys)
        XCTAssertTrue(names.isSuperset(of: ["automaticThreadsSnapshot", "hasExplicitSevenZipMethod", "compressionMethod", "sevenZipMethod",
                                            "lhaMethod", "lzmaLevel", "zipEncryption", "editingExpansionLimit"]), "\(names.sorted())")
        // 公開 API からは見えないが、7z の既定の経路と出力 byte を変える。
        for format in Reference.formats {
            XCTAssertEqual(Self.fields(ArchivePreferences().writerOptions(for: format))["hasExplicitSevenZipMethod"],
                           String(format == .sevenZip), "\(format)")
        }
        XCTAssertEqual(Self.differences(WriterOptions(), WriterOptions(lzmaLevel: 6)), ["lzmaLevel"])
    }

    func testPreferencesMatchReferenceForEveryLevelIncludingOutOfRange() {
        let fields: [WritableKeyPath<ArchivePreferences, Int>] = [
            \.zipLevel, \.zipLZMALevel, \.zipZstdLevel, \.zipPPMdLevel, \.tarGzipLevel, \.tarBzip2Level, \.tarXZLevel,
            \.tarZstdLevel, \.tarLzipLevel, \.tarLZMALevel, \.sevenZipLevel, \.sevenZipPPMdLevel, \.lhaLevel
        ]
        // 項目の取り違えが分かるよう、変えない項目には互いに異なるレベルを入れる。
        let distinct = ArchivePreferences(zipLevel: 2, zipLZMALevel: 4, zipZstdLevel: 17, zipPPMdLevel: 8, tarGzipLevel: 3,
                                          tarBzip2Level: 5, tarXZLevel: 7, tarZstdLevel: 12, tarLzipLevel: 1, tarLZMALevel: 8,
                                          sevenZipLevel: 4, sevenZipPPMdLevel: 7, lhaLevel: 5)
        var mismatches = Mismatches()
        for format in Reference.formats {
            for base in Self.methodVariants(of: distinct, for: format) {
                for field in fields {
                    for level in Self.levels {
                        var preferences = base
                        preferences[keyPath: field] = level
                        mismatches.compare(preferences.writerOptions(for: format), preferences.referenceWriterOptions(for: format),
                                           "\(format) \(field) \(level) \(preferences)")
                    }
                }
            }
        }
        for method in ArchivePreferences.SevenZipMethod.allCases {
            for level in Self.levels {
                for solid in [false, true] {
                    for filter in ArchivePreferences.SevenZipFilter.allCases {
                        let preferences = ArchivePreferences(sevenZipMethod: method, sevenZipLevel: level, sevenZipSolid: solid, sevenZipFilter: filter)
                        mismatches.compare(preferences.writerOptions(for: .sevenZip), preferences.referenceWriterOptions(for: .sevenZip),
                                           "7z \(method) \(level) \(solid) \(filter)")
                    }
                }
            }
        }
        mismatches.assertNone()
    }

    func testPreferencesMatchReferenceForEverySharedSetting() {
        var mismatches = Mismatches()
        for format in Reference.formats {
            for threads in [0, 1, 7, 1024, 4096] {
                for policy in ArchivePreferences.PowerPolicy.allCases {
                    for bits in 0..<32 {
                        let preferences = ArchivePreferences(compressionThreads: threads, powerPolicy: policy, prefersSpeed: bits & 1 != 0,
                                                             zipSkipsCompressedTypes: bits & 2 != 0, tarPreservesOwnerIDs: bits & 4 != 0,
                                                             additionPosition: bits & 8 != 0 ? .beginning : .end,
                                                             tarCarriedOwnerIDs: bits & 16 != 0 ? .reset : .keep)
                        mismatches.compare(preferences.writerOptions(for: format), preferences.referenceWriterOptions(for: format),
                                           "\(format) \(preferences)")
                    }
                }
            }
        }
        mismatches.assertNone()
    }

    // MARK: - 保存値

    @MainActor func testStoredValuesDecodeLikeReferenceIncludingInvalidValues() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        let reference = ReferenceArchivePreferencesStore(defaults: suite.defaults)
        var mismatches = Mismatches()
        func check(_ stored: [String: Any], formats: [GyoshukuKit.ArchiveFormat]) {
            Self.replaceStored(stored, in: suite.defaults)
            let expected = reference.preferences
            mismatches.check(store.preferences, expected, "\(stored)")
            for format in formats {
                mismatches.compare(store.preferences.writerOptions(for: format), expected.referenceWriterOptions(for: format), "\(format) \(stored)")
            }
        }
        let invalid: [Any] = [1.5, NSNumber(value: 7.0), NSNumber(value: 1e300), true, false, "6", "", Data([0]), Date(timeIntervalSince1970: 6), [6]]
        let numbers = Self.levels.map { $0 as Any } + invalid
        let methods: [(key: String, names: [Any], levels: [String], format: GyoshukuKit.ArchiveFormat)] = [
            (Key.zipMethod, ["deflate", "stored", "bzip2", "lzma", "xz", "zstd", "ppmd", "unknown", 7],
             [Key.zipLevel, Key.zipLZMALevel, Key.zipZstdLevel, Key.zipPPMdLevel], .zip),
            (Key.sevenZipMethod, ["lzma2", "lzma", "deflate", "bzip2", "ppmd", "copy", "Deflate", 7],
             [Key.sevenZipLevel, Key.sevenZipPPMdLevel], .sevenZip),
            (Key.lhaMethod, ["lh5", "lh6", "lh7", "stored", "lh1", 7], [Key.lhaLevel], .lha)
        ]
        for (methodKey, names, levelKeys, format) in methods {
            for level in numbers {
                for key in levelKeys {
                    check([key: level], formats: [format])
                    for name in names { check([methodKey: name, key: level], formats: [format]) }
                }
            }
        }
        for (key, format) in [(Key.tarGzipLevel, GyoshukuKit.ArchiveFormat.tarGzip), (Key.tarBzip2Level, .tarBzip2), (Key.tarXZLevel, .tarXZ),
                              (Key.tarZstdLevel, .tarZstd), (Key.tarLzipLevel, .tarLzip), (Key.tarLZMALevel, .tarLZMA)] {
            for level in numbers { check([key: level], formats: [format]) }
        }
        let strings = Reference.formats.map { ArchiveCreationPlan.filenameExtension(for: $0) } + [
            "TAR.GZ", "rar", "unknown", "none", "auto", "bcjX86", "arm64", "delta", "sameFolder", "ask", "always", "whenMultipleTopLevelItems",
            "never", "immediate", "onSave", "system", "newTab", "newWindow", "enter", "expand", "small", "large", "end", "beginning", "keep",
            "reset", "reduceInLowPowerMode", "reduceInLowPowerModeOrThermalPressure", "alwaysUseAllCores"
        ]
        for key in Key.all {
            for value in numbers + [13, 14, 16, 17, 1024, 1025] + strings { check([key: value], formats: []) }
        }
        mismatches.assertNone()
    }

    @MainActor func testStoreWritesTheSameRawValuesAsReference() throws {
        let suite = try ArchivePreferencesTestDefaults(), referenceSuite = try ArchivePreferencesTestDefaults()
        let store = ArchivePreferencesStore(defaults: suite.defaults), reference = ReferenceArchivePreferencesStore(defaults: referenceSuite.defaults)
        var mismatches = Mismatches()
        func check(_ value: ArchivePreferences) {
            store.preferences = value
            reference.preferences = value
            mismatches.check(Self.stored(in: suite.defaults), Self.stored(in: referenceSuite.defaults), "\(value)")
            mismatches.check(store.preferences, reference.preferences, "\(value)")
        }
        func checkEach<Value>(_ field: WritableKeyPath<ArchivePreferences, Value>, _ values: [Value]) {
            for value in values {
                var preferences = ArchivePreferences()
                preferences[keyPath: field] = value
                check(preferences)
            }
        }
        for field: WritableKeyPath<ArchivePreferences, Int> in [
            \.zipLevel, \.zipLZMALevel, \.zipZstdLevel, \.zipPPMdLevel, \.tarGzipLevel, \.tarBzip2Level, \.tarXZLevel,
            \.tarZstdLevel, \.tarLzipLevel, \.tarLZMALevel, \.sevenZipPPMdLevel, \.compressionThreads, \.dictionaryLimitGiB, \.listTextSize
        ] { checkEach(field, Self.levels + [4, 13, 16, 17, 1024, 1025]) }
        for level in Self.levels {
            for method in ArchivePreferences.SevenZipMethod.allCases { check(ArchivePreferences(sevenZipMethod: method, sevenZipLevel: level)) }
            for method in ArchivePreferences.LhaMethod.allCases { check(ArchivePreferences(lhaMethod: method, lhaLevel: level)) }
        }
        for field: WritableKeyPath<ArchivePreferences, Bool> in [
            \.prefersSpeed, \.zipSkipsCompressedTypes, \.sevenZipSolid, \.tarPreservesOwnerIDs, \.trashesArchiveAfterExtraction,
            \.revealsExtractedItemsInFinder, \.keepsFoldersOnTop, \.showsHiddenFiles, \.showsWelcomeWindowAtLaunch, \.renamesOnClick,
            \.excludesDSStore, \.excludesHiddenFiles
        ] { checkEach(field, [true, false, true]) }
        checkEach(\.defaultFormat, Reference.formats)
        checkEach(\.zipMethod, [.deflate, .stored, .bzip2, .lzma, .xz, .zstd, .ppmd])
        checkEach(\.sevenZipFilter, ArchivePreferences.SevenZipFilter.allCases)
        checkEach(\.powerPolicy, ArchivePreferences.PowerPolicy.allCases)
        checkEach(\.additionPosition, ArchivePreferences.AdditionPosition.allCases)
        checkEach(\.tarCarriedOwnerIDs, ArchivePreferences.CarriedOwnerIDPolicy.allCases)
        checkEach(\.extractionDestination, [.sameFolder, .ask])
        checkEach(\.folderPolicy, [.always, .whenMultipleTopLevelItems, .never])
        checkEach(\.saveBehavior, ArchivePreferences.SaveBehavior.allCases)
        checkEach(\.openingBehavior, ArchivePreferences.OpeningBehavior.allCases)
        checkEach(\.folderOpening, ArchivePreferences.FolderOpening.allCases)
        checkEach(\.listIconSize, ArchivePreferences.ListIconSize.allCases)
        // 触っていない項目の不正な保存値も、一つの設定の変更で既定値へ直る。
        for invalid: Any in [-7, 5000, 2.5, true, "broken", Data([0])] {
            for defaults in [suite.defaults, referenceSuite.defaults] {
                Self.replaceStored(Dictionary(uniqueKeysWithValues: Key.all.map { ($0, invalid) }), in: defaults)
            }
            store.preferences.prefersSpeed = true
            reference.preferences.prefersSpeed = true
            mismatches.check(Self.stored(in: suite.defaults), Self.stored(in: referenceSuite.defaults), "\(invalid)")
        }
        mismatches.assertNone()
        // 表にないキーを書いていないことは、永続ドメインの全体で確かめる。
        XCTAssertEqual(suite.defaults.persistentDomain(forName: suite.name).map { Set($0.keys) }, Set(Key.all))
    }

    @MainActor func testEveryKeyRoundTripsWithItsRawRepresentation() throws {
        let value = ArchivePreferences(
            defaultFormat: .tarLZMA, compressionThreads: 12, powerPolicy: .alwaysUseAllCores, dictionaryLimitGiB: 8, prefersSpeed: true,
            zipMethod: .ppmd, zipLevel: 2, zipLZMALevel: 0, zipZstdLevel: 19, zipPPMdLevel: 9, zipSkipsCompressedTypes: false,
            tarGzipLevel: 1, tarBzip2Level: 4, tarXZLevel: 3, tarZstdLevel: 11, tarLzipLevel: 5, tarLZMALevel: 7,
            sevenZipMethod: .copy, sevenZipLevel: -1, sevenZipPPMdLevel: 8, sevenZipSolid: true, sevenZipFilter: .bcjX86,
            lhaMethod: .lh7, lhaLevel: -1, tarPreservesOwnerIDs: true, additionPosition: .beginning, tarCarriedOwnerIDs: .reset,
            extractionDestination: .ask, folderPolicy: .never, trashesArchiveAfterExtraction: true, revealsExtractedItemsInFinder: true,
            keepsFoldersOnTop: true, showsHiddenFiles: true, showsWelcomeWindowAtLaunch: false, renamesOnClick: false,
            saveBehavior: .onSave, openingBehavior: .newWindow, folderOpening: .expand, listIconSize: .large, listTextSize: 16,
            excludesDSStore: false, excludesHiddenFiles: true)
        let expected: [String: String] = [
            "ArchiveCreationFormat": "string tar.lzma", "ArchiveCompressionThreads": "integer 12",
            "ArchiveCompressionPowerPolicy": "string alwaysUseAllCores", "ArchiveExtractionDictionaryLimitGiB": "integer 8",
            "ArchiveCompressionPrefersSpeed": "boolean true", "ArchiveSevenZipMethod": "string copy", "ArchiveLhaMethod": "string lh7",
            "ArchiveZipMethod": "string ppmd", "ArchiveZipLZMALevel": "integer 0", "ArchiveZipZstdLevel": "integer 19",
            "ArchiveZipPPMdLevel": "integer 9", "ArchiveTarZstdLevel": "integer 11", "ArchiveSevenZipPPMdLevel": "integer 8",
            "ArchiveSevenZipSolid": "boolean true", "ArchiveSevenZipFilter": "string bcjX86", "ArchiveTarXZLevel": "integer 3",
            "ArchiveTarLzipLevel": "integer 5", "ArchiveTarLZMALevel": "integer 7", "ArchiveSevenZipLevel": "integer -1",
            "ArchiveLhaLevel": "integer -1", "ArchiveZipLevel": "integer 2", "ArchiveZipSkipsCompressedTypes": "boolean false",
            "ArchiveTarGzipLevel": "integer 1", "ArchiveTarBzip2Level": "integer 4", "ArchiveTarPreservesOwnerIDs": "boolean true",
            "ArchiveAdditionPlacement": "string beginning", "ArchiveTarCarriedOwnerIDs": "string reset",
            "ArchiveExtractionDestination": "string ask", "ArchiveFolderPolicy": "string never",
            "ArchiveTrashesArchiveAfterExtraction": "boolean true", "ArchiveRevealsExtractedItems": "boolean true",
            "ArchiveKeepsFoldersOnTop": "boolean true", "ArchiveShowsHiddenFiles": "boolean true",
            "ArchiveShowsWelcomeAtLaunch": "boolean false", "ArchiveRenamesOnClick": "boolean false", "ArchiveSaveBehavior": "string onSave",
            "ArchiveOpeningBehavior": "string newWindow", "ArchiveFolderOpening": "string expand", "ArchiveListIconSize": "string large",
            "ArchiveListTextSize": "integer 16", "ArchiveExcludesDSStore": "boolean false", "ArchiveExcludesHiddenFiles": "boolean true"
        ]
        // どの項目も既定値と異なり、読み落としが既定値に隠れない。
        let defaults = Mirror(reflecting: ArchivePreferences()).children.map { String(describing: $0.value) }
        for (field, standard) in zip(Mirror(reflecting: value).children, defaults) {
            XCTAssertNotEqual(String(describing: field.value), standard, field.label ?? "")
        }
        XCTAssertEqual(defaults.count, expected.count)
        let suite = try ArchivePreferencesTestDefaults()
        ArchivePreferencesStore(defaults: suite.defaults).preferences = value
        XCTAssertEqual(Self.stored(in: suite.defaults), expected)
        let reopened = ArchivePreferencesStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite.name)))
        XCTAssertEqual(reopened.preferences, value)
    }

    // MARK: - 作成計画と保存パネル

    @MainActor func testCreationPlanMatchesReferenceForEveryOverride() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        let creator = ArchiveCreationController(store: store)
        let destination = URL(fileURLWithPath: "/tmp/reference")
        let levels: [Panel.Level?] = [nil] + Panel.Level.allCases.map(Optional.some)
        let methods: [Panel.Method?] = [nil] + Reference.Method.allCases.map { Panel.Method(rawValue: $0.rawValue) }
        var mismatches = Mismatches()
        func check(_ preferences: ArchivePreferences, _ format: GyoshukuKit.ArchiveFormat, _ level: Panel.Level?, _ method: Panel.Method?,
                   solid: Bool? = nil, filter: ArchivePreferences.SevenZipFilter? = nil, stream: SingleStreamFormat? = nil) {
            let plan = creator.creationPlan(sources: [], destination: destination, format: format, level: level, method: method,
                                            sevenZipSolid: solid, sevenZipFilter: filter, singleStreamFormat: stream)
            let expected = Reference.creationOptions(preferences: preferences, format: format, level: level.map(Self.reference),
                                                     method: method.map(Self.reference), sevenZipSolid: solid, sevenZipFilter: filter,
                                                     singleStreamFormat: stream)
            mismatches.compare(plan.options, expected, "\(format) \(level as Any) \(method as Any) \(solid as Any) \(filter as Any) \(stream as Any) \(preferences)")
        }
        for stored in [[:], Self.distinctStored, Self.uncompressedStored] {
            Self.replaceStored(stored, in: suite.defaults)
            let preferences = ReferenceArchivePreferencesStore(defaults: suite.defaults).preferences
            for format in Reference.formats {
                // 方式を選べない形式では、どの方式を渡しても何も変わらない。
                let choices = [.zip, .sevenZip, .lha].contains(format) ? methods : [nil, .bzip2, .lh6]
                for level in levels { for method in choices { check(preferences, format, level, method) } }
            }
            for stream in ArchiveCreationPlan.singleStreamFormats {
                let format = ArchiveCreationPlan.archiveFormat(for: stream)
                for level in levels { for method in [nil, Panel.Method.zstd] { check(preferences, format, level, method, stream: stream) } }
            }
            for method in methods {
                for level in [nil, Panel.Level.none, .zero, .normal, .maximum] {
                    for solid in [nil, false, true] {
                        for filter in [nil] + ArchivePreferences.SevenZipFilter.allCases.map(Optional.some) {
                            check(preferences, .sevenZip, level, method, solid: solid, filter: filter)
                        }
                    }
                }
            }
            // 7z の指定は、ほかの形式へ影響しない。
            for format in Reference.formats where format != .sevenZip { check(preferences, format, .normal, nil, solid: true, filter: .delta) }
        }
        mismatches.assertNone()
    }

    @MainActor func testCreationPlanReadsPreferencesWhenItIsMade() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        let creator = ArchiveCreationController(store: store), panel = Panel(store: store)
        for (level, speed) in [(3, true), (8, false)] {
            store.preferences.zipLevel = level
            store.preferences.prefersSpeed = speed
            store.preferences.excludesHiddenFiles = speed
            let plan = creator.creationPlan(sources: [], destination: URL(fileURLWithPath: "/tmp/reference.zip"), format: .zip)
            XCTAssertEqual(plan.options.deflateLevel, level)
            XCTAssertEqual(plan.options.prefersSpeed, speed)
            XCTAssertEqual(plan.importOptions.excludesHiddenFiles, speed)
            // パネルのレベルは開いた時点の選択を保ち、共通の設定だけを読み直す。
            XCTAssertEqual(panel.writerOptions.deflateLevel, 6)
            XCTAssertEqual(panel.writerOptions.prefersSpeed, speed)
        }
    }

    @MainActor func testSavePanelMatchesReferenceForEveryReachableChoice() throws {
        let fixture = try PanelFixture()
        var mismatches = Mismatches()
        for (stored, formats) in Self.panelStates {
            fixture.replaceStored(stored)
            let (panel, reference) = try fixture.panels()
            compare(panel, reference, fixture, into: &mismatches, "\(stored)")
            for index in formats {
                panel.selectFormat(at: index)
                reference.selectFormat(at: index)
                compare(panel, reference, fixture, into: &mismatches, "\(index) \(stored)")
                for method in reference.methods.isEmpty ? [0] : Array(reference.methods.indices) {
                    panel.selectMethod(at: method)
                    reference.selectMethod(at: method)
                    compare(panel, reference, fixture, into: &mismatches, "\(index) method \(method) \(stored)")
                    for level in reference.levels.indices {
                        panel.selectLevel(at: level)
                        reference.selectLevel(at: level)
                        compare(panel, reference, fixture, into: &mismatches, "\(index) \(reference.method) level \(level) \(stored)")
                    }
                }
                // 選択は形式ごとに覚え、標準フォーマットだけを保存する。
                mismatches.check(fixture.stored, fixture.referenceStored, "\(index) \(stored)")
            }
        }
        mismatches.assertNone()
    }

    @MainActor func testSavePanelMatchesReferenceThroughMixedSelections() throws {
        let fixture = try PanelFixture()
        fixture.replaceStored(Self.distinctStored)
        let (panel, reference) = try fixture.panels()
        var mismatches = Mismatches(), state: UInt64 = 0x4b46
        func random(_ range: ClosedRange<Int>) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return range.lowerBound + Int(state >> 33) % range.count
        }
        for step in 0..<1500 {
            let operation = random(0...9), index: Int
            switch operation {
            case 0...2:
                index = random(-1...Reference.formats.count + 2 + ArchiveCreationPlan.singleStreamFormats.count)
                panel.selectFormat(at: index, persistsDefault: false)
                reference.selectFormat(at: index, persistsDefault: false)
            case 3...5:
                index = random(-1...6)
                panel.selectMethod(at: index)
                reference.selectMethod(at: index)
            case 6...8:
                index = random(-1...19)
                panel.selectLevel(at: index)
                reference.selectLevel(at: index)
            default:
                // パネルの表示中にも、設定画面で保存値が変わることがある。
                index = random(-1...19)
                for key in [Key.zipLevel, Key.zipZstdLevel, Key.sevenZipLevel, Key.sevenZipPPMdLevel, Key.lhaLevel, Key.tarZstdLevel] {
                    for defaults in [fixture.suite.defaults, fixture.referenceSuite.defaults] { defaults.set(index, forKey: key) }
                }
                panel.sevenZipSolid = index % 2 == 0
                reference.sevenZipSolid = index % 2 == 0
                let filter = ArchivePreferences.SevenZipFilter.allCases[(index + 1) % 5]
                panel.sevenZipFilter = filter
                reference.sevenZipFilter = filter
            }
            compare(panel, reference, fixture, into: &mismatches, "\(step): \(operation) \(index)")
        }
        mismatches.assertNone()
    }

    /// パネルの writerOptions は暗号化を含まない。それ以外は、単独 stream も含めて作成計画と一致する。
    @MainActor func testSavePanelOptionsDifferFromCreationPlanOnlyInEncryption() throws {
        let fixture = try PanelFixture()
        let encryption = ArchiveEncryptionSettings(password: "reference", zipEncryption: .zipCrypto, encryptsSevenZipHeaders: true)
        for stored in [[:], Self.distinctStored, Self.uncompressedStored] {
            fixture.replaceStored(stored)
            let (panel, _) = try fixture.panels()
            for index in Self.formatIndices {
                panel.selectFormat(at: index, persistsDefault: false)
                XCTAssertEqual(Self.differences(panel.writerOptions, fixture.plan(for: panel).options), [], "\(index)")
                let expected: Set<String> = switch panel.format {
                case .zip: ["password", "zipEncryption"]
                case .sevenZip: ["password", "zipEncryption", "encryptsSevenZipHeaders"]
                default: ["zipEncryption"]
                }
                XCTAssertEqual(Self.differences(panel.writerOptions, fixture.plan(for: panel, encryption: encryption).options), expected, "\(index)")
            }
        }
    }

    // MARK: - 設定画面

    @MainActor func testPreferencesEditorSavesLikeReferenceForEveryChoice() throws {
        let fixture = try PanelFixture()
        let model = PreferencesViewModel(store: fixture.store), reference = ReferencePreferencesViewModel(store: fixture.referenceStore)
        var mismatches = Mismatches()
        func check(_ context: @autoclosure () -> String) { mismatches.check(fixture.stored, fixture.referenceStored, context()) }
        var states: [([String: Any], [GyoshukuKit.ArchiveFormat])] = [
            // ZIP・gzip・bzip2 は別の操作で保存するため、ここでは何も書かない。不正な保存値もそのまま残る。
            ([Key.zipLevel: 42, Key.lhaLevel: "broken"], [.zip, .tar, .tarGzip, .tarBzip2, .tarBrotli]),
            ([:], [.tarXZ, .tarZstd, .tarLzip, .tarLZMA, .sevenZip, .lha])
        ]
        for method in ["lzma2", "deflate", "ppmd", "copy"] {
            for level in [-1, 4] { states.append(([Key.sevenZipMethod: method, Key.sevenZipLevel: level, Key.sevenZipPPMdLevel: 2], [.sevenZip])) }
        }
        for method in ["lh5", "lh7", "stored"] {
            for level in [-1, 4] { states.append(([Key.lhaMethod: method, Key.lhaLevel: level], [.lha])) }
        }
        for (stored, formats) in states {
            fixture.replaceStored(stored)
            for format in formats {
                let controller = model.compressionController(for: format), expected = reference.compressionController(for: format)
                for method in expected.methods.isEmpty ? [0] : Array(expected.methods.indices) {
                    controller.selectMethod(at: method)
                    expected.selectMethod(at: method)
                    for level in expected.levels.indices {
                        controller.selectLevel(at: level)
                        expected.selectLevel(at: level)
                        controller.sevenZipSolid = level % 2 == 0
                        expected.sevenZipSolid = level % 2 == 0
                        controller.sevenZipFilter = ArchivePreferences.SevenZipFilter.allCases[level % 5]
                        expected.sevenZipFilter = ArchivePreferences.SevenZipFilter.allCases[level % 5]
                        model.changeCompressionDefault(controller)
                        reference.changeCompressionDefault(expected)
                        check("\(format) \(expected.method) \(expected.level) \(stored)")
                    }
                }
            }
        }
        // 各ポップアップの選択は、保存し直した値から次の選択肢を作る。
        fixture.replaceStored([:])
        let methods: [(GyoshukuKit.ArchiveFormat, (Int) -> Void, () -> Int)] = [
            (.sevenZip, { model.selectSevenZipMethod(at: $0) }, { model.sevenZipMethodIndex }),
            (.lha, { model.selectLHAMethod(at: $0) }, { model.lhaMethodIndex })
        ]
        let levels: [(GyoshukuKit.ArchiveFormat, (Int) -> Void, () -> Int)] = [
            (.sevenZip, { model.selectSevenZipLevel(at: $0) }, { model.sevenZipLevelIndex }),
            (.lha, { model.selectLHALevel(at: $0) }, { model.lhaLevelIndex }),
            (.tarXZ, { model.selectTarXZLevel(at: $0) }, { model.tarXZLevelIndex }),
            (.tarZstd, { model.selectTarZstdLevel(at: $0) }, { model.tarZstdLevelIndex }),
            (.tarLzip, { model.selectTarLzipLevel(at: $0) }, { model.tarLzipLevelIndex }),
            (.tarLZMA, { model.selectTarLZMALevel(at: $0) }, { model.tarLZMALevelIndex })
        ]
        for method in [-1, 4, 3, 2, 1, 0, 9] {
            for (format, select, index) in methods {
                select(method)
                reference.selectCompressionMethod(at: method, for: format)
                check("\(format) method \(method)")
                mismatches.check(index(), reference.compressionController(for: format).selectedMethodIndex, "\(format) method \(method)")
            }
            for level in [0, 5, -1, 1, 19, 10] {
                for (format, select, index) in levels {
                    select(level)
                    reference.selectCompressionLevel(at: level, for: format)
                    check("\(format) method \(method) level \(level)")
                    mismatches.check(index(), reference.compressionController(for: format).selectedLevelIndex, "\(format) method \(method) level \(level)")
                }
            }
        }
        mismatches.assertNone()
    }

    @MainActor func testZIPControlsFollowReferenceForEveryMethodAndLevel() throws {
        let fixture = try PanelFixture()
        let reference = ReferencePreferencesViewModel(store: fixture.referenceStore)
        let controller = PreferencesWindowController(store: fixture.store)
        defer { controller.close() }
        let model = controller.viewModel
        let note = String(localized: "このZIPはmacOSのアーカイブユーティリティやunzipでは開けません")
        var views = [try XCTUnwrap(controller.compressionTabView.tabViewItems[0].view)], notes: [NSTextField] = []
        while let view = views.popLast() {
            if let label = view as? NSTextField, label.stringValue == note { notes.append(label) }
            views += view.subviews
        }
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(PreferencesViewModel.zipMethods, ReferencePreferencesViewModel.zipMethods)
        for index in [0, 1, 2, 3, 4, 5, 6, -1, 7] {
            model.selectZipMethod(at: index)
            reference.selectZipMethod(at: index)
            for level in [Int.min, -1, 0, 1, 4, 6, 9, 10, 19, 20, Int.max] {
                model.changeZipLevel(to: level)
                reference.changeZipLevel(to: level)
                let context = "\(index) \(level)", method = reference.preferences.zipMethod
                XCTAssertEqual(fixture.stored, fixture.referenceStored, context)
                XCTAssertEqual(model.zipMethodIndex, controller.zipMethodPopup.indexOfSelectedItem, context)
                XCTAssertEqual(PreferencesViewModel.zipMethods[model.zipMethodIndex], method, context)
                XCTAssertEqual(model.zipLevelLabel, String(reference.zipLevel), context)
                XCTAssertEqual(controller.zipLevelLabel.stringValue, String(reference.zipLevel), context)
                XCTAssertEqual(controller.zipLevelSlider.integerValue, reference.zipLevel, context)
                XCTAssertEqual(controller.zipLevelSlider.minValue, reference.zipUsesLZMA ? 0 : 1, context)
                XCTAssertEqual(controller.zipLevelSlider.maxValue, method == .zstd ? 19 : 9, context)
                XCTAssertEqual(controller.zipLevelSlider.numberOfTickMarks, reference.zipUsesLZMA ? 10 : method == .zstd ? 19 : 9, context)
                XCTAssertEqual(controller.zipLevelSlider.isEnabled, method != .stored, context)
                XCTAssertEqual(notes.first?.isHidden, method == .deflate || method == .stored, context)
            }
        }
    }

    // MARK: - 比較

    /// internal・private の項目を含む、すべての stored property。
    private static func fields(_ options: WriterOptions) -> [String: String] {
        Dictionary(uniqueKeysWithValues: Mirror(reflecting: options).children.map { ($0.label ?? "", String(describing: $0.value)) })
    }

    private static func differences(_ lhs: WriterOptions, _ rhs: WriterOptions) -> Set<String> {
        let left = fields(lhs), right = fields(rhs)
        return Set(left.keys).union(right.keys).filter { left[$0] != right[$0] }
    }

    /// 組み合わせが多いため、食い違いだけを集めて一度に報告する。
    private struct Mismatches {
        private var comparisons = 0, count = 0, samples: [String] = []

        mutating func check<Value: Equatable>(_ actual: Value, _ expected: Value, _ context: @autoclosure () -> String) {
            comparisons += 1
            guard actual != expected else { return }
            record("\(context()): \(actual) != \(expected)")
        }

        mutating func compare(_ actual: WriterOptions, _ expected: WriterOptions, _ context: @autoclosure () -> String) {
            comparisons += 1
            let left = WriterOptionsReferenceTests.fields(actual), right = WriterOptionsReferenceTests.fields(expected)
            guard left != right else { return }
            let names = WriterOptionsReferenceTests.differences(actual, expected).sorted()
            record("\(context()): " + names.map { "\($0) \(left[$0] ?? "-") != \(right[$0] ?? "-")" }.joined(separator: ", "))
        }

        private mutating func record(_ text: String) {
            count += 1
            if samples.count < 10 { samples.append(text) }
        }

        func assertNone(file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertGreaterThan(comparisons, 0, file: file, line: line)
            XCTAssertEqual(count, 0, "\(comparisons)\n" + samples.joined(separator: "\n"), file: file, line: line)
        }
    }

    private static func reference(_ level: Panel.Level) -> Reference.Level { .init(rawValue: level.rawValue)! }
    private static func reference(_ method: Panel.Method) -> Reference.Method { .init(rawValue: method.rawValue)! }

    @MainActor private func compare(_ panel: Panel, _ reference: ReferenceSavePanelController, _ fixture: PanelFixture,
                                    into mismatches: inout Mismatches, _ context: @autoclosure () -> String) {
        let actual = [
            "format": "\(panel.format)", "stream": "\(panel.singleStreamFormat as Any)", "method": panel.method.rawValue,
            "level": "\(panel.level.rawValue)", "methods": "\(panel.methods.map(\.rawValue))", "levels": "\(panel.levels.map(\.rawValue))",
            "indices": "\([panel.selectedIndex, panel.selectedMethodIndex, panel.selectedLevelIndex])",
            "flags": "\([panel.isLevelEnabled, panel.startsAtZero, panel.usesZstd, panel.showsZipCompatibilityNote, panel.showsSevenZipOptions])",
            "sevenZip": "\(panel.sevenZipSolid) \(panel.sevenZipFilter)", "extension": panel.filenameExtension
        ]
        let expected = [
            "format": "\(reference.format)", "stream": "\(reference.singleStreamFormat as Any)", "method": reference.method.rawValue,
            "level": "\(reference.level.rawValue)", "methods": "\(reference.methods.map(\.rawValue))", "levels": "\(reference.levels.map(\.rawValue))",
            "indices": "\([reference.selectedIndex, reference.selectedMethodIndex, reference.selectedLevelIndex])",
            "flags": "\([reference.isLevelEnabled, reference.startsAtZero, reference.usesZstd, reference.showsZipCompatibilityNote, reference.showsSevenZipOptions])",
            "sevenZip": "\(reference.sevenZipSolid) \(reference.sevenZipFilter)", "extension": reference.filenameExtension
        ]
        mismatches.check(actual, expected, context())
        mismatches.compare(panel.writerOptions, reference.writerOptions, context())
        mismatches.compare(fixture.plan(for: panel).options, fixture.referenceOptions(for: reference), "plan " + context())
    }

    // MARK: - 設定値の組み合わせ

    private static func methodVariants(of base: ArchivePreferences, for format: GyoshukuKit.ArchiveFormat) -> [ArchivePreferences] {
        func variants<Value>(_ field: WritableKeyPath<ArchivePreferences, Value>, _ values: [Value]) -> [ArchivePreferences] {
            values.map { value in
                var preferences = base
                preferences[keyPath: field] = value
                return preferences
            }
        }
        return switch format {
        case .zip: variants(\.zipMethod, [.deflate, .stored, .bzip2, .lzma, .xz, .zstd, .ppmd])
        case .sevenZip: variants(\.sevenZipMethod, ArchivePreferences.SevenZipMethod.allCases)
        case .lha: variants(\.lhaMethod, ArchivePreferences.LhaMethod.allCases)
        default: [base]
        }
    }

    /// 既定値と異なり、項目どうしでも異なるレベル。
    private static var distinctStored: [String: Any] {
        [Key.zipMethod: "xz", Key.zipLevel: 2, Key.zipLZMALevel: 4, Key.zipZstdLevel: 17, Key.zipPPMdLevel: 8, Key.tarGzipLevel: 3,
         Key.tarBzip2Level: 5, Key.tarXZLevel: 7, Key.tarZstdLevel: 12, Key.tarLzipLevel: 1, Key.tarLZMALevel: 8,
         Key.sevenZipMethod: "bzip2", Key.sevenZipLevel: 4, Key.sevenZipPPMdLevel: 7, Key.sevenZipSolid: true, Key.sevenZipFilter: "arm64",
         Key.lhaMethod: "lh7", Key.lhaLevel: 5, Key.compressionThreads: 6, Key.powerPolicy: "alwaysUseAllCores", Key.prefersSpeed: true,
         Key.zipSkipsCompressedTypes: false, Key.tarPreservesOwnerIDs: true, Key.additionPosition: "beginning",
         Key.tarCarriedOwnerIDs: "reset", Key.defaultFormat: "7z"]
    }

    private static var uncompressedStored: [String: Any] {
        [Key.zipMethod: "stored", Key.zipLevel: 8, Key.sevenZipMethod: "deflate", Key.sevenZipLevel: -1, Key.lhaMethod: "lh6", Key.lhaLevel: -1,
         Key.tarPreservesOwnerIDs: true, Key.defaultFormat: "lzh"]
    }

    /// 書庫の形式と単独 stream の番号。間の二つは区切りと見出し。
    private static var formatIndices: [Int] {
        let formats = ReferenceCompressionOptions.formats.count
        return Array(0..<formats) + ArchiveCreationPlan.singleStreamFormats.indices.map { formats + 2 + $0 }
    }

    private static var panelStates: [([String: Any], [Int])] {
        let zip = Reference.formats.firstIndex(of: .zip)!, sevenZip = Reference.formats.firstIndex(of: .sevenZip)!
        let lha = Reference.formats.firstIndex(of: .lha)!
        var states: [([String: Any], [Int])] = [([:], formatIndices + [0, 13]), (distinctStored, formatIndices + [0, 13]), (uncompressedStored, formatIndices)]
        for method in ["deflate", "stored", "bzip2", "lzma", "xz", "zstd", "ppmd"] {
            for (level, lzma, zstd, ppmd) in [(1, 0, 1, 1), (6, 6, 3, 6), (9, 9, 19, 9), (42, 10, 20, 0)] {
                states.append(([Key.zipMethod: method, Key.zipLevel: level, Key.zipLZMALevel: lzma, Key.zipZstdLevel: zstd, Key.zipPPMdLevel: ppmd], [zip]))
            }
        }
        for method in ["lzma2", "lzma", "deflate", "bzip2", "ppmd", "copy"] {
            for (level, ppmd) in [(-1, 1), (0, 9), (1, 6), (6, 3), (9, 10)] {
                states.append(([Key.sevenZipMethod: method, Key.sevenZipLevel: level, Key.sevenZipPPMdLevel: ppmd], [sevenZip]))
            }
        }
        for method in ["lh5", "lh6", "lh7", "stored"] {
            for level in [-1, 0, 1, 6, 9] { states.append(([Key.lhaMethod: method, Key.lhaLevel: level], [lha])) }
        }
        return states
    }

    // MARK: - 保存値の読み書き

    private static func replaceStored(_ values: [String: Any], in defaults: UserDefaults) {
        // @YES と @1 の等価判定で書き込みが省かれないよう、元の値を除く。
        for key in Key.all { defaults.removeObject(forKey: key) }
        for (key, value) in values { defaults.set(value, forKey: key) }
    }

    /// @YES と @1 のように等しい値も、型を付けて区別する。
    private static func stored(in defaults: UserDefaults) -> [String: String] {
        var result: [String: String] = [:]
        for key in Key.all {
            guard let value = defaults.object(forKey: key) else { continue }
            if let number = value as? NSNumber {
                result[key] = CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean \(number.boolValue)"
                    : CFNumberIsFloatType(number as CFNumber) ? "float \(number)" : "integer \(number)"
            } else if let string = value as? String { result[key] = "string \(string)" }
            else { result[key] = "\(type(of: value)) \(value)" }
        }
        return result
    }

    /// 製品側と写しの側に同じ保存値を持つ別々の領域を渡し、片方の書き込みが他方を隠さないようにする。
    @MainActor private final class PanelFixture {
        let suite: ArchivePreferencesTestDefaults, referenceSuite: ArchivePreferencesTestDefaults
        let store: ArchivePreferencesStore, referenceStore: ReferenceArchivePreferencesStore
        private let creator: ArchiveCreationController
        private let directory: ArchiveTestDirectory
        private let source: URL

        init() throws {
            suite = try ArchivePreferencesTestDefaults()
            referenceSuite = try ArchivePreferencesTestDefaults()
            store = ArchivePreferencesStore(defaults: suite.defaults)
            referenceStore = ReferenceArchivePreferencesStore(defaults: referenceSuite.defaults)
            creator = ArchiveCreationController(store: store)
            directory = try ArchiveTestDirectory()
            source = directory.url.appendingPathComponent("source.txt")
            try Data("source".utf8).write(to: source)
        }

        var stored: [String: String] { WriterOptionsReferenceTests.stored(in: suite.defaults) }
        var referenceStored: [String: String] { WriterOptionsReferenceTests.stored(in: referenceSuite.defaults) }

        func replaceStored(_ values: [String: Any]) {
            for defaults in [suite.defaults, referenceSuite.defaults] { WriterOptionsReferenceTests.replaceStored(values, in: defaults) }
        }

        func panels() throws -> (Panel, ReferenceSavePanelController) {
            let panel = Panel(store: store, sources: [source])
            XCTAssertTrue(panel.offersSingleStream)
            return (panel, ReferenceSavePanelController(store: referenceStore, offersSingleStream: true))
        }

        /// 保存パネルの確定時に ArchiveCreationController.create が渡す引数。
        func plan(for panel: Panel, encryption: ArchiveEncryptionSettings = .init()) -> ArchiveCreationPlan {
            creator.creationPlan(sources: [source], destination: directory.url.appendingPathComponent("output"), format: panel.format,
                                 level: panel.level, encryption: encryption, method: panel.method, sevenZipSolid: panel.sevenZipSolid,
                                 sevenZipFilter: panel.sevenZipFilter, singleStreamFormat: panel.singleStreamFormat)
        }

        func referenceOptions(for panel: ReferenceSavePanelController) -> WriterOptions {
            Reference.creationOptions(preferences: referenceStore.preferences, format: panel.format, level: panel.level, method: panel.method,
                                      sevenZipSolid: panel.sevenZipSolid, sevenZipFilter: panel.sevenZipFilter,
                                      singleStreamFormat: panel.singleStreamFormat)
        }
    }
}
