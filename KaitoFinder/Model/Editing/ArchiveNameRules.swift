import GyoshukuKit
import KaitoKit

/// 出力形式ごとの決まり。形式を足したら答えの書き忘れが compile error になるよう、一覧への所属や既定ではなく、
/// すべての形式を並べた switch で答える。今の答えが同じでも、問いが違うものは一つにまとめない。
nonisolated extension GyoshukuKit.ArchiveFormat {
    // MARK: 名前

    /// 新しいアーカイブに付ける拡張子。設定にもこの綴りで保存する。
    var primaryExtension: String {
        switch self {
        case .zip: "zip"
        case .tar: "tar"
        case .tarGzip: "tar.gz"
        case .tarBzip2: "tar.bz2"
        case .tarXZ: "tar.xz"
        case .tarZstd: "tar.zst"
        case .tarLzip: "tar.lz"
        case .tarLZMA: "tar.lzma"
        case .tarLZ4: "tar.lz4"
        case .tarBrotli: "tar.br"
        case .tarLZFSE: "tar.lzfse"
        case .tarCompress: "tar.Z"
        case .appleArchive: "aar"
        case .sevenZip: "7z"
        case .lha: "lzh"
        }
    }

    /// この形式の出力名として受け付ける拡張子。大文字と小文字を区別せずに比べるため、小文字で持つ。
    var acceptedExtensions: [String] {
        switch self {
        case .zip: ["zip"]
        case .tar: ["tar"]
        case .tarGzip: ["tar.gz", "tgz"]
        case .tarBzip2: ["tar.bz2", "tbz2", "tbz"]
        case .tarXZ: ["tar.xz", "txz"]
        case .tarZstd: ["tar.zst", "tzst"]
        // .tlz は lzip と LZMA の両方で使われるため、出力の別名にはしない。
        case .tarLzip: ["tar.lz"]
        case .tarLZMA: ["tar.lzma"]
        case .tarLZ4: ["tar.lz4"]
        case .tarBrotli: ["tar.br", "tbr"]
        case .tarLZFSE: ["tar.lzfse"]
        case .tarCompress: ["tar.z", "taz"]
        case .appleArchive: ["aar", "yaa"]
        case .sevenZip: ["7z"]
        case .lha: ["lzh", "lha"]
        }
    }

    var allowsColonsAndBackslashes: Bool {
        switch self {
        case .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress: true
        case .zip, .appleArchive, .sevenZip, .lha: false
        }
    }

    // MARK: 形式の対応

    /// 所有者 ID と名前の規則を共有する tar 系の出力形式。
    var isTarFamily: Bool {
        switch self {
        case .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress: true
        case .zip, .appleArchive, .sevenZip, .lha: false
        }
    }

    /// 書き出したアーカイブを開いた reader が報告する形式。圧縮 tar は内側の tar になる。
    var readerFormat: KaitoKit.ArchiveFormat {
        switch self {
        case .zip: .zip
        case .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress: .tar
        case .appleArchive: .appleArchive
        case .sevenZip: .sevenZip
        case .lha: .lha
        }
    }

    /// 内側が tar のアーカイブの、外側の形式に対応する出力形式。圧縮のない tar は外側も tar になる。
    /// 書き込めない外側は nil とし、読み取り専用の形式が KaitoKit に増えても編集を断る。
    init?(tarOuter outer: KaitoKit.ArchiveFormat) {
        switch outer {
        case .tar: self = .tar
        case .gzip: self = .tarGzip
        case .bzip2: self = .tarBzip2
        case .xz: self = .tarXZ
        case .zstd: self = .tarZstd
        case .lzma: self = .tarLZMA
        case .lzip: self = .tarLzip
        case .lz4: self = .tarLZ4
        case .brotli: self = .tarBrotli
        case .lzfse: self = .tarLZFSE
        case .compress: self = .tarCompress
        default: return nil
        }
    }

    // MARK: 更新

    /// `ArchiveCapabilities.Mode.update` で開く updater があるか。ZIP の updater は `.inPlace` だけが使うので数えない。
    var hasInPlaceUpdater: Bool {
        switch self {
        case .tar, .tarGzip, .tarBzip2, .tarXZ, .sevenZip, .lha: true
        case .zip, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive: false
        }
    }

    /// 変更した区切りだけを圧縮し直す `CompressedTarUpdater` で更新するか。この経路だけが session の reader の複製を要る。
    var supportsSplicedCommit: Bool {
        switch self {
        case .tarGzip, .tarBzip2, .tarXZ: true
        case .zip, .tar, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive, .sevenZip, .lha: false
        }
    }

    /// updater が、追加の待ち入力を commit より前の finishAdditions で書き出すか。
    var drainsAdditionsBeforeCommit: Bool {
        switch self {
        case .zip, .sevenZip, .lha: true
        case .tar, .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .appleArchive: false
        }
    }

    /// updater の commit の仕事量に、追加した内容の byte も入るか。
    var commitCopiesAdditions: Bool {
        switch self {
        case .tarGzip, .tarBzip2, .tarXZ, .tarZstd, .tarLZMA, .tarLzip, .tarLZ4, .tarBrotli, .tarLZFSE, .tarCompress, .lha: true
        case .zip, .tar, .appleArchive, .sevenZip: false
        }
    }
}
