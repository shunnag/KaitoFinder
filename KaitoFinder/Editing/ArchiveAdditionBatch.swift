import Foundation
import GyoshukuKit

/// 項目を一括で追加し、その通知を取消し・進捗の台帳・呼び出し側へ配る。取り込みと新規作成が使う。
/// 保存の再生（`ArchiveSaveReplayPlan.replay`）は、退避した URL・所有者・日時とフォルダの記録を渡し、台帳のない呼び出しも
/// あるので、別に持つ。
nonisolated enum ArchiveAdditionBatch {
    /// `additionBase` は、`ledger` の追加の枠のうち `items` の先頭に当たる位置。
    /// `didProcess` は、項目を受け取るたびに `items` の中の位置で呼び、投げたエラーをそのまま返す。
    /// `mapError` は、項目の追加の失敗を呼び出し側のエラーに直す。取消しは直さずに返す。
    static func add(_ items: [ArchiveImportPlan.Item], progress: Progress, ledger: ArchiveWriteProgress, additionBase: Int = 0,
                    didProcess: ((Int) throws -> Void)? = nil, mapError: (ArchiveAdditionError) -> any Error,
                    batch: ([ArchiveAddition], ((ArchiveAdditionEvent) throws -> Void)?) throws -> Void) throws {
        // 空の batch でも add を呼ぶと追記用の writer を準備し、commit の方式が変わる。
        guard !items.isEmpty else { return }
        var callbackFailure: (any Error)?
        do {
            try batch(items.map(\.addition)) { event in
                switch event {
                case .willStart(let index):
                    try ArchiveImportPlan.checkCancellation(progress)
                    #if DEBUG
                    let item = items[index]
                    if !item.isDirectory { ArchiveImportTransaction.willAddFileForTesting.get()?(item.url) }
                    #endif
                case .progress(let index, let value):
                    try ledger.addition(additionBase + index)(value)
                case .didFinish(let index):
                    ledger.didFinishAddition(additionBase + index)
                    do { try didProcess?(index) }
                    catch { callbackFailure = error; throw error }
                }
            }
        } catch let error as ArchiveAdditionError {
            // callback 自身が、別の操作の batch エラーを投げることがある。
            if let callbackFailure { throw callbackFailure }
            throw mapError(error)
        }
    }
}
