import Foundation
import KaitoKit

/// 一覧のメタデータだけで判定する。可否の照会では stream を開かない。
/// 圧縮データ内で初めて分かる制限・破損は展開時の失敗報告に委ねる。
nonisolated struct EntryReadCapability: Sendable {
    enum Refusal: Error, Equatable, Sendable {
        case directory, incomplete, linkOrSpecial, missingEntry
        case unsupportedMethod(String)
        case invalidPath

        // 表示だけを翻訳し、判定とテストには enum の値を使う。
        func message(bundle: Bundle = .main) -> String {
            switch self {
            case .directory: String(localized: "フォルダはプレビューまたは外部アプリケーションで開けません。", bundle: bundle)
            case .incomplete: String(localized: "不完全な項目は内容を検証できないため開けません。", bundle: bundle)
            case .linkOrSpecial: String(localized: "リンクまたは特殊な項目は単独で開けません。", bundle: bundle)
            case .missingEntry: String(localized: "選択した項目が見つかりません。", bundle: bundle)
            case .unsupportedMethod(let method): String(localized: "未対応の圧縮方式です: \(method)。", bundle: bundle)
            case .invalidPath: String(localized: "項目のパスが安全ではないため開けません。", bundle: bundle)
            }
        }
    }

    let refusal: Refusal?
    let reason: String?
    let needsUnlocking: Bool
    var canPreview: Bool { refusal == nil }
    var canOpen: Bool { refusal == nil }

    init(entry: ArchiveEntry?, isDirectory: Bool, format: ArchiveFormat, bundle: Bundle = .main) {
        if isDirectory || entry?.kind == .directory {
            refusal = .directory
        } else if let entry {
            if entry.isIncomplete {
                refusal = .incomplete
            } else if entry.kind != .file {
                refusal = .linkOrSpecial
            } else if !Self.supportsMethod(entry, format: format) {
                refusal = .unsupportedMethod(entry.methodDescription)
            } else {
                do { _ = try ExtractionPath.components(entry.name, syntax: .init(format)); refusal = nil }
                catch { refusal = .invalidPath }
            }
        } else {
            refusal = .missingEntry
        }
        reason = refusal?.message(bundle: bundle)
        // 暗号化は操作時に解除できる。破損や未対応方式の拒否とは分ける。
        needsUnlocking = refusal == nil && entry?.isEncrypted == true
    }

    private static let supportedZipMethods: Set<String> = [
        "stored", "shrink", "reduce1", "reduce2", "reduce3", "reduce4", "implode",
        "deflate", "deflate64", "bzip2", "lzma", "zstd", "xz", "ppmd"
    ]
    private static let supportedLHAMethods: Set<String> = [
        "-lh0-", "-lh1-", "-lh4-", "-lh5-", "-lh6-", "-lh7-", "-lhx-",
        "-lz4-", "-lz5-", "-lzs-", "-pm0-"
    ]
    private static let supportedCABMethods: Set<String> = [
        "cab (stored)", "cab (MSZIP)", "cab (Quantum)", "cab (LZX)"
    ]
    private static let supportedXARMethods: Set<String> = [
        "xar (stored)", "xar (zlib)", "xar (bzip2)", "xar (lzma)", "xar (xz)"
    ]
    private static let supportedSevenZipCoders: Set<Substring> = [
        "Copy", "LZMA", "LZMA2", "PPMd7", "Deflate", "Deflate64", "BZip2", "Zstandard", "7zAES-256",
        "Delta", "Swap2", "Swap4", "BCJ", "ARM", "ARMT", "ARM64", "PPC", "SPARC", "IA64", "RISCV", "BCJ2"
    ]
    private static let supportedRARMethods: Set<String> = [
        "stored",
        "RAR1.3 stored", "RAR1.3 normal",
        "RAR4 fastest", "RAR4 fast", "RAR4 normal", "RAR4 good", "RAR4 best",
        "RAR5 stored", "RAR5 file copy",
        "RAR5 method 1", "RAR5 method 2", "RAR5 method 3", "RAR5 method 4", "RAR5 method 5"
    ]
    private static let supportedARJMethods: Set<String> = [
        "stored", "compressed most", "compressed", "compressed faster", "no data"
    ]
    private static let supportedDecmpfsTypes: Set<String> = [
        "1", "3", "4", "7", "8", "9", "10", "11", "12"
    ]

    private static func supportsMethod(_ entry: ArchiveEntry, format: ArchiveFormat) -> Bool {
        if entry.pendingID != nil { return true }
        let method = entry.methodDescription
        // decoder の対応は CompressionCapabilityTests の実 fixture から展開まで照合する。
        switch format {
        case .zip:
            return supportedZipMethods.contains(method)
        case .lha:
            return supportedLHAMethods.contains(method)
        case .cab:
            return supportedCABMethods.contains(method) && entry.formatSpecific["continued"] == nil
        case .xar:
            return supportedXARMethods.contains(method)
        case .sevenZip:
            return method.isEmpty || method.split(separator: "+").allSatisfy {
                $0.split(separator: ":").first.map { supportedSevenZipCoders.contains($0) } == true
            }
        case .rar:
            // RAR5Reader は compression version 0 (RAR 5) と 1 (RAR 7) を復号でき、2 以上を拒否する。
            if let info = entry.formatSpecific["compressionInfo"],
               info.hasPrefix("0x"),
               let raw = UInt64(info.dropFirst(2), radix: 16),
               (raw & 0x3F) > 1 {
                return false
            }
            return supportedRARMethods.contains(method)
        case .arj:
            // ARJReader の method 4・未知の方式、garbled、分割継続は一覧だけが可能。
            return supportedARJMethods.contains(method)
                && !entry.isEncrypted
                && entry.formatSpecific["continuesInNextVolume"] == nil
                && entry.formatSpecific["extendedFilePosition"] == nil
        case .wim, .iso, .udf, .asar, .appleArchive:
            // 各 reader が stream の unsupportedMethod と同じ理由を一覧に公開する。
            // ISO の zisofs2 / multi-extent、WIM の他巻 resource、UDF の未対応 allocation、ASAR の unpacked、
            // Apple Archive の DAT も共有先もない項目（aa manifest の出力など）等。
            return entry.formatSpecific["unsupported"] == nil
        case .dmg:
            // DMGReader は ISO / UDF の一覧を委譲する場合もある。
            guard entry.formatSpecific["unsupported"] == nil else { return false }
            guard entry.formatSpecific["hfsCompressed"] == "true" else { return true }
            // KaitoKit が対応する decmpfs type を公開メタデータで判定する。属性欠落・未知の type は一覧のみ。
            return supportedDecmpfsTypes.contains(entry.formatSpecific["decmpfsType"] ?? "")
        case .chm:
            // CHMReader は未対応 section の非空ファイルを unknown として公開する。
            return method != "unknown"
        default: return true
        }
    }
}
