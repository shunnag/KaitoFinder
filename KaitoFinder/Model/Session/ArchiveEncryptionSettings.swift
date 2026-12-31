import Foundation
import GyoshukuKit
import KaitoKit

/// パスワードはセッションと取り消しスロットのメモリだけに保持する。
nonisolated struct ArchiveEncryptionSettings: Sendable, Equatable {
    var password: String? = nil
    var zipEncryption: ZipEncryption = .aes256
    var encryptsSevenZipHeaders = false

    static func supports(_ format: GyoshukuKit.ArchiveFormat) -> Bool {
        format == .zip || format == .sevenZip
    }

    static func zipMethod(in entries: some Sequence<ArchiveEntry>) -> ZipEncryption {
        var found = false
        for entry in entries where entry.isEncrypted {
            guard entry.formatSpecific["encryption"] == "ZipCrypto" || entry.methodDescription.contains("ZipCrypto") else { return .aes256 }
            found = true
        }
        return found ? .zipCrypto : .aes256
    }

    func applying(to base: WriterOptions, format: GyoshukuKit.ArchiveFormat) -> WriterOptions {
        var options = base
        options.password = Self.supports(format) ? password : nil
        options.zipEncryption = zipEncryption
        options.encryptsSevenZipHeaders = format == .sevenZip && options.password != nil && encryptsSevenZipHeaders
        return options
    }
}

/// 一つの reader の一覧から決まる暗号化の事実。全項目を調べるので、session は最初に要るときに一度だけ求め、編集のたびに調べ直さない。
nonisolated struct ArchiveEncryptionFacts: Sendable {
    #if DEBUG
    /// 一覧を調べるたびに、その項目数を受け取る。
    static let willComputeForTesting = TaskLocal<(@Sendable (Int) -> Void)?>(wrappedValue: nil)
    #endif
    /// 暗号化された項目の、一覧の中の位置。
    let encryptedPositions: [Int]
    let zipEncryption: ZipEncryption

    init(entries: [ArchiveEntry] = []) {
        #if DEBUG
        if !entries.isEmpty { Self.willComputeForTesting.get()?(entries.count) }
        #endif
        encryptedPositions = entries.indices.filter { entries[$0].isEncrypted }
        zipEncryption = ArchiveEncryptionSettings.zipMethod(in: encryptedPositions.lazy.map { entries[$0] })
    }
}

nonisolated enum ArchivePasswordAction: CaseIterable, Sendable {
    case set, change, remove

    /// Undo の操作名。生の日本語はカタログのキーで、ArchiveUndoManager.setActionName が
    /// String(localized:) で解決するため、ここでは翻訳しない。
    var actionName: String {
        switch self {
        case .set: "パスワードの設定"
        case .change: "パスワードの変更"
        case .remove: "パスワードの削除"
        }
    }

    func title(bundle: Bundle = .main) -> String {
        switch self {
        case .set: String(localized: "パスワードを設定…", bundle: bundle)
        case .change: String(localized: "パスワードを変更…", bundle: bundle)
        case .remove: String(localized: "パスワードを削除", bundle: bundle)
        }
    }

    func buttonTitle(bundle: Bundle = .main) -> String {
        switch self {
        case .set: String(localized: "パスワードを設定", bundle: bundle)
        case .change: String(localized: "パスワードを変更", bundle: bundle)
        case .remove: String(localized: "パスワードを削除", bundle: bundle)
        }
    }
}

nonisolated struct ArchivePasswordEditResult: Sendable {
    var reloadFailure: String?
}
