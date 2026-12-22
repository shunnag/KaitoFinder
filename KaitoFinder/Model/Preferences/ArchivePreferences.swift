import CoreFoundation
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization

/// 書き込み処理へ安全に渡せる設定値。展開設定は一括展開の入口から参照する。
nonisolated struct ArchivePreferences: Sendable, Equatable {
    enum ZipMethod: String, Sendable { case deflate, stored, bzip2, lzma, xz, zstd, ppmd }
    enum SevenZipMethod: String, Sendable, CaseIterable { case lzma2, lzma, deflate, bzip2, ppmd, copy }
    enum SevenZipFilter: String, Sendable, CaseIterable {
        case none, auto, bcjX86, arm64, delta

        var writerMode: SevenZipFilterMode {
            switch self {
            case .none: .none
            case .auto: .auto
            case .bcjX86: .bcjX86
            case .arm64: .arm64
            // 32 bit サンプルの同じ byte 位置を差分化する。
            case .delta: .delta(distance: 4)
            }
        }

        func title(bundle: Bundle = .main) -> String {
            switch self {
            case .none: String(localized: "なし", bundle: bundle)
            case .auto: String(localized: "自動", bundle: bundle)
            case .bcjX86: String(localized: "x86 (BCJ)", bundle: bundle)
            case .arm64: String(localized: "ARM64", bundle: bundle)
            case .delta: String(localized: "Delta", bundle: bundle)
            }
        }
    }
    enum LhaMethod: String, Sendable, CaseIterable { case lh5, lh6, lh7, stored }
    enum ExtractionDestination: String, Sendable { case sameFolder, ask }
    enum FolderPolicy: String, Sendable { case always, whenMultipleTopLevelItems, never }
    enum SaveBehavior: String, Sendable, CaseIterable { case immediate, onSave }
    enum OpeningBehavior: String, Sendable, CaseIterable { case system, newTab, newWindow }
    enum FolderOpening: String, Sendable, CaseIterable { case enter, expand }
    enum ListIconSize: String, Sendable, CaseIterable {
        case small, large
        var pointSize: CGFloat { self == .small ? 16 : 32 }
    }
    enum AdditionPosition: String, Sendable, CaseIterable { case end, beginning }
    enum CarriedOwnerIDPolicy: String, Sendable, CaseIterable { case keep, reset }
    enum PowerPolicy: String, Sendable, CaseIterable {
        case reduceInLowPowerMode, reduceInLowPowerModeOrThermalPressure, alwaysUseAllCores

        var writerPolicy: CompressionPowerPolicy {
            switch self {
            case .reduceInLowPowerMode: .reduceInLowPowerMode
            case .reduceInLowPowerModeOrThermalPressure: .reduceInLowPowerModeOrThermalPressure
            case .alwaysUseAllCores: .alwaysUseAllCores
            }
        }

        var decodePolicy: DecodePowerPolicy {
            switch self {
            case .reduceInLowPowerMode: .reduceInLowPowerMode
            case .reduceInLowPowerModeOrThermalPressure: .reduceInLowPowerModeOrThermalPressure
            case .alwaysUseAllCores: .alwaysUseAllCores
            }
        }

        func title(bundle: Bundle = .main) -> String {
            switch self {
            case .reduceInLowPowerMode: String(localized: "低電力モードで並列数を減らす", bundle: bundle)
            case .reduceInLowPowerModeOrThermalPressure: String(localized: "低電力モードや高温時に並列数を減らす", bundle: bundle)
            case .alwaysUseAllCores: String(localized: "常にすべてのコアを使う", bundle: bundle)
            }
        }
    }

    static let formats: [GyoshukuKit.ArchiveFormat] = [.zip, .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLzip, .tarLZMA, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive, .sevenZip, .lha]
    static let compressionThreadRange = WriterOptions.compressionThreadsRange
    static let listTextSizeRange = 10...16
    static let dictionaryLimitChoices = [1, 8]
    static let defaultDictionarySize: UInt64 = 1 << 30

    var defaultFormat: GyoshukuKit.ArchiveFormat = .zip
    var compressionThreads = 0
    var powerPolicy: PowerPolicy = .reduceInLowPowerMode
    var dictionaryLimitGiB = 1
    var prefersSpeed = false
    var zipMethod: ZipMethod = .deflate
    var zipLevel = 6
    var zipLZMALevel = 6
    var zipZstdLevel = 3
    var zipPPMdLevel = 6
    var zipSkipsCompressedTypes = true
    var tarGzipLevel = 6
    var tarBzip2Level = 9
    var tarXZLevel = 6
    var tarZstdLevel = 3
    var tarLzipLevel = 6
    var tarLZMALevel = 6
    var sevenZipMethod: SevenZipMethod = .lzma2
    // -1 は無圧縮。LZMA の 0 と区別して保存する。
    var sevenZipLevel = 6
    var sevenZipPPMdLevel = 6
    var sevenZipSolid = false
    var sevenZipFilter: SevenZipFilter = .none
    var lhaMethod: LhaMethod = .lh5
    var lhaLevel = 6
    var tarPreservesOwnerIDs = false
    var additionPosition: AdditionPosition = .end
    var tarCarriedOwnerIDs: CarriedOwnerIDPolicy = .keep
    var extractionDestination: ExtractionDestination = .sameFolder
    var folderPolicy: FolderPolicy = .whenMultipleTopLevelItems
    var trashesArchiveAfterExtraction = false
    var revealsExtractedItemsInFinder = false
    var keepsFoldersOnTop = false
    var showsHiddenFiles = false
    var showsWelcomeWindowAtLaunch = true
    var renamesOnClick = true
    var saveBehavior: SaveBehavior = .immediate
    var openingBehavior: OpeningBehavior = .system
    var folderOpening: FolderOpening = .enter
    var listIconSize: ListIconSize = .small
    var listTextSize = 13
    var excludesDSStore = true
    var excludesHiddenFiles = false

    var importOptions: ArchiveImportPlan.Options {
        .init(excludesDSStore: excludesDSStore, excludesHiddenFiles: excludesHiddenFiles)
    }

    func writerOptions(for format: GyoshukuKit.ArchiveFormat) -> WriterOptions {
        let placement: AdditionPlacement = additionPosition == .end ? .end : .beginning
        let owners: CarriedOwnerIDs = tarCarriedOwnerIDs == .keep ? .keep : .reset
        var options = WriterOptions(prefersSpeed: prefersSpeed, powerPolicy: powerPolicy.writerPolicy,
                                    additionPlacement: format == .zip ? .end : placement)
        if format.isTarFamily {
            options.preserveOwnerIDs = tarPreservesOwnerIDs
            options.carriedTarOwnerIDs = owners
        }
        CompressionCapability.apply(self, to: &options, for: format)
        if format == .zip { options.useCompressionHeuristic = zipSkipsCompressedTypes }
        if format == .sevenZip {
            options.sevenZipSolid = sevenZipSolid ? .on(blockSize: nil, filesPerBlock: nil) : .off
            options.sevenZipFilter = sevenZipFilter.writerMode
        }
        if compressionThreads != 0 { options.compressionThreads = compressionThreads }
        return options
    }
}

@MainActor final class ArchivePreferencesStore {
    #if DEBUG
    /// テストは、設定を読む前に差し替えて、プロセス全体の設定を一つの suite へ移せる。
    /// 差し替える前に `shared` を受け取った側は、元の保存先を使い続ける。
    static var shared = ArchivePreferencesStore(defaults: .standard) {
        didSet { replacementDefaults.withLock { $0 = SharedDefaults(value: shared.defaults) } }
    }
    // UserDefaults はどのスレッドからも使えるが、Sendable とは宣言されていない。
    nonisolated private struct SharedDefaults: @unchecked Sendable { let value: UserDefaults }
    nonisolated private static let replacementDefaults = Mutex<SharedDefaults?>(nil)
    /// MainActor の外から読む設定も、`shared` と同じ保存先から読む。
    nonisolated static var sharedDefaults: UserDefaults { replacementDefaults.withLock { $0 }?.value ?? .standard }
    #else
    static let shared = ArchivePreferencesStore(defaults: .standard)
    nonisolated static var sharedDefaults: UserDefaults { .standard }
    #endif
    static let didChange = Notification.Name("ArchivePreferencesDidChange")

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
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults) { self.defaults = defaults }

    nonisolated static func storedPowerPolicy(defaults: UserDefaults = ArchivePreferencesStore.sharedDefaults) -> ArchivePreferences.PowerPolicy {
        stored(.powerPolicy, in: defaults).powerPolicy
    }

    nonisolated static func storedDictionaryLimitGiB(defaults: UserDefaults = ArchivePreferencesStore.sharedDefaults) -> Int {
        stored(.dictionaryLimit, in: defaults).dictionaryLimitGiB
    }

    nonisolated static func effectiveDictionarySize(defaults: UserDefaults = ArchivePreferencesStore.sharedDefaults,
                                                     hardware: ArchiveHardware = .current) -> UInt64 {
        hardware.dictionarySize(for: storedDictionaryLimitGiB(defaults: defaults))
    }

    private nonisolated static func stored(_ field: ArchivePreferenceField, in defaults: UserDefaults) -> ArchivePreferences {
        var value = ArchivePreferences()
        field.load(defaults, &value)
        return value
    }

    var preferences: ArchivePreferences {
        get {
            var value = ArchivePreferences()
            for field in ArchivePreferenceField.all { field.load(defaults, &value) }
            return value
        }
        set {
            for field in ArchivePreferenceField.all { field.save(newValue, defaults) }
            // 全キーの保存後に同期通知し、次の書き込みが必ず新しい値を読むようにする。
            NotificationCenter.default.post(name: Self.didChange, object: self)
        }
    }
}

/// 設定の一項目と、保存するキー・値の対応。読み取りと保存の規則を、項目ごとに一度だけ書く。
/// 使えない保存値は既定値として読む。既定値は ArchivePreferences の初期値だけに置く。
nonisolated private struct ArchivePreferenceField: Sendable {
    typealias Key = ArchivePreferencesStore.Key
    typealias Path<Value> = WritableKeyPath<ArchivePreferences, Value> & Sendable

    let load: @Sendable (UserDefaults, inout ArchivePreferences) -> Void
    let save: @Sendable (ArchivePreferences, UserDefaults) -> Void

    static let powerPolicy = choice(Key.powerPolicy, \.powerPolicy)
    static let dictionaryLimit = integer(Key.dictionaryLimit, \.dictionaryLimitGiB) { value, _ in
        ArchivePreferences.dictionaryLimitChoices.contains(value)
    }

    /// 使えるレベルは方式で変わるため、方式をレベルより先に読む。
    static let all = choices + CompressionCapability.LevelField.all.map(level)

    private static let choices: [Self] = [
        text(Key.defaultFormat, \.defaultFormat, encode: { ArchiveCreationPlan.filenameExtension(for: $0) }, decode: { name in
            ArchivePreferences.formats.first { ArchiveCreationPlan.filenameExtension(for: $0) == name }
        }),
        integer(Key.compressionThreads, \.compressionThreads) { value, _ in
            value == 0 || ArchivePreferences.compressionThreadRange.contains(value)
        },
        powerPolicy,
        dictionaryLimit,
        flag(Key.prefersSpeed, \.prefersSpeed),
        choice(Key.zipMethod, \.zipMethod),
        choice(Key.sevenZipMethod, \.sevenZipMethod),
        choice(Key.lhaMethod, \.lhaMethod),
        flag(Key.sevenZipSolid, \.sevenZipSolid),
        choice(Key.sevenZipFilter, \.sevenZipFilter),
        flag(Key.zipSkipsCompressedTypes, \.zipSkipsCompressedTypes),
        flag(Key.tarPreservesOwnerIDs, \.tarPreservesOwnerIDs),
        choice(Key.additionPosition, \.additionPosition),
        choice(Key.tarCarriedOwnerIDs, \.tarCarriedOwnerIDs),
        choice(Key.extractionDestination, \.extractionDestination),
        choice(Key.folderPolicy, \.folderPolicy),
        flag(Key.trashesArchiveAfterExtraction, \.trashesArchiveAfterExtraction),
        flag(Key.revealsExtractedItemsInFinder, \.revealsExtractedItemsInFinder),
        flag(Key.keepsFoldersOnTop, \.keepsFoldersOnTop),
        flag(Key.showsHiddenFiles, \.showsHiddenFiles),
        flag(Key.showsWelcomeWindowAtLaunch, \.showsWelcomeWindowAtLaunch),
        flag(Key.renamesOnClick, \.renamesOnClick),
        choice(Key.saveBehavior, \.saveBehavior),
        choice(Key.openingBehavior, \.openingBehavior),
        choice(Key.folderOpening, \.folderOpening),
        choice(Key.listIconSize, \.listIconSize),
        integer(Key.listTextSize, \.listTextSize) { value, _ in ArchivePreferences.listTextSizeRange.contains(value) },
        flag(Key.excludesDSStore, \.excludesDSStore),
        flag(Key.excludesHiddenFiles, \.excludesHiddenFiles)
    ]

    private static func text<Value: Sendable>(_ key: String, _ path: Path<Value>, encode: @escaping @Sendable (Value) -> String,
                                              decode: @escaping @Sendable (String) -> Value?) -> Self {
        .init(load: { defaults, preferences in
            if let value = defaults.string(forKey: key).flatMap(decode) { preferences[keyPath: path] = value }
        }, save: { preferences, defaults in
            defaults.set(encode(preferences[keyPath: path]), forKey: key)
        })
    }

    private static func choice<Value: RawRepresentable & Sendable>(_ key: String, _ path: Path<Value>) -> Self where Value.RawValue == String {
        text(key, path, encode: { $0.rawValue }, decode: { Value(rawValue: $0) })
    }

    private static func flag(_ key: String, _ path: Path<Bool>) -> Self {
        .init(load: { defaults, preferences in
            guard let number = defaults.object(forKey: key) as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return }
            preferences[keyPath: path] = number.boolValue
        }, save: { preferences, defaults in
            defaults.set(preferences[keyPath: path], forKey: key)
        })
    }

    /// 真偽値と、整数で表せない数は読まない。`clampingTo` があれば、保存するときに範囲外の値を近い端へ寄せる。
    private static func integer(_ key: String, _ path: Path<Int>, clampingTo range: ClosedRange<Int>? = nil,
                                accepts: @escaping @Sendable (Int, ArchivePreferences) -> Bool) -> Self {
        let standard = ArchivePreferences()[keyPath: path]
        return .init(load: { defaults, preferences in
            guard let number = defaults.object(forKey: key) as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue == Double(number.intValue), accepts(number.intValue, preferences) else { return }
            preferences[keyPath: path] = number.intValue
        }, save: { preferences, defaults in
            let value = preferences[keyPath: path]
            let replacement = range.map { min($0.upperBound, max($0.lowerBound, value)) } ?? standard
            defaults.set(accepts(value, preferences) ? value : replacement, forKey: key)
        })
    }

    private static func level(_ field: CompressionCapability.LevelField) -> Self {
        integer(field.key, field.path, clampingTo: field.clampsOnSave ? field.levels : nil) { field.accepts($0, in: $1) }
    }
}
