import Foundation
import GyoshukuKit
import KaitoKit

/// 一回の展開で、出力先とすべての worker に同じ値を渡す条件。reader は Sendable ではないので含めない。
nonisolated struct ExtractionRequest: Sendable {
    /// 書庫の印。保存前の投影では、原本の印か、最初の追加元の印。
    let quarantine: Data?
    /// 書き出したファイルを変更できないようにする。プレビューが使う。
    var readOnly = false
    var didWrite: (@Sendable (Int) -> Void)?
    var didProcess: (@Sendable (Int) -> Void)?
    /// 保存前の投影の行が、基底の entry・退避物・作成したフォルダのどれから来るか。書庫だけを読むときは nil。
    var sources: ArchivePendingReadSnapshot.Sources?
    var execution: ExtractionExecution = .automatic
    /// 名前の規則は reader の形式、範囲は promise の行で決まる。extractResolved が必ず設定する。
    var mapping = ExtractionService.OutputMapping(scope: .archive, syntax: .portable)
}

/// 自動の並列数を決める、書庫の外の条件。
nonisolated struct ExtractionEnvironment: Sendable {
    let powerPolicy: CompressionPowerPolicy
    let dictionarySize: UInt64
}

nonisolated extension ExtractionEnvironment {
    /// 文書の設定は開いた後でも変わる。snapshot を待った後、展開を始める直前に作る。
    init(session: ArchiveSession) {
        let policy = session.executionPolicy
        self.init(powerPolicy: policy.powerPolicy.writerPolicy, dictionarySize: policy.dictionarySize)
    }
}

nonisolated extension ExtractionDestination {
    /// `request` の条件で書く。書いた byte 数は `counter` の `position` の項目と、呼び出し側へ伝える。
    convenience init(url: URL, request: ExtractionRequest, budget: ExtractionOutputBudget, recordsIdentities: Bool,
                     counter: ExtractionProgress, position: @escaping @Sendable () -> Int) throws {
        try self.init(url: url, quarantine: request.quarantine, readOnly: request.readOnly, nameSyntax: request.mapping.syntax,
                      budget: budget, recordsIdentities: recordsIdentities) { [didWrite = request.didWrite] count in
            counter.wrote(count, at: position())
            didWrite?(count)
        }
    }
}
