import AppKit

/// Task の取り消しに応じて閉じるアラートの表示。
@MainActor enum ArchiveAlertPresentation {
    /// window があればそのシートとして、なければアプリモーダルで表示する。取り消されたら閉じて CancellationError を投げる。
    static func present(_ alert: NSAlert, on window: NSWindow?) async throws -> NSApplication.ModalResponse {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            let response: NSApplication.ModalResponse
            if let window {
                response = await withCheckedContinuation { continuation in
                    alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
                }
            } else { response = alert.runModal() }
            try Task.checkCancellation()
            return response
        } onCancel: {
            Task { @MainActor in
                if let parent = alert.window.sheetParent { parent.endSheet(alert.window, returnCode: .abort) }
                else { NSApplication.shared.abortModal() }
                alert.window.orderOut(nil)
            }
        }
    }
}
