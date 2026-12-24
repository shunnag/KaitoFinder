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
}

nonisolated extension ArchiveSession {
    /// 文書の設定は開いた後でも変わる。保持せず、使う直前に読む。辞書上限だけは、今の reader を開いたときの値に従う。
    var executionPolicy: ArchiveExecutionPolicy {
        let options = writerOptions(passwordFormat ?? .zip)
        return .init(powerPolicy: .init(options.powerPolicy), explicitThreads: options.compressionThreads,
                     dictionarySize: dictionarySizeLimit)
    }
}

private nonisolated extension ArchivePreferences.PowerPolicy {
    /// `writerPolicy` の逆。文書は設定そのものではなく、設定から作った WriterOptions を渡されている。
    init(_ policy: CompressionPowerPolicy) {
        switch policy {
        case .reduceInLowPowerMode: self = .reduceInLowPowerMode
        case .reduceInLowPowerModeOrThermalPressure: self = .reduceInLowPowerModeOrThermalPressure
        case .alwaysUseAllCores: self = .alwaysUseAllCores
        }
    }
}
