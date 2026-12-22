import GyoshukuKit

/// 形式と圧縮方式の一組で決まる、選べるレベルと、レベルを保存する設定の項目。
/// 保存値の検査・保存パネル・設定画面は、どれもこの表を読む。
nonisolated struct CompressionCapability: Sendable {
    enum Method: String, Sendable {
        case deflate = "Deflate", bzip2 = "BZip2", lzma = "LZMA", xz = "XZ", lzma2 = "LZMA2"
        case zstd = "Zstandard", ppmd = "PPMd"
        case lh5, lh6, lh7
    }

    enum Level: Int, CaseIterable, Sendable {
        case none = -1, zero = 0, fast = 1, two, three, four, five, normal, seven, high, maximum
        case ten, eleven, twelve, thirteen, fourteen, fifteen, sixteen, seventeen, eighteen, nineteen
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

        func accepts(_ level: Int) -> Bool { levels.contains(level) || marksUncompressed && level == Level.none.rawValue }
    }

    let format: GyoshukuKit.ArchiveFormat
    /// 方式を選べない形式では nil。
    let method: Method?
    let codec: Codec
    let field: LevelField

    private init(_ format: GyoshukuKit.ArchiveFormat, _ method: Method?, _ codec: Codec, _ field: LevelField) {
        self.format = format
        self.method = method
        self.codec = codec
        self.field = field
    }

    /// レベルを選べる組だけを並べる。tar.lz4 などの固定の形式は載せない。
    static let all: [Self] = [
        .init(.zip, .deflate, .deflate, .zip),
        .init(.zip, .bzip2, .bzip2, .zip),
        .init(.zip, .lzma, .lzma, .zipLZMA),
        .init(.zip, .xz, .lzma2, .zipLZMA),
        .init(.zip, .zstd, .zstd, .zipZstd),
        .init(.zip, .ppmd, .ppmd, .zipPPMd),
        .init(.sevenZip, .lzma2, .lzma2, .sevenZip),
        .init(.sevenZip, .lzma, .lzma, .sevenZip),
        .init(.sevenZip, .deflate, .deflate, .sevenZip),
        .init(.sevenZip, .bzip2, .bzip2, .sevenZip),
        .init(.sevenZip, .ppmd, .ppmd, .sevenZipPPMd),
        .init(.lha, .lh5, .lha, .lha),
        .init(.lha, .lh6, .lha, .lha),
        .init(.lha, .lh7, .lha, .lha),
        .init(.tarGzip, nil, .deflate, .tarGzip),
        .init(.tarBzip2, nil, .bzip2, .tarBzip2),
        .init(.tarXZ, nil, .lzma2, .tarXZ),
        .init(.tarZstd, nil, .zstd, .tarZstd),
        .init(.tarLzip, nil, .lzma, .tarLzip),
        .init(.tarLZMA, nil, .lzma, .tarLZMA)
    ]

    /// レベルを選べない形式では nil。方式を選べない形式では `method` を見ない。
    static func find(_ format: GyoshukuKit.ArchiveFormat, _ method: Method) -> Self? {
        all.first { $0.format == format && ($0.method == nil || $0.method == method) }
    }

    var startsAtZero: Bool { codec.levels.lowerBound == 0 }
    var usesZstd: Bool { codec == .zstd }

    /// 選べるレベル。Zstandard は無圧縮を選択肢に入れない。
    var levels: [Level] {
        let numeric = codec.levels.map { Level(rawValue: $0)! }
        return method != nil && !usesZstd ? [.none] + numeric : numeric
    }

    /// 方式を選び直したとき、直前のレベルを使えなければここへ戻す。
    var standardLevel: Level { Level(rawValue: field.standard)! }
}
