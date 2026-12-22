import GyoshukuKit

/// 形式と圧縮方式の一組。選べるレベルと、WriterOptions・保存する設定への対応を一か所で決める。
/// 書き込みの設定・保存値の検査・保存パネル・設定画面は、どれもこの表を読む。
nonisolated struct CompressionCapability: Sendable {
    enum Method: String, Sendable {
        case deflate = "Deflate", bzip2 = "BZip2", lzma = "LZMA", xz = "XZ", lzma2 = "LZMA2"
        case zstd = "Zstandard", ppmd = "PPMd"
        case lh5, lh6, lh7

        /// 方式の選択を重ねる。形式にない方式は、その形式の先頭の方式として扱う。
        func applying(to options: WriterOptions, format: GyoshukuKit.ArchiveFormat) -> WriterOptions {
            var options = options
            let choices = CompressionCapability.choices(for: format)
            (choices.first { $0.method == self } ?? choices.first)?.selection?.apply(to: &options)
            return options
        }
    }

    enum Level: Int, CaseIterable, Sendable {
        case none = -1, zero = 0, fast = 1, two, three, four, five, normal, seven, high, maximum
        case ten, eleven, twelve, thirteen, fourteen, fifteen, sixteen, seventeen, eighteen, nineteen

        /// レベルの選択を重ねる。無圧縮の指定にレベルを重ねると、その形式の先頭の方式に戻す。
        func applying(to options: WriterOptions, format: GyoshukuKit.ArchiveFormat) -> WriterOptions {
            var options = options
            let choices = CompressionCapability.choices(for: format)
            if let uncompressed = Selection.uncompressed(for: format) {
                if self == .none {
                    uncompressed.apply(to: &options)
                    return options
                }
                if uncompressed.isSelected(in: options) { choices[0].selection?.apply(to: &options) }
            }
            choices.first { $0.selection?.isSelected(in: options) ?? true }?.codec.set(rawValue, in: &options)
            return options
        }
    }

    /// 保存する設定と WriterOptions での、方式の指定。
    enum Selection: Sendable {
        case zip(ArchivePreferences.ZipMethod, CompressionMethod)
        case sevenZip(ArchivePreferences.SevenZipMethod, SevenZipCompressionMethod)
        case lha(ArchivePreferences.LhaMethod, LHACompressionMethod)

        /// 方式を選べない形式には、無圧縮の指定もない。
        static func uncompressed(for format: GyoshukuKit.ArchiveFormat) -> Self? {
            switch format {
            case .zip: .zip(.stored, .stored)
            case .sevenZip: .sevenZip(.copy, .copy)
            case .lha: .lha(.stored, .stored)
            default: nil
            }
        }

        func isSelected(in preferences: ArchivePreferences) -> Bool {
            switch self {
            case .zip(let method, _): preferences.zipMethod == method
            case .sevenZip(let method, _): preferences.sevenZipMethod == method
            case .lha(let method, _): preferences.lhaMethod == method
            }
        }

        func isSelected(in options: WriterOptions) -> Bool {
            switch self {
            case .zip(_, let method): options.compressionMethod == method
            case .sevenZip(_, let method): options.sevenZipMethod == method
            case .lha(_, let method): options.lhaMethod == method
            }
        }

        func apply(to preferences: inout ArchivePreferences) {
            switch self {
            case .zip(let method, _): preferences.zipMethod = method
            case .sevenZip(let method, _): preferences.sevenZipMethod = method
            case .lha(let method, _): preferences.lhaMethod = method
            }
        }

        func apply(to options: inout WriterOptions) {
            switch self {
            case .zip(_, let method): options.compressionMethod = method
            case .sevenZip(_, let method): options.sevenZipMethod = method
            case .lha(_, let method): options.lhaMethod = method
            }
        }
    }

    /// レベルの意味を決める encoder。
    enum Codec: Sendable {
        case deflate, bzip2, lzma, lzma2, zstd, ppmd, lha

        var levels: ClosedRange<Int> {
            switch self {
            case .deflate, .bzip2, .ppmd, .lha: 1...9
            case .lzma, .lzma2: 0...9
            case .zstd: 1...19
            }
        }

        /// 専用の項目にレベルを保存する方式。選び直すと保存したレベルから始め、範囲外の値は既定値へ戻す。
        /// ほかの方式は直前のレベルを引き継ぎ、範囲外の値は近い端へ寄せる。
        var keepsOwnLevel: Bool { self == .zstd || self == .ppmd }

        func clamped(_ level: Int) -> Int { min(levels.upperBound, max(levels.lowerBound, level)) }

        func set(_ level: Int, in options: inout WriterOptions) {
            switch self {
            case .deflate: options.deflateLevel = level
            case .bzip2: options.bzip2Level = level
            case .lzma: options.lzmaLevel = clamped(level)
            // LZMA2 と XZ のレベル 6 は値を渡さず、Apple の経路を使う。
            case .lzma2: options.lzmaLevel = clamped(level) == 6 ? nil : clamped(level)
            case .zstd: options.zstdLevel = level
            case .ppmd: options.ppmdLevel = level
            case .lha: options.lhaLevel = level
            }
        }
    }

    /// レベルを保存する項目。ZIP の Deflate と BZip2 のように、複数の方式が一つの項目を共有することがある。
    struct LevelField: Sendable {
        let key: String
        let path: WritableKeyPath<ArchivePreferences, Int> & Sendable
        /// 項目を共有する方式の範囲を合わせたもの。
        let levels: ClosedRange<Int>
        /// 保存するときに範囲外の値を近い端へ寄せる。ほかの項目は既定値へ戻す。
        var clampsOnSave = false
        /// 無圧縮を -1 として保存する。
        var marksUncompressed = false

        typealias Key = ArchivePreferencesStore.Key
        static let zip = Self(key: Key.zipLevel, path: \.zipLevel, levels: Codec.deflate.levels, clampsOnSave: true)
        static let zipLZMA = Self(key: Key.zipLZMALevel, path: \.zipLZMALevel, levels: Codec.lzma.levels)
        static let zipZstd = Self(key: Key.zipZstdLevel, path: \.zipZstdLevel, levels: Codec.zstd.levels)
        static let zipPPMd = Self(key: Key.zipPPMdLevel, path: \.zipPPMdLevel, levels: Codec.ppmd.levels)
        static let tarGzip = Self(key: Key.tarGzipLevel, path: \.tarGzipLevel, levels: Codec.deflate.levels, clampsOnSave: true)
        static let tarBzip2 = Self(key: Key.tarBzip2Level, path: \.tarBzip2Level, levels: Codec.bzip2.levels, clampsOnSave: true)
        static let tarXZ = Self(key: Key.tarXZLevel, path: \.tarXZLevel, levels: Codec.lzma2.levels)
        static let tarZstd = Self(key: Key.tarZstdLevel, path: \.tarZstdLevel, levels: Codec.zstd.levels)
        static let tarLzip = Self(key: Key.tarLzipLevel, path: \.tarLzipLevel, levels: Codec.lzma.levels)
        static let tarLZMA = Self(key: Key.tarLZMALevel, path: \.tarLZMALevel, levels: Codec.lzma.levels)
        static let sevenZip = Self(key: Key.sevenZipLevel, path: \.sevenZipLevel, levels: Codec.lzma2.levels, marksUncompressed: true)
        static let sevenZipPPMd = Self(key: Key.sevenZipPPMdLevel, path: \.sevenZipPPMdLevel, levels: Codec.ppmd.levels)
        static let lha = Self(key: Key.lhaLevel, path: \.lhaLevel, levels: Codec.lha.levels, marksUncompressed: true)
        static let all = [zip, zipLZMA, zipZstd, zipPPMd, tarGzip, tarBzip2, tarXZ, tarZstd, tarLzip, tarLZMA, sevenZip, sevenZipPPMd, lha]

        /// 既定値は ArchivePreferences の初期値だけに置く。
        var standard: Int { ArchivePreferences()[keyPath: path] }

        func accepts(_ level: Int, in preferences: ArchivePreferences) -> Bool {
            if marksUncompressed && level == Level.none.rawValue { return true }
            // 7z の Deflate と BZip2 は 0 を使えない。この項目を使わない方式を選んでいる間は、範囲の全体を認める。
            let selected = CompressionCapability.all.first { $0.field.key == key && $0.selection?.isSelected(in: preferences) == true }
            return (selected?.codec.levels ?? levels).contains(level)
        }

        func savable(_ level: Int, in preferences: ArchivePreferences) -> Int {
            if accepts(level, in: preferences) { return level }
            return clampsOnSave ? min(levels.upperBound, max(levels.lowerBound, level)) : standard
        }
    }

    let format: GyoshukuKit.ArchiveFormat
    /// 方式を選べない形式では nil。
    let method: Method?
    let selection: Selection?
    let codec: Codec
    let field: LevelField
    /// 選んでいない方式でも、保存したレベルを WriterOptions へ入れる。
    let alwaysSetsLevel: Bool

    private init(_ format: GyoshukuKit.ArchiveFormat, _ method: Method?, _ selection: Selection?, _ codec: Codec, _ field: LevelField,
                 alwaysSetsLevel: Bool = false) {
        self.format = format
        self.method = method
        self.selection = selection
        self.codec = codec
        self.field = field
        self.alwaysSetsLevel = alwaysSetsLevel
    }

    /// レベルを選べる組を、画面に並べる順で持つ。tar.lz4 などレベルのない形式は載せない。
    static let all: [Self] = [
        .init(.zip, .deflate, .zip(.deflate, .deflate), .deflate, .zip, alwaysSetsLevel: true),
        .init(.zip, .bzip2, .zip(.bzip2, .bzip2), .bzip2, .zip),
        .init(.zip, .lzma, .zip(.lzma, .lzma), .lzma, .zipLZMA),
        .init(.zip, .xz, .zip(.xz, .xz), .lzma2, .zipLZMA),
        .init(.zip, .zstd, .zip(.zstd, .zstd), .zstd, .zipZstd, alwaysSetsLevel: true),
        .init(.zip, .ppmd, .zip(.ppmd, .ppmd), .ppmd, .zipPPMd, alwaysSetsLevel: true),
        .init(.sevenZip, .lzma2, .sevenZip(.lzma2, .lzma2), .lzma2, .sevenZip),
        .init(.sevenZip, .lzma, .sevenZip(.lzma, .lzma), .lzma, .sevenZip),
        .init(.sevenZip, .deflate, .sevenZip(.deflate, .deflate), .deflate, .sevenZip),
        .init(.sevenZip, .bzip2, .sevenZip(.bzip2, .bzip2), .bzip2, .sevenZip),
        .init(.sevenZip, .ppmd, .sevenZip(.ppmd, .ppmd), .ppmd, .sevenZipPPMd, alwaysSetsLevel: true),
        .init(.lha, .lh5, .lha(.lh5, .lh5), .lha, .lha, alwaysSetsLevel: true),
        .init(.lha, .lh6, .lha(.lh6, .lh6), .lha, .lha, alwaysSetsLevel: true),
        .init(.lha, .lh7, .lha(.lh7, .lh7), .lha, .lha, alwaysSetsLevel: true),
        .init(.tarGzip, nil, nil, .deflate, .tarGzip),
        .init(.tarBzip2, nil, nil, .bzip2, .tarBzip2),
        .init(.tarXZ, nil, nil, .lzma2, .tarXZ),
        .init(.tarZstd, nil, nil, .zstd, .tarZstd),
        .init(.tarLzip, nil, nil, .lzma, .tarLzip),
        .init(.tarLZMA, nil, nil, .lzma, .tarLZMA)
    ]

    /// 一つの形式で選べる組。レベルを選べない形式では空。
    static func choices(for format: GyoshukuKit.ArchiveFormat) -> [Self] { all.filter { $0.format == format } }
    static func methods(for format: GyoshukuKit.ArchiveFormat) -> [Method] { choices(for: format).compactMap(\.method) }

    /// 設定画面の ZIP の方式。無圧縮は、レベルではなく方式の一つとして既定の方式の次に置く。
    static let zipMethods: [ArchivePreferences.ZipMethod] = {
        var methods: [ArchivePreferences.ZipMethod] = CompressionCapability.choices(for: .zip).compactMap { choice in
            guard case .zip(let method, _)? = choice.selection else { return nil }
            return method
        }
        methods.insert(.stored, at: 1)
        return methods
    }()

    /// 方式を選べない形式では `method` を見ない。
    static func find(_ format: GyoshukuKit.ArchiveFormat, _ method: Method) -> Self? {
        all.first { $0.format == format && ($0.method == nil || $0.method == method) }
    }

    /// 設定で選んでいる組とレベル。無圧縮だけを保存した設定では、レベルを選び直したときに使う先頭の組を返す。
    /// レベルを選べない形式の組は nil。
    static func saved(for format: GyoshukuKit.ArchiveFormat, in preferences: ArchivePreferences) -> (capability: Self?, level: Level) {
        let choices = Self.choices(for: format)
        guard let first = choices.first else { return (nil, .normal) }
        let capability = choices.first { $0.selection?.isSelected(in: preferences) == true } ?? first
        let uncompressed = Selection.uncompressed(for: format)?.isSelected(in: preferences) == true
            || first.field.marksUncompressed && preferences[keyPath: first.field.path] == Level.none.rawValue
        return (capability, uncompressed ? .none : Level(rawValue: capability.savedLevel(in: preferences))!)
    }

    /// 設定の方式とレベルを WriterOptions へ入れる。
    static func apply(_ preferences: ArchivePreferences, to options: inout WriterOptions, for format: GyoshukuKit.ArchiveFormat) {
        let saved = Self.saved(for: format, in: preferences)
        (saved.level == .none ? Selection.uncompressed(for: format) : saved.capability?.selection)?.apply(to: &options)
        for choice in choices(for: format)
        where choice.alwaysSetsLevel || saved.level != .none && choice.method == saved.capability?.method {
            choice.codec.set(choice.savedLevel(in: preferences), in: &options)
        }
    }

    /// 7z・LHA・方式を選べない形式での選択を、設定へ書き戻す。ZIP の設定は方式とレベルを別々に保存する。
    func save(_ level: Level, to preferences: inout ArchivePreferences) {
        selection?.apply(to: &preferences)
        let shared = Self.choices(for: format)[0].field
        guard level != .none else {
            preferences[keyPath: shared.path] = level.rawValue
            return
        }
        preferences[keyPath: field.path] = level.rawValue
        // PPMd のレベルは別の項目に入るため、共通の項目に残る無圧縮の印を外す。
        if preferences[keyPath: shared.path] == Level.none.rawValue { preferences[keyPath: shared.path] = shared.standard }
    }

    /// macOS のアーカイブユーティリティや unzip では開けない ZIP になる方式。
    var limitsZIPReaders: Bool { format == .zip && method != .deflate }
    var startsAtZero: Bool { codec.levels.lowerBound == 0 }
    var usesZstd: Bool { codec == .zstd }

    /// 選べるレベル。Zstandard は無圧縮を選択肢に入れない。
    var levels: [Level] {
        let numeric = codec.levels.map { Level(rawValue: $0)! }
        return selection != nil && !usesZstd ? [.none] + numeric : numeric
    }

    /// 方式を選び直したとき、直前のレベルを使えなければここへ戻す。
    var standardLevel: Level { Level(rawValue: field.standard)! }

    /// この方式で使えるレベルに直す。
    func normalized(_ level: Int) -> Int {
        codec.levels.contains(level) ? level : codec.keepsOwnLevel ? field.standard : codec.clamped(level)
    }

    func savedLevel(in preferences: ArchivePreferences) -> Int { normalized(preferences[keyPath: field.path]) }
}
