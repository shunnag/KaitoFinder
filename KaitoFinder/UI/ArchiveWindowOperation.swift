import AppKit

/// ArchiveWindowController が一度に一つだけ動かす操作。進捗・Task・取消しの監視・進捗シートを持ち、共通の始め方と終わり方を受け持つ。
/// どの操作も、進捗シートを閉じてから失敗を知らせ、操作を終えてから続きの処理を始める。
/// ほかの操作が動いていないことは、呼び出し側が確かめてから始める。
final class ArchiveWindowOperation {
    /// 進捗シートの役目。パスワードの入力中に退避させるのは extraction だけ。
    enum SheetRole { case editing, extraction }

    /// 操作の本体が投げずに終わったときの結果。
    enum Outcome {
        case completed
        /// 変更は済んだが、知らせることがある。進捗シートを閉じた後、操作を終える前に知らせる。
        case failed(String, ArchiveWindowController.FailureKind)
        /// 操作を終えた後の続き。取り消された操作では行わない。
        case followed(by: @MainActor () -> Void)

        /// 公開した後の読み直しの失敗を、あれば知らせる結果。
        static func reloadFailure(_ reason: String?, _ kind: ArchiveWindowController.FailureKind) -> Outcome {
            if let reason { .failed(reason, kind) } else { .completed }
        }
    }

    private(set) var task: Task<Void, Never>?
    /// 別名で保存の本体は、操作を始めずに呼ばれることもあるため、自分で設定して外す。
    var progress: Progress?
    private var sheet: ExtractionProgressSheet?
    private var sheetRole = SheetRole.editing
    private var cancellation: ArchiveProgressCancellation?
    private let bundle: Bundle
    private let reportFailure: (String, ArchiveWindowController.FailureKind) -> Void

    init(bundle: Bundle, reportFailure: @escaping (String, ArchiveWindowController.FailureKind) -> Void) {
        self.bundle = bundle
        self.reportFailure = reportFailure
    }

    func progressSheet(for role: SheetRole) -> ExtractionProgressSheet? { sheetRole == role ? sheet : nil }

    /// `body` を始める。`title` があれば、先に進捗シートを出す。`onFailure` には、取消し以外の失敗だけを渡す。
    /// `resumesAfterConflicts` なら、衝突の確認のために閉じた進捗シートを、すべての回答の後に出し直す。
    /// `reportsFailureAfterCancellation` でなければ、取り消した後に起きた失敗は `onFailure` に渡さない。
    /// `cleanup` は、失敗を知らせた後、進捗シートを片付けて操作を終える直前に、成否によらず呼ぶ。
    func run(title: String? = nil, detail: String = "", on window: NSWindow,
             progress: Progress = Progress(totalUnitCount: 0), sheetRole: SheetRole = .editing,
             resumesAfterConflicts: Bool = false, reportsFailureAfterCancellation: Bool = false,
             body: @escaping @MainActor (Progress) async throws -> Outcome,
             onFailure: @escaping @MainActor (any Error) -> Void,
             cleanup: @escaping @MainActor () -> Void = {}) {
        self.progress = progress
        self.sheetRole = sheetRole
        if let title { showSheet(title: title, detail: detail, on: window) }
        // 操作が終わるまでは自身を保持し、ウインドウが先に閉じても進捗シートを残さない。
        let task = Task { [self] in
            let visibility = resumesAfterConflicts ? sheet.map { Self.resumeAfterConflicts($0, on: window) } : nil
            var followUp: (@MainActor () -> Void)?
            defer {
                cleanup()
                visibility?.cancel()
                sheet?.finish()
                clear()
                if !Task.isCancelled { followUp?() }
            }
            do {
                switch try await body(progress) {
                case .completed: break
                case .failed(let reason, let kind):
                    sheet?.finish()
                    reportFailure(reason, kind)
                case .followed(let action): followUp = action
                }
            } catch {
                sheet?.finish()
                if !(error is CancellationError), reportsFailureAfterCancellation || !Task.isCancelled { onFailure(error) }
            }
        }
        self.task = task
        cancellation = ArchiveProgressCancellation(progress: progress) { _ in task.cancel() }
    }

    /// 進行中の操作の進捗シートを出す。始めるときに題名を渡さなかった操作が、本体の途中から出すときにも使う。
    func showSheet(title: String, detail: String, on window: NSWindow) {
        guard let progress else { return }
        let sheet = ExtractionProgressSheet(progress: progress, title: title, detail: detail, bundle: bundle)
        self.sheet = sheet
        sheet.begin(on: window)
    }

    /// 衝突の確認シートが閉じ、進捗シートを出し直せるかを確かめる間隔。
    private nonisolated static let conflictSheetPollInterval: Duration = .milliseconds(80)

    private static func resumeAfterConflicts(_ sheet: ExtractionProgressSheet, on window: NSWindow) -> Task<Void, Never> {
        Task {
            // 件数は全回答の後に確定する。複数の確認シートの間で進捗を点滅させない。
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.conflictSheetPollInterval) } catch { return }
                if sheet.progress.totalUnitCount > 0, window.attachedSheet == nil || window.attachedSheet === sheet.window {
                    if sheet.window?.sheetParent == nil, !sheet.progress.isCancelled { sheet.begin(on: window) }
                    return
                }
            }
        }
    }

    /// 取消しの監視・進捗・進捗シート・Task を外し、次の操作を始められるようにする。
    private func clear() {
        sheet = nil
        cancellation?.invalidate()
        cancellation = nil
        progress = nil
        task = nil
    }
}
