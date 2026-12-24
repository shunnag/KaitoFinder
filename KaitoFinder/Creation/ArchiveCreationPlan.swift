import Darwin
import Foundation
import GyoshukuKit
import KaitoKit

/// 新規作成と形式変換は、追加元を常に書庫 root に置く一回限りの操作。
nonisolated struct ArchiveCreationPlan: Sendable {
    struct Existing: Sendable {
        let url: URL
        let password: String?
        let entries: [ArchiveEntry]
        var identity: ArchiveSetIdentity? = nil
        var volumeLayout: ArchiveVolumeLayout? = nil
        var encryption: ArchiveEncryptionSettings? = nil
        var pending: ArchiveSaveReplayPlan? = nil
        var publication: ArchiveSavePublication? = nil
        var quarantine: Data? = nil
    }

    let sources: [URL]
    let destination: URL
    let format: GyoshukuKit.ArchiveFormat
    let singleStreamFormat: SingleStreamFormat?
    let options: WriterOptions
    let existing: Existing?
    let importOptions: ArchiveImportPlan.Options
    var splitSchedule: VolumePlan.Schedule? = nil
    var allowHazardousVolume = false

    init(sources: [URL], destination: URL, format: GyoshukuKit.ArchiveFormat,
         options: WriterOptions = WriterOptions(), existing: Existing? = nil,
         importOptions: ArchiveImportPlan.Options = .init(), singleStreamFormat: SingleStreamFormat? = nil) {
        self.sources = sources
        self.destination = destination
        self.format = format
        self.singleStreamFormat = singleStreamFormat
        self.options = options
        self.existing = existing
        self.importOptions = importOptions
    }

    /// lstat でリンクを辿らず、パッケージも単独 stream の候補から外す。
    static func canCompressSingleFile(_ sources: [URL]) -> Bool {
        guard sources.count == 1, let source = sources.first, source.isFileURL else { return false }
        var info = stat()
        guard lstat(source.path, &info) == 0, info.isRegularFile,
              let values = try? source.resourceValues(forKeys: [.isPackageKey]), values.isPackage != true else { return false }
        return true
    }

    static let singleStreamFormats: [SingleStreamFormat] = [.gzip, .bzip2, .xz, .zstd, .lzip, .lzma, .lz4, .brotli, .lzfse, .compress]

    static func filenameExtension(for format: SingleStreamFormat) -> String {
        switch format {
        case .gzip: "gz"
        case .bzip2: "bz2"
        case .xz: "xz"
        case .zstd: "zst"
        case .lzip: "lz"
        case .lzma: "lzma"
        case .lz4: "lz4"
        case .brotli: "br"
        case .lzfse: "lzfse"
        case .compress: "Z"
        }
    }

    static func archiveFormat(for format: SingleStreamFormat) -> GyoshukuKit.ArchiveFormat {
        switch format {
        case .gzip: .tarGzip
        case .bzip2: .tarBzip2
        case .xz: .tarXZ
        case .zstd: .tarZstd
        case .lzip: .tarLzip
        case .lzma: .tarLZMA
        case .lz4: .tarLZ4
        case .brotli: .tarBrotli
        case .lzfse: .tarLZFSE
        case .compress: .tarCompress
        }
    }

    var filenameExtension: String {
        singleStreamFormat.map { Self.filenameExtension(for: $0) } ?? Self.filenameExtension(for: format)
    }

    var hasAcceptedExtension: Bool {
        if let singleStreamFormat {
            return destination.pathExtension.lowercased() == Self.filenameExtension(for: singleStreamFormat).lowercased()
        }
        return Self.hasAcceptedExtension(destination, for: format)
    }

    static func filenameExtension(for format: GyoshukuKit.ArchiveFormat) -> String { format.primaryExtension }

    static func acceptedExtensions(for format: GyoshukuKit.ArchiveFormat) -> [String] { format.acceptedExtensions }

    static func hasAcceptedExtension(_ url: URL, for format: GyoshukuKit.ArchiveFormat) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return format.acceptedExtensions.contains { name.hasSuffix("." + $0) }
    }

    static func defaultName(for sources: [URL], format: GyoshukuKit.ArchiveFormat) -> String {
        let name = sources.count == 1 ? sources[0].lastPathComponent : String(localized: "アーカイブ")
        return name + "." + filenameExtension(for: format)
    }

    static func conversionName(for archive: URL, format: GyoshukuKit.ArchiveFormat) -> String {
        archiveStem(for: archive) + "." + filenameExtension(for: format)
    }

    /// 作成できる形式の二重拡張子と、読み取りだけに対応する二重拡張子。すべて小文字で持つ。
    /// 単独の拡張子は `deletingPathExtension` に任せ、ドットで始まる名前だけのファイルを空の名前にしない。
    private static let wrappers = ArchivePreferences.formats.flatMap(\.acceptedExtensions).filter { $0.contains(".") } + [
        "tar.sz",
        "cpio.gz", "cpio.bz2", "cpio.xz", "cpio.zst", "cpio.lz4", "cpio.lzma", "cpio.lz", "cpio.br", "cpio.lzfse", "cpio.sz", "cpio.z"
    ]

    static func archiveStem(for archive: URL) -> String {
        let name = archive.lastPathComponent, lowercased = name.lowercased()
        // 二重拡張子も一つのアーカイブ拡張子として外し、形式変換と一括展開で共有する。
        let stem: String
        if let suffix = wrappers.first(where: { lowercased.hasSuffix("." + $0) }) {
            stem = String(name.dropLast(suffix.count + 1))
        } else { stem = archive.deletingPathExtension().lastPathComponent }
        return stem.isEmpty ? String(localized: "アーカイブ") : stem
    }
}
