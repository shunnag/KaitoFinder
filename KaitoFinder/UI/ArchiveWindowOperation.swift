import AppKit

/// ArchiveWindowController が一度に一つだけ動かす操作。進捗・Task・取消しの監視・進捗シートを持ち、共通の始め方と終わり方を受け持つ。
/// どの操作も、進捗シートを閉じてから失敗を知らせ、操作を終えてから続きの処理を始める。
/// ほかの操作が動いていないことは、呼び出し側が確かめてから始める。
final class ArchiveWindowOperation {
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

    var task: Task<Void, Never>?
    var progress: Progress?
    var sheet: ExtractionProgressSheet?
    var cancellation: ArchiveProgressCancellation?
    private let bundle: Bundle
    private let reportFailure: (String, ArchiveWindowController.FailureKind) -> Void

    init(bundle: Bundle, reportFailure: @escaping (String, ArchiveWindowController.FailureKind) -> Void) {
        self.bundle = bundle
        self.reportFailure = reportFailure
    }

    /// 進捗シートを出して `body` を始める。`onFailure` には、取消し以外の失敗だけを渡す。
    func run(title: String, detail: String = "", on window: NSWindow,
             body: @escaping @MainActor (Progress) async throws -> Outcome,
             onFailure: @escaping @MainActor (any Error) -> Void) {
        let progress = Progress(totalUnitCount: 0)
        self.progress = progress
        let sheet = ExtractionProgressSheet(progress: progress, title: title, detail: detail, bundle: bundle)
        self.sheet = sheet
        sheet.begin(on: window)
        // 操作が終わるまでは自身を保持し、ウインドウが先に閉じても進捗シートを残さない。
        let task = Task { [self] in
            var followUp: (@MainActor () -> Void)?
            defer {
                self.sheet?.finish()
                clear()
                if !Task.isCancelled { followUp?() }
            }
            do {
                switch try await body(progress) {
                case .completed: break
                case .failed(let reason, let kind):
                    self.sheet?.finish()
                    reportFailure(reason, kind)
                case .followed(let action): followUp = action
                }
            } catch {
                self.sheet?.finish()
                if !(error is CancellationError), !Task.isCancelled { onFailure(error) }
            }
        }
        self.task = task
        cancellation = ArchiveProgressCancellation(progress: progress) { _ in task.cancel() }
    }

    /// 取消しの監視・進捗・進捗シート・Task を外し、次の操作を始められるようにする。
    func clear() {
        sheet = nil
        cancellation?.invalidate()
        cancellation = nil
        progress = nil
        task = nil
    }
}
