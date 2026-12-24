import Foundation
@_spi(TarEditLayout) @_spi(SevenZipEditLayout) import KaitoKit
import Synchronization

nonisolated enum FinderArchiveLimits {
    static let entry: UInt64 = 1 << 40
    static let total: UInt64 = 4 << 40
    static let expansion = ArchiveExpansionLimit(minimumAllowance: 1 << 30, maximumRatio: 1024)
    static let decodeMemory = ParallelDecodeMemoryBudget(capacity: ProcessInfo.processInfo.physicalMemory / 2)

    static var readLimits: ReadLimits { ReadLimits(maxEntrySize: entry, maxTotalUncompressedSize: total) }
}

nonisolated extension ArchiveKeyDerivationScope {
    #if DEBUG
    /// テストが、作られた数と寿命を観測し、導出できる回数を絞るために差し替える。
    static let makeForTesting = TaskLocal<(@Sendable () -> ArchiveKeyDerivationScope)?>(wrappedValue: nil)
    #endif

    /// 独立した open 一回と、その reader からの reopen だけが共有する、7z・RAR5 の導出済みの鍵の控え。
    /// 別の open やパスワードの候補には必ず新しいものを渡す。鍵は、共有する reader がなくなるまでメモリに残る。
    /// scope の予算は使った分が戻らない累計なので、控えに収まらない数の salt を持つ書庫では、検証の後の展開や二度目の展開を
    /// 拒んでしまう。導出の量は、これまでどおり reader ごとの上限だけで制限する。
    static func kaitoFinder() -> ArchiveKeyDerivationScope {
        #if DEBUG
        if let make = makeForTesting.get() { return make() }
        #endif
        var limits = FinderArchiveLimits.readLimits
        limits.maxSevenZipEntryKDFWork = .max
        limits.maxRAR5EntryKDFWork = .max
        return ArchiveKeyDerivationScope(limits: limits)
    }
}

nonisolated extension ReaderOptions {
    static func kaitoFinderVerification(password: String? = nil, keyDerivationScope: ArchiveKeyDerivationScope? = nil,
                                        defaults: UserDefaults = .standard, hardware: ArchiveHardware = .current) -> ReaderOptions {
        var options = kaitoFinder(password: password, keyDerivationScope: keyDerivationScope, defaults: defaults, hardware: hardware)
        options.lazyLocalHeaders = false
        return options
    }

    #if DEBUG
    /// `kaitoFinder` が ReaderOptions を作った回数。テストが、書庫の開き直しの目安として操作の前後の差分で使う。
    /// 実際に開いた回数ではない。作っただけで開かない場合も数え、reader の複製と GyoshukuKit 内部の open は数えない。
    static let kaitoFinderOpenCount = Mutex<Int>(0)
    #endif

    /// 大容量書庫の絶対上限と、実際の入力長に応じた総展開量の上限を併用する。
    /// 圧縮 tar の一時展開は KaitoKit の inMemorySingleFileLimit（既定 64 MiB）で
    /// メモリからディスクへ切り替わり、stagingFreeSpaceReserve（既定 1 GiB）を残す。
    /// stagingFreeSpaceReserve は既定を保ち、辞書上限だけは展開設定を適用する。
    static func kaitoFinder(password: String? = nil, keyDerivationScope: ArchiveKeyDerivationScope? = nil,
                            policy: ArchiveExecutionPolicy) -> ReaderOptions {
        #if DEBUG
        kaitoFinderOpenCount.withLock { $0 += 1 }
        #endif
        // .merge は __MACOSX/._name を隠して index を詰め直し、resource fork を
        // name/..namedfork/rsrc として公開する。削除で ArchiveUpdater.remove(entriesAt:) に
        // 渡す index と ArchiveCapabilities の entry 数を GyoshukuKit（.expose）に合わせる。
        // 表示と編集を .expose に統一し、Finder 製 ZIP の __MACOSX も一覧にそのまま見せる。
        var options = ReaderOptions(limits: FinderArchiveLimits.readLimits,
                                    password: password, appleDoublePolicy: .expose)
        options.keyDerivationScope = keyDerivationScope
        options.expansionLimit = FinderArchiveLimits.expansion
        options.limits.maxDictionarySize = policy.dictionarySize
        // 圧縮と共通の「電力の使用方針」は、自動の復号並列数だけに適用する。
        options.decodePowerPolicy = policy.powerPolicy.decodePolicy
        options.recordsTarEditLayout = true
        options.recordsSevenZipEditLayout = true
        return options
    }

    /// 保存された設定で開く。圧縮の並列数の指定は読み取りに使わないので、読まない。
    static func kaitoFinder(password: String? = nil, keyDerivationScope: ArchiveKeyDerivationScope? = nil,
                            defaults: UserDefaults = .standard, hardware: ArchiveHardware = .current) -> ReaderOptions {
        kaitoFinder(password: password, keyDerivationScope: keyDerivationScope, policy: .init(
            powerPolicy: ArchivePreferencesStore.storedPowerPolicy(defaults: defaults), explicitThreads: nil,
            dictionarySize: ArchivePreferencesStore.effectiveDictionarySize(defaults: defaults, hardware: hardware)))
    }
}

nonisolated extension ArchiveReader {
    static func openForFinder(url: URL, options: ReaderOptions) throws -> sending ArchiveReader {
        try ParallelDecodeMemoryBudget.$active.withValue(FinderArchiveLimits.decodeMemory) {
            try open(url: url, options: options)
        }
    }

    static func openForFinder(source: any ByteSource, sourceURL: URL?, options: ReaderOptions) throws -> sending ArchiveReader {
        try ParallelDecodeMemoryBudget.$active.withValue(FinderArchiveLimits.decodeMemory) {
            try open(source: source, sourceURL: sourceURL, options: options)
        }
    }

    func reopenForFinder(workers: Int = 1) throws -> sending ArchiveReader {
        let budget = FinderArchiveLimits.decodeMemory
        let result = try ParallelDecodeMemoryBudget.$active.withValue(budget) {
            let reader = workers <= 1 ? try reopen() : try reopen(parallelDecodeMemory: UInt64(budget.capacity / workers))
            return ArchiveReaderTransfer(reader)
        }
        return result.take()
    }
}

/// Transfers exclusive ownership across a task-local or thread boundary.
nonisolated final class ArchiveReaderTransfer: Sendable {
    private let reader: Mutex<ArchiveReader?>
    init(_ reader: sending ArchiveReader) { self.reader = Mutex(reader) }
    func take() -> sending ArchiveReader {
        reader.withLock { reader in
            let result = reader!
            reader = nil
            return result
        }
    }
}
