import Foundation

/// 文書で進んでいる作業から、undo/redo を止めるかを決める。どれか一つでも当てはまる間は止める。
nonisolated struct ArchiveUndoSuspension {
    /// 文書を閉じた。
    var isClosed = false
    /// 保存前モードの保存・別名保存・戻し込み。
    var isSavingDeferred = false
    /// 予約の計算と公開。
    var isReserving = false
    /// 即時モードの変更。
    var isMutating = false
    /// 即時モードの取り消しによる原本の置換。
    var isRestoringArchive = false
    /// 別の書庫への切り替え。
    var isSwitchingBackingFile = false
    /// 分割書庫の公開が途中で止まり、復旧を待っている。
    var requiresSplitRecovery = false

    var isSuspended: Bool {
        isClosed || isSavingDeferred || isReserving || isMutating || isRestoringArchive || isSwitchingBackingFile || requiresSplitRecovery
    }
}

/// 非同期の置換中に二つ目の undo が同期の履歴だけを進めないようにする。
final class ArchiveUndoManager: UndoManager {
    var isSuspended = false
    override var canUndo: Bool { !isSuspended && super.canUndo }
    override var canRedo: Bool { !isSuspended && super.canRedo }
    override func undo() { if canUndo { super.undo() } }
    override func redo() { if canRedo { super.redo() } }

    override func setActionName(_ actionName: String) {
        // 文書が保存する操作名はカタログのキー。redo の再登録にも同じ翻訳を使う。
        super.setActionName(String(localized: String.LocalizationValue(actionName)))
    }

    override func undoMenuTitle(forUndoActionName actionName: String) -> String {
        if actionName == String(localized: "パスワードの設定") { return String(localized: "パスワードの設定を取り消す") }
        if actionName == String(localized: "パスワードの変更") { return String(localized: "パスワードの変更を取り消す") }
        if actionName == String(localized: "パスワードの削除") { return String(localized: "パスワードの削除を取り消す") }
        return actionName.isEmpty ? String(localized: "取り消す") : String(localized: "取り消す — \(actionName)")
    }

    override func redoMenuTitle(forUndoActionName actionName: String) -> String {
        actionName.isEmpty ? String(localized: "やり直す") : String(localized: "やり直す — \(actionName)")
    }
}
