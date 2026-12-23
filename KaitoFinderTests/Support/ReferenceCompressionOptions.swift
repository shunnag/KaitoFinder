import CoreFoundation
import Foundation
import GyoshukuKit
@testable import KaitoFinder

// 方式とレベルの表へまとめる前の、WriterOptions・保存値・保存パネル・設定画面の導出の写し。
// 製品側の整理で比較の基準が動かないよう、範囲・補助関数・保存キーもここに写し、製品側の対応する処理は呼ばない。

nonisolated enum ReferenceCompressionOptions {
    static let formats: [GyoshukuKit.ArchiveFormat] = [.zip, .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLzip, .tarLZMA, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive, .sevenZip, .lha]
    static let compressionThreadRange = 1...1024
    static let listTextSizeRange = 10...16
    static let dictionaryLimitChoices = [1, 8]

    static func writerPolicy(_ policy: ArchivePreferences.PowerPolicy) -> CompressionPowerPolicy {
        switch policy {
        case .reduceInLowPowerMode: .reduceInLowPowerMode
        case .reduceInLowPowerModeOrThermalPressure: .reduceInLowPowerModeOrThermalPressure
        case .alwaysUseAllCores: .alwaysUseAllCores
        }
    }

    static func writerMode(_ filter: ArchivePreferences.SevenZipFilter) -> SevenZipFilterMode {
        switch filter {
        case .none: .none
        case .auto: .auto
        case .bcjX86: .bcjX86
        case .arm64: .arm64
        case .delta: .delta(distance: 4)
        }
    }

    static func lzmaOption(_ level: Int, apple: Bool = false) -> Int? {
        let level = min(9, max(0, level))
        return apple && level == 6 ? nil : level
    }

    static func validLevel(_ level: Int, range: ClosedRange<Int>, fallback: Int) -> Int {
        range.contains(level) ? level : fallback
    }

    static func clampedLevel(_ level: Int) -> Int { min(9, max(1, level)) }

    enum Level: Int, CaseIterable, Sendable {
        case none = -1, zero = 0, fast = 1, two, three, four, five, normal, seven, high, maximum
        case ten, eleven, twelve, thirteen, fourteen, fifteen, sixteen, seventeen, eighteen, nineteen

        func applying(to options: WriterOptions, format: GyoshukuKit.ArchiveFormat) -> WriterOptions {
            var options = options
            let level = rawValue
            switch format {
            case .zip:
                if self == .none { options.compressionMethod = .stored }
                else {
                    if options.compressionMethod == .stored { options.compressionMethod = .deflate }
                    switch options.compressionMethod {
                    case .deflate: options.deflateLevel = level
                    case .bzip2: options.bzip2Level = level
                    case .lzma, .xz: options.lzmaLevel = ReferenceCompressionOptions.lzmaOption(level, apple: options.compressionMethod == .xz)
                    case .zstd: options.zstdLevel = level
                    case .ppmd: options.ppmdLevel = level
                    case .stored: break
                    }
                }
            case .sevenZip:
                if self == .none { options.sevenZipMethod = .copy }
                else {
                    if options.sevenZipMethod == .copy { options.sevenZipMethod = .lzma2 }
                    switch options.sevenZipMethod {
                    case .deflate: options.deflateLevel = level
                    case .bzip2: options.bzip2Level = level
                    case .lzma, .lzma2: options.lzmaLevel = ReferenceCompressionOptions.lzmaOption(level, apple: options.sevenZipMethod == .lzma2)
                    case .ppmd: options.ppmdLevel = level
                    case .copy: break
                    }
                }
            case .lha:
                if self == .none { options.lhaMethod = .stored }
                else {
                    if options.lhaMethod == .stored { options.lhaMethod = .lh5 }
                    options.lhaLevel = level
                }
            case .tarZstd: options.zstdLevel = level
            case .tarGzip: options.deflateLevel = level
            case .tarBzip2: options.bzip2Level = level
            case .tarXZ, .tarLZMA, .tarLzip: options.lzmaLevel = ReferenceCompressionOptions.lzmaOption(level, apple: format == .tarXZ)
            case .tar, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive: break
            }
            return options
        }
    }

    enum Method: String, CaseIterable, Sendable {
        case deflate = "Deflate", bzip2 = "BZip2", lzma = "LZMA", xz = "XZ", lzma2 = "LZMA2"
        case zstd = "Zstandard", ppmd = "PPMd"
        case lh5, lh6, lh7

        func applying(to options: WriterOptions, format: GyoshukuKit.ArchiveFormat) -> WriterOptions {
            var options = options
            if format == .zip {
                options.compressionMethod = switch self {
                case .bzip2: .bzip2
                case .lzma: .lzma
                case .xz: .xz
                case .zstd: .zstd
                case .ppmd: .ppmd
                default: .deflate
                }
            } else if format == .sevenZip {
                options.sevenZipMethod = switch self {
                case .lzma: .lzma
                case .deflate: .deflate
                case .bzip2: .bzip2
                case .ppmd: .ppmd
                default: .lzma2
                }
            } else if format == .lha {
                options.lhaMethod = switch self {
                case .lh6: .lh6
                case .lh7: .lh7
                default: .lh5
                }
            }
            return options
        }
    }

    /// ArchiveCreationController.creationPlan が作る options。
    static func creationOptions(preferences: ArchivePreferences, format: GyoshukuKit.ArchiveFormat, level: Level? = nil,
                                encryption: ArchiveEncryptionSettings = .init(), method: Method? = nil, sevenZipSolid: Bool? = nil,
                                sevenZipFilter: ArchivePreferences.SevenZipFilter? = nil, singleStreamFormat: SingleStreamFormat? = nil) -> WriterOptions {
        var defaults = preferences.referenceWriterOptions(for: format)
        if let method { defaults = method.applying(to: defaults, format: format) }
        if format == .sevenZip {
            if let sevenZipSolid { defaults.sevenZipSolid = sevenZipSolid ? .on(blockSize: nil, filesPerBlock: nil) : .off }
            if let sevenZipFilter { defaults.sevenZipFilter = writerMode(sevenZipFilter) }
        }
        if singleStreamFormat != nil { defaults.preserveOwnerIDs = false }
        return encryption.applying(to: level?.applying(to: defaults, format: format) ?? defaults, format: format)
    }
}

nonisolated extension ArchivePreferences {
    func referenceWriterOptions(for format: GyoshukuKit.ArchiveFormat) -> WriterOptions {
        let placement: AdditionPlacement = additionPosition == .end ? .end : .beginning
        let owners: CarriedOwnerIDs = tarCarriedOwnerIDs == .keep ? .keep : .reset
        var options = WriterOptions(prefersSpeed: prefersSpeed, powerPolicy: ReferenceCompressionOptions.writerPolicy(powerPolicy),
                                    additionPlacement: format == .zip ? .end : placement)
        if format.isTarFamily {
            options.preserveOwnerIDs = tarPreservesOwnerIDs
            options.carriedTarOwnerIDs = owners
        }
        switch format {
        case .zip:
            options.compressionMethod = switch zipMethod {
            case .stored: .stored
            case .deflate: .deflate
            case .bzip2: .bzip2
            case .lzma: .lzma
            case .xz: .xz
            case .zstd: .zstd
            case .ppmd: .ppmd
            }
            options.deflateLevel = ReferenceCompressionOptions.clampedLevel(zipLevel)
            if zipMethod == .bzip2 { options.bzip2Level = ReferenceCompressionOptions.clampedLevel(zipLevel) }
            if zipMethod == .lzma || zipMethod == .xz {
                options.lzmaLevel = ReferenceCompressionOptions.lzmaOption(zipLZMALevel, apple: zipMethod == .xz)
            }
            options.zstdLevel = ReferenceCompressionOptions.validLevel(zipZstdLevel, range: 1...19, fallback: 3)
            options.ppmdLevel = ReferenceCompressionOptions.validLevel(zipPPMdLevel, range: 1...9, fallback: 6)
            options.useCompressionHeuristic = zipSkipsCompressedTypes
        case .tarGzip: options.deflateLevel = ReferenceCompressionOptions.clampedLevel(tarGzipLevel)
        case .tarBzip2: options.bzip2Level = ReferenceCompressionOptions.clampedLevel(tarBzip2Level)
        case .tarZstd: options.zstdLevel = ReferenceCompressionOptions.validLevel(tarZstdLevel, range: 1...19, fallback: 3)
        case .tarXZ: options.lzmaLevel = ReferenceCompressionOptions.lzmaOption(tarXZLevel, apple: true)
        case .tarLzip: options.lzmaLevel = ReferenceCompressionOptions.lzmaOption(tarLzipLevel)
        case .tarLZMA: options.lzmaLevel = ReferenceCompressionOptions.lzmaOption(tarLZMALevel)
        case .sevenZip:
            options.sevenZipMethod = switch sevenZipMethod {
            case .lzma2: .lzma2
            case .lzma: .lzma
            case .deflate: .deflate
            case .bzip2: .bzip2
            case .ppmd: .ppmd
            case .copy: .copy
            }
            options.ppmdLevel = ReferenceCompressionOptions.validLevel(sevenZipPPMdLevel, range: 1...9, fallback: 6)
            options.sevenZipSolid = sevenZipSolid ? .on(blockSize: nil, filesPerBlock: nil) : .off
            options.sevenZipFilter = ReferenceCompressionOptions.writerMode(sevenZipFilter)
            if sevenZipLevel == -1 { options.sevenZipMethod = .copy }
            switch options.sevenZipMethod {
            case .lzma2, .lzma: options.lzmaLevel = ReferenceCompressionOptions.lzmaOption(sevenZipLevel, apple: options.sevenZipMethod == .lzma2)
            case .deflate: options.deflateLevel = ReferenceCompressionOptions.clampedLevel(sevenZipLevel)
            case .bzip2: options.bzip2Level = ReferenceCompressionOptions.clampedLevel(sevenZipLevel)
            case .ppmd, .copy: break
            }
        case .lha:
            options.lhaMethod = switch lhaMethod {
            case .lh5: .lh5
            case .lh6: .lh6
            case .lh7: .lh7
            case .stored: .stored
            }
            if lhaLevel == -1 { options.lhaMethod = .stored }
            options.lhaLevel = ReferenceCompressionOptions.clampedLevel(lhaLevel)
        case .tar, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive: break
        }
        if compressionThreads != 0 { options.compressionThreads = compressionThreads }
        return options
    }
}

final class ReferenceArchivePreferencesStore {
    nonisolated enum Key {
        // 保存パネルと同じキーと拡張子の表現を使う。
        static let defaultFormat = "ArchiveCreationFormat"
        static let compressionThreads = "ArchiveCompressionThreads"
        static let powerPolicy = "ArchiveCompressionPowerPolicy"
        static let dictionaryLimit = "ArchiveExtractionDictionaryLimitGiB"
        static let prefersSpeed = "ArchiveCompressionPrefersSpeed"
        static let sevenZipMethod = "ArchiveSevenZipMethod"
        static let lhaMethod = "ArchiveLhaMethod"
        static let zipMethod = "ArchiveZipMethod"
        static let zipLZMALevel = "ArchiveZipLZMALevel"
        static let zipZstdLevel = "ArchiveZipZstdLevel"
        static let zipPPMdLevel = "ArchiveZipPPMdLevel"
        static let tarZstdLevel = "ArchiveTarZstdLevel"
        static let sevenZipPPMdLevel = "ArchiveSevenZipPPMdLevel"
        static let sevenZipSolid = "ArchiveSevenZipSolid"
        static let sevenZipFilter = "ArchiveSevenZipFilter"
        static let tarXZLevel = "ArchiveTarXZLevel"
        static let tarLzipLevel = "ArchiveTarLzipLevel"
        static let tarLZMALevel = "ArchiveTarLZMALevel"
        static let sevenZipLevel = "ArchiveSevenZipLevel"
        static let lhaLevel = "ArchiveLhaLevel"
        static let zipLevel = "ArchiveZipLevel"
        static let zipSkipsCompressedTypes = "ArchiveZipSkipsCompressedTypes"
        static let tarGzipLevel = "ArchiveTarGzipLevel"
        static let tarBzip2Level = "ArchiveTarBzip2Level"
        static let tarPreservesOwnerIDs = "ArchiveTarPreservesOwnerIDs"
        static let additionPosition = "ArchiveAdditionPlacement"
        static let tarCarriedOwnerIDs = "ArchiveTarCarriedOwnerIDs"
        static let extractionDestination = "ArchiveExtractionDestination"
        static let folderPolicy = "ArchiveFolderPolicy"
        static let trashesArchiveAfterExtraction = "ArchiveTrashesArchiveAfterExtraction"
        static let revealsExtractedItemsInFinder = "ArchiveRevealsExtractedItems"
        static let keepsFoldersOnTop = "ArchiveKeepsFoldersOnTop"
        static let showsHiddenFiles = "ArchiveShowsHiddenFiles"
        static let showsWelcomeWindowAtLaunch = "ArchiveShowsWelcomeAtLaunch"
        static let renamesOnClick = "ArchiveRenamesOnClick"
        static let saveBehavior = "ArchiveSaveBehavior"
        static let openingBehavior = "ArchiveOpeningBehavior"
        static let folderOpening = "ArchiveFolderOpening"
        static let listIconSize = "ArchiveListIconSize"
        static let listTextSize = "ArchiveListTextSize"
        static let excludesDSStore = "ArchiveExcludesDSStore"
        static let excludesHiddenFiles = "ArchiveExcludesHiddenFiles"

        static let all = [
            defaultFormat, compressionThreads, powerPolicy, dictionaryLimit, prefersSpeed,
            sevenZipMethod, lhaMethod, zipMethod, zipLZMALevel, zipZstdLevel,
            zipPPMdLevel, tarZstdLevel, sevenZipPPMdLevel, sevenZipSolid, sevenZipFilter,
            tarXZLevel, tarLzipLevel, tarLZMALevel, sevenZipLevel, lhaLevel,
            zipLevel, zipSkipsCompressedTypes, tarGzipLevel, tarBzip2Level, tarPreservesOwnerIDs,
            additionPosition, tarCarriedOwnerIDs, extractionDestination, folderPolicy, trashesArchiveAfterExtraction,
            revealsExtractedItemsInFinder, keepsFoldersOnTop, showsHiddenFiles, showsWelcomeWindowAtLaunch, renamesOnClick,
            saveBehavior, openingBehavior, folderOpening, listIconSize, listTextSize,
            excludesDSStore, excludesHiddenFiles
        ]
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    private var storedPowerPolicy: ArchivePreferences.PowerPolicy {
        defaults.string(forKey: Key.powerPolicy)
            .flatMap(ArchivePreferences.PowerPolicy.init(rawValue:)) ?? .reduceInLowPowerMode
    }

    private var storedDictionaryLimitGiB: Int {
        guard let number = defaults.object(forKey: Key.dictionaryLimit) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue),
              ReferenceCompressionOptions.dictionaryLimitChoices.contains(number.intValue) else { return 1 }
        return number.intValue
    }

    var preferences: ArchivePreferences {
        get {
            var value = ArchivePreferences()
            let savedFormat = defaults.string(forKey: Key.defaultFormat)
            value.defaultFormat = ReferenceCompressionOptions.formats.first {
                ArchiveCreationPlan.filenameExtension(for: $0) == savedFormat
            } ?? value.defaultFormat
            value.compressionThreads = threads(forKey: Key.compressionThreads)
            value.powerPolicy = storedPowerPolicy
            value.dictionaryLimitGiB = storedDictionaryLimitGiB
            value.prefersSpeed = boolean(forKey: Key.prefersSpeed, fallback: value.prefersSpeed)
            value.zipMethod = defaults.string(forKey: Key.zipMethod).flatMap(ArchivePreferences.ZipMethod.init(rawValue:))
                ?? value.zipMethod
            value.zipLZMALevel = level(forKey: Key.zipLZMALevel, range: 0...9)
            value.zipZstdLevel = level(forKey: Key.zipZstdLevel, fallback: 3, range: 1...19)
            value.zipPPMdLevel = level(forKey: Key.zipPPMdLevel, fallback: 6, range: 1...9)
            value.tarZstdLevel = level(forKey: Key.tarZstdLevel, fallback: 3, range: 1...19)
            value.sevenZipPPMdLevel = level(forKey: Key.sevenZipPPMdLevel, fallback: 6, range: 1...9)
            value.sevenZipSolid = boolean(forKey: Key.sevenZipSolid, fallback: false)
            value.sevenZipFilter = defaults.string(forKey: Key.sevenZipFilter)
                .flatMap(ArchivePreferences.SevenZipFilter.init(rawValue:)) ?? .none
            value.tarXZLevel = level(forKey: Key.tarXZLevel, range: 0...9)
            value.tarLzipLevel = level(forKey: Key.tarLzipLevel, range: 0...9)
            value.tarLZMALevel = level(forKey: Key.tarLZMALevel, range: 0...9)
            value.sevenZipLevel = level(forKey: Key.sevenZipLevel, range: -1...9)
            value.lhaLevel = level(forKey: Key.lhaLevel, range: -1...9)
            if value.lhaLevel == 0 { value.lhaLevel = 6 }
            value.sevenZipMethod = defaults.string(forKey: Key.sevenZipMethod).flatMap(ArchivePreferences.SevenZipMethod.init(rawValue:)) ?? value.sevenZipMethod
            if value.sevenZipLevel == 0, [.deflate, .bzip2].contains(value.sevenZipMethod) { value.sevenZipLevel = 6 }
            value.lhaMethod = defaults.string(forKey: Key.lhaMethod).flatMap(ArchivePreferences.LhaMethod.init(rawValue:)) ?? value.lhaMethod
            value.zipLevel = level(forKey: Key.zipLevel)
            value.zipSkipsCompressedTypes = boolean(forKey: Key.zipSkipsCompressedTypes, fallback: value.zipSkipsCompressedTypes)
            value.tarGzipLevel = level(forKey: Key.tarGzipLevel)
            value.tarBzip2Level = level(forKey: Key.tarBzip2Level, fallback: 9)
            value.tarPreservesOwnerIDs = boolean(forKey: Key.tarPreservesOwnerIDs, fallback: value.tarPreservesOwnerIDs)
            value.additionPosition = defaults.string(forKey: Key.additionPosition)
                .flatMap(ArchivePreferences.AdditionPosition.init(rawValue:)) ?? value.additionPosition
            value.tarCarriedOwnerIDs = defaults.string(forKey: Key.tarCarriedOwnerIDs)
                .flatMap(ArchivePreferences.CarriedOwnerIDPolicy.init(rawValue:)) ?? value.tarCarriedOwnerIDs
            value.extractionDestination = defaults.string(forKey: Key.extractionDestination)
                .flatMap(ArchivePreferences.ExtractionDestination.init(rawValue:)) ?? value.extractionDestination
            value.folderPolicy = defaults.string(forKey: Key.folderPolicy)
                .flatMap(ArchivePreferences.FolderPolicy.init(rawValue:)) ?? value.folderPolicy
            value.trashesArchiveAfterExtraction = boolean(forKey: Key.trashesArchiveAfterExtraction,
                                                         fallback: value.trashesArchiveAfterExtraction)
            value.revealsExtractedItemsInFinder = boolean(forKey: Key.revealsExtractedItemsInFinder,
                                                        fallback: value.revealsExtractedItemsInFinder)
            value.keepsFoldersOnTop = boolean(forKey: Key.keepsFoldersOnTop, fallback: value.keepsFoldersOnTop)
            value.showsHiddenFiles = boolean(forKey: Key.showsHiddenFiles, fallback: value.showsHiddenFiles)
            value.showsWelcomeWindowAtLaunch = boolean(forKey: Key.showsWelcomeWindowAtLaunch,
                                                      fallback: value.showsWelcomeWindowAtLaunch)
            value.renamesOnClick = boolean(forKey: Key.renamesOnClick, fallback: value.renamesOnClick)
            value.saveBehavior = defaults.string(forKey: Key.saveBehavior)
                .flatMap(ArchivePreferences.SaveBehavior.init(rawValue:)) ?? value.saveBehavior
            value.openingBehavior = defaults.string(forKey: Key.openingBehavior)
                .flatMap(ArchivePreferences.OpeningBehavior.init(rawValue:)) ?? value.openingBehavior
            value.folderOpening = defaults.string(forKey: Key.folderOpening)
                .flatMap(ArchivePreferences.FolderOpening.init(rawValue:)) ?? value.folderOpening
            value.listIconSize = defaults.string(forKey: Key.listIconSize)
                .flatMap(ArchivePreferences.ListIconSize.init(rawValue:)) ?? value.listIconSize
            if let number = defaults.object(forKey: Key.listTextSize) as? NSNumber,
               CFGetTypeID(number) != CFBooleanGetTypeID(),
               number.doubleValue == Double(number.intValue), ReferenceCompressionOptions.listTextSizeRange.contains(number.intValue) {
                value.listTextSize = number.intValue
            }
            value.excludesDSStore = boolean(forKey: Key.excludesDSStore, fallback: value.excludesDSStore)
            value.excludesHiddenFiles = boolean(forKey: Key.excludesHiddenFiles, fallback: value.excludesHiddenFiles)
            return value
        }
        set {
            defaults.set(ArchiveCreationPlan.filenameExtension(for: newValue.defaultFormat), forKey: Key.defaultFormat)
            defaults.set(ReferenceCompressionOptions.compressionThreadRange.contains(newValue.compressionThreads)
                         ? newValue.compressionThreads : 0, forKey: Key.compressionThreads)
            defaults.set(newValue.powerPolicy.rawValue, forKey: Key.powerPolicy)
            defaults.set(ReferenceCompressionOptions.dictionaryLimitChoices.contains(newValue.dictionaryLimitGiB)
                         ? newValue.dictionaryLimitGiB : 1, forKey: Key.dictionaryLimit)
            defaults.set(newValue.prefersSpeed, forKey: Key.prefersSpeed)
            defaults.set((0...9).contains(newValue.zipLZMALevel) ? newValue.zipLZMALevel : 6, forKey: Key.zipLZMALevel)
            defaults.set(ReferenceCompressionOptions.validLevel(newValue.zipZstdLevel, range: 1...19, fallback: 3), forKey: Key.zipZstdLevel)
            defaults.set(ReferenceCompressionOptions.validLevel(newValue.zipPPMdLevel, range: 1...9, fallback: 6), forKey: Key.zipPPMdLevel)
            defaults.set(ReferenceCompressionOptions.validLevel(newValue.tarZstdLevel, range: 1...19, fallback: 3), forKey: Key.tarZstdLevel)
            defaults.set(ReferenceCompressionOptions.validLevel(newValue.sevenZipPPMdLevel, range: 1...9, fallback: 6), forKey: Key.sevenZipPPMdLevel)
            defaults.set(newValue.sevenZipSolid, forKey: Key.sevenZipSolid)
            defaults.set(newValue.sevenZipFilter.rawValue, forKey: Key.sevenZipFilter)
            defaults.set((0...9).contains(newValue.tarXZLevel) ? newValue.tarXZLevel : 6, forKey: Key.tarXZLevel)
            defaults.set((0...9).contains(newValue.tarLzipLevel) ? newValue.tarLzipLevel : 6, forKey: Key.tarLzipLevel)
            defaults.set((0...9).contains(newValue.tarLZMALevel) ? newValue.tarLZMALevel : 6, forKey: Key.tarLZMALevel)
            defaults.set((-1...9).contains(newValue.sevenZipLevel) && (newValue.sevenZipLevel != 0 || ![.deflate, .bzip2].contains(newValue.sevenZipMethod)) ? newValue.sevenZipLevel : 6, forKey: Key.sevenZipLevel)
            defaults.set((newValue.lhaLevel == -1 || (1...9).contains(newValue.lhaLevel)) ? newValue.lhaLevel : 6, forKey: Key.lhaLevel)
            defaults.set(newValue.sevenZipMethod.rawValue, forKey: Key.sevenZipMethod)
            defaults.set(newValue.lhaMethod.rawValue, forKey: Key.lhaMethod)
            defaults.set(newValue.zipMethod.rawValue, forKey: Key.zipMethod)
            defaults.set(ReferenceCompressionOptions.clampedLevel(newValue.zipLevel), forKey: Key.zipLevel)
            defaults.set(newValue.zipSkipsCompressedTypes, forKey: Key.zipSkipsCompressedTypes)
            defaults.set(ReferenceCompressionOptions.clampedLevel(newValue.tarGzipLevel), forKey: Key.tarGzipLevel)
            defaults.set(ReferenceCompressionOptions.clampedLevel(newValue.tarBzip2Level), forKey: Key.tarBzip2Level)
            defaults.set(newValue.tarPreservesOwnerIDs, forKey: Key.tarPreservesOwnerIDs)
            defaults.set(newValue.additionPosition.rawValue, forKey: Key.additionPosition)
            defaults.set(newValue.tarCarriedOwnerIDs.rawValue, forKey: Key.tarCarriedOwnerIDs)
            defaults.set(newValue.extractionDestination.rawValue, forKey: Key.extractionDestination)
            defaults.set(newValue.folderPolicy.rawValue, forKey: Key.folderPolicy)
            defaults.set(newValue.trashesArchiveAfterExtraction, forKey: Key.trashesArchiveAfterExtraction)
            defaults.set(newValue.revealsExtractedItemsInFinder, forKey: Key.revealsExtractedItemsInFinder)
            defaults.set(newValue.keepsFoldersOnTop, forKey: Key.keepsFoldersOnTop)
            defaults.set(newValue.showsHiddenFiles, forKey: Key.showsHiddenFiles)
            defaults.set(newValue.showsWelcomeWindowAtLaunch, forKey: Key.showsWelcomeWindowAtLaunch)
            defaults.set(newValue.renamesOnClick, forKey: Key.renamesOnClick)
            defaults.set(newValue.saveBehavior.rawValue, forKey: Key.saveBehavior)
            defaults.set(newValue.openingBehavior.rawValue, forKey: Key.openingBehavior)
            defaults.set(newValue.folderOpening.rawValue, forKey: Key.folderOpening)
            defaults.set(newValue.listIconSize.rawValue, forKey: Key.listIconSize)
            defaults.set(ReferenceCompressionOptions.listTextSizeRange.contains(newValue.listTextSize) ? newValue.listTextSize : 13,
                         forKey: Key.listTextSize)
            defaults.set(newValue.excludesDSStore, forKey: Key.excludesDSStore)
            defaults.set(newValue.excludesHiddenFiles, forKey: Key.excludesHiddenFiles)
        }
    }

    private func threads(forKey key: String) -> Int {
        guard let number = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue),
              number.intValue == 0 || ReferenceCompressionOptions.compressionThreadRange.contains(number.intValue) else { return 0 }
        return number.intValue
    }

    private func level(forKey key: String, fallback: Int = 6, range: ClosedRange<Int> = 1...9) -> Int {
        guard let number = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              range.contains(number.intValue), number.doubleValue == Double(number.intValue) else { return fallback }
        return number.intValue
    }

    private func boolean(forKey key: String, fallback: Bool) -> Bool {
        guard let number = defaults.object(forKey: key) as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return fallback }
        return number.boolValue
    }
}

final class ReferenceSavePanelController {
    private let store: ReferenceArchivePreferencesStore
    let offersSingleStream: Bool
    private(set) var format: GyoshukuKit.ArchiveFormat
    private(set) var singleStreamFormat: SingleStreamFormat?
    private(set) var method: ReferenceCompressionOptions.Method = .deflate
    private(set) var level: ReferenceCompressionOptions.Level = .normal
    var sevenZipSolid: Bool
    var sevenZipFilter: ArchivePreferences.SevenZipFilter
    private var choices: [String: (ReferenceCompressionOptions.Method, ReferenceCompressionOptions.Level)] = [:]
    private var methodLevels: [String: ReferenceCompressionOptions.Level] = [:]

    init(store: ReferenceArchivePreferencesStore, offersSingleStream: Bool = false) {
        self.store = store
        self.offersSingleStream = offersSingleStream
        format = store.preferences.defaultFormat
        sevenZipSolid = store.preferences.sevenZipSolid
        sevenZipFilter = store.preferences.sevenZipFilter
        resetChoice()
    }

    var selectedIndex: Int {
        if let singleStreamFormat { return ReferenceCompressionOptions.formats.count + 2 + ArchiveCreationPlan.singleStreamFormats.firstIndex(of: singleStreamFormat)! }
        return ReferenceCompressionOptions.formats.firstIndex(of: format)!
    }
    var filenameExtension: String {
        singleStreamFormat.map { ArchiveCreationPlan.filenameExtension(for: $0) } ?? ArchiveCreationPlan.filenameExtension(for: format)
    }
    var methods: [ReferenceCompressionOptions.Method] {
        guard singleStreamFormat == nil else { return [] }
        switch format {
        case .zip: return [.deflate, .bzip2, .lzma, .xz, .zstd, .ppmd]
        case .sevenZip: return [.lzma2, .lzma, .deflate, .bzip2, .ppmd]
        case .lha: return [.lh5, .lh6, .lh7]
        default: return []
        }
    }
    var selectedMethodIndex: Int { methods.firstIndex(of: method) ?? 0 }
    var showsZipCompatibilityNote: Bool { singleStreamFormat == nil && format == .zip && method != .deflate && level != .none }
    var isLevelEnabled: Bool { ![.tar, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive].contains(format) }
    var startsAtZero: Bool {
        [.tarXZ, .tarLZMA, .tarLzip].contains(format)
            || format == .zip && [.lzma, .xz].contains(method)
            || format == .sevenZip && [.lzma, .lzma2].contains(method)
    }
    var usesZstd: Bool { format == .tarZstd || format == .zip && method == .zstd }
    var showsSevenZipOptions: Bool { singleStreamFormat == nil && format == .sevenZip }
    var levels: [ReferenceCompressionOptions.Level] {
        guard isLevelEnabled else { return [.normal] }
        let numeric = (usesZstd ? 1...19 : startsAtZero ? 0...9 : 1...9).map { ReferenceCompressionOptions.Level(rawValue: $0)! }
        return !usesZstd && singleStreamFormat == nil && [.zip, .sevenZip, .lha].contains(format) ? [.none] + numeric : numeric
    }
    var selectedLevelIndex: Int { levels.firstIndex(of: level) ?? 0 }
    var writerOptions: WriterOptions {
        let defaults = store.preferences.referenceWriterOptions(for: format)
        var options = level.applying(to: method.applying(to: defaults, format: format), format: format)
        if showsSevenZipOptions {
            options.sevenZipSolid = sevenZipSolid ? .on(blockSize: nil, filesPerBlock: nil) : .off
            options.sevenZipFilter = ReferenceCompressionOptions.writerMode(sevenZipFilter)
        }
        if singleStreamFormat != nil {
            options.preserveOwnerIDs = false
            options.password = nil
            options.encryptsSevenZipHeaders = false
        }
        return options
    }

    func selectLevel(at index: Int) {
        guard isLevelEnabled, levels.indices.contains(index) else { return }
        level = levels[index]
        rememberChoice()
    }

    func selectMethod(at index: Int) {
        guard methods.indices.contains(index) else { return }
        rememberChoice()
        method = methods[index]
        if let saved = methodLevels[methodChoiceKey] { level = saved }
        else if method == .zstd { level = ReferenceCompressionOptions.Level(rawValue: store.preferences.zipZstdLevel) ?? .three }
        else if method == .ppmd {
            let value = format == .zip ? store.preferences.zipPPMdLevel : store.preferences.sevenZipPPMdLevel
            level = ReferenceCompressionOptions.Level(rawValue: value) ?? .normal
        }
        if !levels.contains(level) { level = usesZstd ? .three : .normal }
        rememberChoice()
    }

    private var methodChoiceKey: String { filenameExtension + ":" + method.rawValue }

    private func rememberChoice() {
        choices[filenameExtension] = (method, level)
        methodLevels[methodChoiceKey] = level
    }

    private func resetChoice() {
        if let choice = choices[filenameExtension] { (method, level) = choice; return }
        let preferences = store.preferences
        let options = preferences.referenceWriterOptions(for: format)
        let value: Int
        switch format {
        case .zip:
            method = switch options.compressionMethod {
            case .bzip2: .bzip2
            case .lzma: .lzma
            case .xz: .xz
            case .zstd: .zstd
            case .ppmd: .ppmd
            default: .deflate
            }
            value = options.compressionMethod == .stored ? -1 : method == .zstd ? options.zstdLevel : method == .ppmd ? options.ppmdLevel : (startsAtZero ? options.lzmaLevel ?? 6 : method == .bzip2 ? options.bzip2Level : options.deflateLevel)
        case .sevenZip:
            method = switch preferences.sevenZipMethod {
            case .lzma: .lzma
            case .deflate: .deflate
            case .bzip2: .bzip2
            case .ppmd: .ppmd
            default: .lzma2
            }
            value = options.sevenZipMethod == .copy ? -1 : method == .ppmd ? options.ppmdLevel : (startsAtZero ? options.lzmaLevel ?? 6 : method == .bzip2 ? options.bzip2Level : options.deflateLevel)
        case .lha:
            method = preferences.lhaMethod == .lh6 ? .lh6 : preferences.lhaMethod == .lh7 ? .lh7 : .lh5
            value = options.lhaMethod == .stored ? -1 : options.lhaLevel
        case .tarZstd: value = options.zstdLevel
        case .tarGzip: value = options.deflateLevel
        case .tarBzip2: value = options.bzip2Level
        default: value = options.lzmaLevel ?? 6
        }
        level = ReferenceCompressionOptions.Level(rawValue: value) ?? .normal
    }

    func selectFormat(at index: Int, persistsDefault: Bool = true) {
        if ReferenceCompressionOptions.formats.indices.contains(index) {
            rememberChoice()
            singleStreamFormat = nil
            format = ReferenceCompressionOptions.formats[index]
            resetChoice()
            if persistsDefault { store.preferences.defaultFormat = format }
        } else if offersSingleStream {
            let streamIndex = index - ReferenceCompressionOptions.formats.count - 2
            guard ArchiveCreationPlan.singleStreamFormats.indices.contains(streamIndex) else { return }
            rememberChoice()
            singleStreamFormat = ArchiveCreationPlan.singleStreamFormats[streamIndex]
            format = ArchiveCreationPlan.archiveFormat(for: singleStreamFormat!)
            resetChoice()
        }
    }
}

/// 設定画面のうち、方式とレベルの選択を保存値へ書く部分。
final class ReferencePreferencesViewModel {
    static let zipMethods: [ArchivePreferences.ZipMethod] = [.deflate, .stored, .bzip2, .lzma, .xz, .zstd, .ppmd]
    private let store: ReferenceArchivePreferencesStore

    init(store: ReferenceArchivePreferencesStore) { self.store = store }

    var preferences: ArchivePreferences { store.preferences }
    var zipUsesLZMA: Bool { preferences.zipMethod == .lzma || preferences.zipMethod == .xz }
    var zipLevel: Int {
        switch preferences.zipMethod {
        case .lzma, .xz: preferences.zipLZMALevel
        case .zstd: preferences.zipZstdLevel
        case .ppmd: preferences.zipPPMdLevel
        default: preferences.zipLevel
        }
    }

    func compressionController(for format: GyoshukuKit.ArchiveFormat) -> ReferenceSavePanelController {
        let controller = ReferenceSavePanelController(store: store)
        controller.selectFormat(at: ReferenceCompressionOptions.formats.firstIndex(of: format)!, persistsDefault: false)
        return controller
    }

    func selectCompressionMethod(at index: Int, for format: GyoshukuKit.ArchiveFormat) {
        let controller = compressionController(for: format)
        guard controller.methods.indices.contains(index) else { return }
        controller.selectMethod(at: index)
        changeCompressionDefault(controller)
    }

    func selectCompressionLevel(at index: Int, for format: GyoshukuKit.ArchiveFormat) {
        let controller = compressionController(for: format)
        guard controller.levels.indices.contains(index) else { return }
        controller.selectLevel(at: index)
        changeCompressionDefault(controller)
    }

    func changeCompressionDefault(_ controller: ReferenceSavePanelController) {
        var value = store.preferences
        switch controller.format {
        case .tarZstd: value.tarZstdLevel = controller.level.rawValue
        case .tarXZ: value.tarXZLevel = controller.level.rawValue
        case .tarLzip: value.tarLzipLevel = controller.level.rawValue
        case .tarLZMA: value.tarLZMALevel = controller.level.rawValue
        case .sevenZip:
            value.sevenZipMethod = switch controller.method {
            case .lzma: .lzma
            case .deflate: .deflate
            case .bzip2: .bzip2
            case .ppmd: .ppmd
            default: .lzma2
            }
            if controller.method == .ppmd && controller.level != .none {
                value.sevenZipPPMdLevel = controller.level.rawValue
                if value.sevenZipLevel == -1 { value.sevenZipLevel = 6 }
            } else { value.sevenZipLevel = controller.level.rawValue }
            value.sevenZipSolid = controller.sevenZipSolid
            value.sevenZipFilter = controller.sevenZipFilter
        case .lha:
            value.lhaMethod = controller.method == .lh6 ? .lh6 : controller.method == .lh7 ? .lh7 : .lh5
            value.lhaLevel = controller.level.rawValue
        default: return
        }
        store.preferences = value
    }

    func selectZipMethod(at index: Int) {
        guard Self.zipMethods.indices.contains(index) else { return }
        store.preferences.zipMethod = Self.zipMethods[index]
    }

    func changeZipLevel(to level: Int) {
        if preferences.zipMethod == .zstd { store.preferences.zipZstdLevel = ReferenceCompressionOptions.validLevel(level, range: 1...19, fallback: 3) }
        else if preferences.zipMethod == .ppmd { store.preferences.zipPPMdLevel = ReferenceCompressionOptions.validLevel(level, range: 1...9, fallback: 6) }
        else if zipUsesLZMA { store.preferences.zipLZMALevel = min(9, max(0, level)) }
        else { store.preferences.zipLevel = ReferenceCompressionOptions.clampedLevel(level) }
    }
}
