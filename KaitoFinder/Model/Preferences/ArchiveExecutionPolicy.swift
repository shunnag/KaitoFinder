import Foundation
import GyoshukuKit
import KaitoKit

/// 書庫の読み取りと展開に使う資源の方針。設定か、開いている文書から作る。
/// ReaderOptions と展開の並列数は、設定を読み直さずにこの値から決める。
nonisolated struct ArchiveExecutionPolicy: Sendable, Equatable {
    /// 自動の並列数に適用する、電力の使用方針。
    let powerPolicy: ArchivePreferences.PowerPolicy
    /// 利用者が指定した圧縮の並列数。nil は自動。読み取りと展開の並列数には使わない。
    let explicitThreads: Int?
    /// 展開で受け付ける辞書の上限（byte）。物理メモリで使えない設定は、すでに下げてある。
    let dictionarySize: UInt64
}

nonisolated extension ArchiveExecutionPolicy {
    init(preferences: ArchivePreferences, hardware: ArchiveHardware = .current) {
        self.init(powerPolicy: preferences.powerPolicy,
                  explicitThreads: preferences.compressionThreads == 0 ? nil : preferences.compressionThreads,
                  dictionarySize: hardware.dictionarySize(for: preferences.dictionaryLimitGiB))
    }

    /// 一回の drag のすべての行が分け合う、同時に本文を読み書きする thread の数。
    /// 自動の並列数は、thread ごとに 1 GiB の物理メモリを見込んでいる。辞書上限がそれより大きいときは、その大きさを見込む。
    func promiseThreads(on hardware: ArchiveHardware = .current) -> Int {
        let automatic = hardware.automaticCompressionThreads(powerPolicy: powerPolicy.writerPolicy)
        guard dictionarySize > ArchivePreferences.defaultDictionarySize else { return max(1, automatic) }
        return max(1, min(automatic, Int(clamping: hardware.memory / dictionarySize)))
    }
}

nonisolated extension ArchiveSession {
    /// 文書の設定は開いた後でも変わる。保持せず、使う直前に読む。辞書上限だけは、今の reader を開いたときの値に従う。
    var executionPolicy: ArchiveExecutionPolicy {
        if let policy = executionPolicySource?() {
            return .init(powerPolicy: policy.powerPolicy, explicitThreads: policy.explicitThreads, dictionarySize: dictionarySizeLimit)
        }
        let options = writerOptions(passwordFormat ?? .zip)
        return .init(powerPolicy: .init(options.powerPolicy), explicitThreads: options.compressionThreads,
                     dictionarySize: dictionarySizeLimit)
    }
}

private nonisolated extension ArchivePreferences.PowerPolicy {
    /// `writerPolicy` の逆。文書を持たない一括展開は、設定そのものではなく、設定から作った WriterOptions だけを session に渡す。
    init(_ policy: CompressionPowerPolicy) {
        switch policy {
        case .reduceInLowPowerMode: self = .reduceInLowPowerMode
        case .reduceInLowPowerModeOrThermalPressure: self = .reduceInLowPowerModeOrThermalPressure
        case .alwaysUseAllCores: self = .alwaysUseAllCores
        }
    }
}
