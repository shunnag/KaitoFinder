import Foundation

nonisolated enum VolumeDisposal: Sendable, Equatable {
    case trashed(URL)
    case removed
    case kept(URL)
    case none
}

nonisolated enum VolumeOldDisposalPolicy: String, Codable, Sendable { case trash, remove }

/// commit まで済んだ公開の結果。旧巻や staging の後片付けの失敗は、公開の失敗にせず `cleanupFailure` に載せる。
nonisolated struct PublishedVolumeSet: Sendable {
    let layout: ArchiveVolumeLayout
    let identity: ArchiveSetIdentity
    let oldVolumesDisposal: VolumeDisposal
    let usedExclusiveRenameFallback: Bool
    var cleanupFailure: String? = nil
    var metadataWarning: String? = nil
    var gateURL: URL { layout.gateURL }
    var warning: String? {
        if let metadataWarning { return metadataWarning }
        if cleanupFailure != nil {
            return String(localized: "変更は保存されましたが、作業フォルダの後片付けが残っています。")
        }
        return nil
    }
}
