import Foundation
import GyoshukuKit
import UniformTypeIdentifiers

/// 保存形式と圧縮設定を管理する。保存名と拡張子の表示は標準パネルに任せる。
final class ArchiveSavePanelController {
    typealias Method = CompressionCapability.Method
    typealias Level = CompressionCapability.Level

    static let formats = ArchivePreferences.formats
    static let panelContentTypes: [UTType] = formats.map { contentType(for: $0) }
        + ArchiveCreationPlan.singleStreamFormats.map { contentType(for: $0) }
        + ["public.lha-archive", "org.gnu.gnu-zip-tar-archive", "com.shunnag.KaitoFinder.save-tbz", "org.tukaani.tar-xz-archive",
           "com.shunnag.KaitoFinder.save-taz"].compactMap { UTType($0) }
    private let store: ArchivePreferencesStore
    let offersSingleStream: Bool
    private(set) var format: GyoshukuKit.ArchiveFormat
    private(set) var singleStreamFormat: SingleStreamFormat?
    private(set) var method: Method = .deflate
    private(set) var level: Level = .normal
    var sevenZipSolid: Bool
    var sevenZipFilter: ArchivePreferences.SevenZipFilter
    private var choices: [String: (Method, Level)] = [:]
    private var methodLevels: [String: Level] = [:]

    init(store: ArchivePreferencesStore = .shared, sources: [URL] = [], allowsSingleStream: Bool = true) {
        self.store = store
        offersSingleStream = allowsSingleStream && ArchiveCreationPlan.canCompressSingleFile(sources)
        let preferences = store.preferences
        format = preferences.defaultFormat
        sevenZipSolid = preferences.sevenZipSolid
        sevenZipFilter = preferences.sevenZipFilter
        resetChoice()
    }

    convenience init(defaults: UserDefaults) { self.init(store: ArchivePreferencesStore(defaults: defaults)) }

    var selectedIndex: Int {
        if let singleStreamFormat { return Self.formats.count + 2 + ArchiveCreationPlan.singleStreamFormats.firstIndex(of: singleStreamFormat)! }
        return Self.formats.firstIndex(of: format)!
    }
    var filenameExtension: String {
        singleStreamFormat.map { ArchiveCreationPlan.filenameExtension(for: $0) } ?? ArchiveCreationPlan.filenameExtension(for: format)
    }
    var acceptedExtensions: [String] {
        singleStreamFormat == nil ? ArchiveCreationPlan.acceptedExtensions(for: format) : [filenameExtension.lowercased()]
    }
    var allowedContentTypes: [UTType] {
        [singleStreamFormat.map { Self.contentType(for: $0) } ?? Self.contentType(for: format)]
    }
    var explicitFilenameContentType: UTType { singleStreamFormat == nil ? Self.explicitFilenameContentType(for: format) : allowedContentTypes[0] }
    var methods: [Method] { singleStreamFormat == nil ? CompressionCapability.methods(for: format) : [] }
    var selectedMethodIndex: Int { methods.firstIndex(of: method) ?? 0 }
    var showsZipCompatibilityNote: Bool { capability?.limitsZIPReaders == true && level != .none }
    private var capability: CompressionCapability? { .find(format, method) }
    var isLevelEnabled: Bool { capability != nil }
    var startsAtZero: Bool { capability?.startsAtZero == true }
    var usesZstd: Bool { capability?.usesZstd == true }
    var showsSevenZipOptions: Bool { singleStreamFormat == nil && format == .sevenZip }
    var levels: [Level] { capability?.levels ?? [.normal] }
    var selectedLevelIndex: Int { levels.firstIndex(of: level) ?? 0 }
    var writerOptions: WriterOptions {
        ArchiveCreationController.writerOptions(preferences: store.preferences, format: format, level: level, method: method,
                                                sevenZipSolid: sevenZipSolid, sevenZipFilter: sevenZipFilter, singleStreamFormat: singleStreamFormat)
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
        if let capability {
            level = capability.startingLevel(remembered: methodLevels[methodChoiceKey], previous: level, in: store.preferences)
        }
        rememberChoice()
    }

    private var methodChoiceKey: String { filenameExtension + ":" + method.rawValue }

    private func rememberChoice() {
        choices[filenameExtension] = (method, level)
        methodLevels[methodChoiceKey] = level
    }

    private func resetChoice() {
        if let choice = choices[filenameExtension] { (method, level) = choice; return }
        let saved = CompressionCapability.saved(for: format, in: store.preferences)
        // 方式を選べない形式では、ほかの形式で選んだ方式を残す。
        if let method = saved.capability?.method { self.method = method }
        level = saved.level
    }

    /// 書き込み形式ごとの、保存パネルでの見せ方。拡張子は `ArchiveCreationPlan` が決める。
    private struct Presentation {
        let title: String
        let contentType: String
        /// tar を包む圧縮の、単独のファイルとしての形式。tar を圧縮しない形式では nil。
        var stream: SingleStreamFormat?
    }

    private static func presentation(of format: GyoshukuKit.ArchiveFormat, bundle: Bundle = .main) -> Presentation {
        switch format {
        case .zip: .init(title: String(localized: "ZIP", bundle: bundle), contentType: "public.zip-archive")
        case .tar: .init(title: String(localized: "tar", bundle: bundle), contentType: "public.tar-archive")
        case .tarGzip: .init(title: String(localized: "tar.gz", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-gzip", stream: .gzip)
        case .tarBzip2: .init(title: String(localized: "tar.bz2", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-bzip2", stream: .bzip2)
        case .tarXZ: .init(title: String(localized: "tar.xz", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-xz", stream: .xz)
        case .tarZstd: .init(title: String(localized: "tar.zst", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-zstd", stream: .zstd)
        case .tarLzip: .init(title: String(localized: "tar.lz", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-lzip", stream: .lzip)
        case .tarLZMA: .init(title: String(localized: "tar.lzma", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-lzma", stream: .lzma)
        case .tarLZ4: .init(title: String(localized: "tar.lz4", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-lz4", stream: .lz4)
        case .tarBrotli: .init(title: String(localized: "tar.br", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-brotli", stream: .brotli)
        case .tarLZFSE: .init(title: String(localized: "tar.lzfse", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-lzfse", stream: .lzfse)
        case .tarCompress: .init(title: String(localized: "tar.Z", bundle: bundle), contentType: "com.shunnag.KaitoFinder.save-tar-compress", stream: .compress)
        case .appleArchive: .init(title: String(localized: "Apple Archive", bundle: bundle), contentType: "com.apple.archive")
        case .sevenZip: .init(title: String(localized: "7z", bundle: bundle), contentType: "org.7-zip.7-zip-archive")
        case .lha: .init(title: String(localized: "LHA", bundle: bundle), contentType: "com.shunnag.KaitoFinder.lzh-archive")
        }
    }

    static func title(for format: GyoshukuKit.ArchiveFormat, bundle: Bundle = .main) -> String {
        presentation(of: format, bundle: bundle).title
    }

    static func contentType(for format: GyoshukuKit.ArchiveFormat) -> UTType {
        contentType(presentation(of: format).contentType, filenameExtension: ArchiveCreationPlan.filenameExtension(for: format))
    }

    static func contentType(for format: SingleStreamFormat) -> UTType {
        let identifier = switch format {
        case .gzip: "org.gnu.gnu-zip-archive"
        case .bzip2: "public.bzip2-archive"
        case .xz: "org.tukaani.xz-archive"
        case .zstd: "org.zstandard.zstd-archive"
        case .lzma: "org.tukaani.lzma-archive"
        case .lzip: "com.shunnag.KaitoFinder.lzip-archive"
        case .lz4: "com.shunnag.KaitoFinder.lz4-archive"
        case .brotli: "com.shunnag.KaitoFinder.brotli-archive"
        case .lzfse: "com.shunnag.KaitoFinder.lzfse-archive"
        case .compress: "public.z-archive"
        }
        return contentType(identifier, filenameExtension: ArchiveCreationPlan.filenameExtension(for: format))
    }

    private static func contentType(_ identifier: String, filenameExtension: String) -> UTType {
        UTType(identifier) ?? UTType(filenameExtension: filenameExtension) ?? .data
    }

    /// 拡張子まで含む名前をパネルへ設定し直すときの型。圧縮した tar では、最後の拡張子（.gz など）の型にする。
    static func explicitFilenameContentType(for format: GyoshukuKit.ArchiveFormat) -> UTType {
        presentation(of: format).stream.map { contentType(for: $0) } ?? contentType(for: format)
    }

    static func filenameStem(_ filename: String, format: GyoshukuKit.ArchiveFormat) -> String {
        stem(filename, extensions: ArchiveCreationPlan.acceptedExtensions(for: format))
    }

    private static func stem(_ filename: String, extensions: [String]) -> String {
        let suffix = extensions.sorted { $0.count > $1.count }
            .first { filename.count > $0.count + 1 && filename.lowercased().hasSuffix("." + $0.lowercased()) }
        return suffix.map { String(filename.dropLast($0.count + 1)) } ?? filename
    }

    func filenameStem(_ filename: String) -> String { Self.stem(filename, extensions: acceptedExtensions) }

    static func filenameByChangingFormat(_ filename: String, to format: GyoshukuKit.ArchiveFormat) -> String {
        guard !filename.isEmpty else { return filename }
        return stem(filename, extensions: formats.flatMap { ArchiveCreationPlan.acceptedExtensions(for: $0) })
            + "." + ArchiveCreationPlan.filenameExtension(for: format)
    }

    func filenameByChangingFormat(_ filename: String, previousExtension: String) -> String {
        guard !filename.isEmpty else { return filename }
        // 直前の出力拡張子を優先し、一致しなければ既知のアーカイブ拡張子を外す。
        let previousFormat = Self.formats.first { ArchiveCreationPlan.filenameExtension(for: $0).lowercased() == previousExtension.lowercased() }
        let suffixes = previousFormat.map { ArchiveCreationPlan.acceptedExtensions(for: $0) } ?? [previousExtension]
        var name = Self.stem(filename, extensions: suffixes)
        if name == filename {
            name = Self.stem(filename, extensions: Self.formats.flatMap { ArchiveCreationPlan.acceptedExtensions(for: $0) })
        }
        return name + "." + filenameExtension
    }

    func selectFormat(at index: Int, persistsDefault: Bool = true) {
        if Self.formats.indices.contains(index) {
            rememberChoice()
            singleStreamFormat = nil
            format = Self.formats[index]
            resetChoice()
            if persistsDefault { store.preferences.defaultFormat = format }
        } else if offersSingleStream {
            let streamIndex = index - Self.formats.count - 2
            guard ArchiveCreationPlan.singleStreamFormats.indices.contains(streamIndex) else { return }
            rememberChoice()
            singleStreamFormat = ArchiveCreationPlan.singleStreamFormats[streamIndex]
            format = ArchiveCreationPlan.archiveFormat(for: singleStreamFormat!)
            resetChoice()
        }
    }
}

nonisolated extension CompressionCapability {
    /// 方式を選び直したときに始めるレベル。その方式で選んだレベルが残っていればそれを使い、なければ専用の項目を持つ方式は
    /// 保存したレベル、ほかの方式は直前のレベルから始める。使えないレベルは既定値に直す。
    func startingLevel(remembered: Level?, previous: Level, in preferences: ArchivePreferences) -> Level {
        let level = remembered ?? (codec.keepsOwnLevel ? Level(rawValue: savedLevel(in: preferences))! : previous)
        return levels.contains(level) ? level : standardLevel
    }
}

nonisolated extension CompressionCapability.Level {
    func title(bundle: Bundle = .main, startsAtZero: Bool = false, zstd: Bool = false) -> String {
        switch self {
        case .none: return String(localized: "圧縮しない", bundle: bundle)
        case .zero: return String(localized: "0（最速）", bundle: bundle)
        case .fast where !startsAtZero: return String(localized: "1（最速）", bundle: bundle)
        case .three where zstd: return String(localized: "3（デフォルト）", bundle: bundle)
        case .nineteen where zstd: return String(localized: "19（最高）", bundle: bundle)
        case .normal where !zstd: return String(localized: "6（デフォルト）", bundle: bundle)
        case .maximum where !zstd: return String(localized: "9（最高）", bundle: bundle)
        default: return String(rawValue)
        }
    }
}

nonisolated extension CompressionCapability.Method {
    func title(bundle: Bundle = .main) -> String {
        switch self {
        case .zstd: String(localized: "Zstandard", bundle: bundle)
        case .ppmd: String(localized: "PPMd", bundle: bundle)
        default: rawValue
        }
    }
}
