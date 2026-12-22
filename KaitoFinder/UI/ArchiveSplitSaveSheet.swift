import AppKit

@MainActor final class ArchiveSplitSaveSheet: NSObject {
    let alert = NSAlert()
    let choices = NSPopUpButton(frame: .zero, pullsDown: false)
    private let sizeField = ArchiveVolumeSizeField()
    var number: NSTextField { sizeField.number }
    var units: NSPopUpButton { sizeField.units }

    init(tooManyVolumes: Bool = false, bundle: Bundle = .main) {
        super.init()
        alert.messageText = String(localized: "巻サイズを選択", bundle: bundle)
        alert.informativeText = tooManyVolumes
            ? String(localized: "分割数が上限（128）を超えるため保存できません。巻サイズを大きくしてください。", bundle: bundle)
            : String(localized: "巻サイズが揃っていません。保存時に選びます。", bundle: bundle)
        choices.addItems(withTitles: [String(localized: "元の巻サイズを再現する", bundle: bundle),
            String(localized: "最も多い巻サイズにそろえる", bundle: bundle), String(localized: "1つのファイルにする", bundle: bundle),
            String(localized: "サイズを指定…", bundle: bundle)])
        let view = ArchiveAccessoryLayout.stack([choices, sizeField.view,
            NSTextField(labelWithString: String(localized: "64 KB以上のサイズを指定してください。", bundle: bundle))])
        ArchiveAccessoryLayout.size(view)
        alert.accessoryView = view
        alert.addButton(withTitle: String(localized: "保存", bundle: bundle))
        alert.addButton(withTitle: String(localized: "キャンセル", bundle: bundle))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        choices.target = self; choices.action = #selector(changeChoice(_:))
        if tooManyVolumes { choices.selectItem(at: 3) }
        changeChoice(nil)
    }

    @objc private func changeChoice(_ sender: Any?) {
        sizeField.isEnabled = choices.indexOfSelectedItem == 3
    }
    func choice() throws -> ArchiveSplitScheduleChoice {
        switch choices.indexOfSelectedItem {
        case 0: return .original
        case 1: return .mostCommon
        case 2: return .single
        default:
            return .size(try sizeField.value())
        }
    }

    func choose(on window: NSWindow?) async throws -> ArchiveSplitScheduleChoice {
        while true {
            guard try await Self.present(alert, on: window) == .alertFirstButtonReturn else { throw CancellationError() }
            do { return try choice() }
            catch { alert.informativeText = String(localized: "64 KB以上のサイズを指定してください。") }
        }
    }
    static func hazardAlert(bundle: Bundle = .main) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = String(localized: "分割アーカイブへの書き込みを許可", bundle: bundle)
        alert.informativeText = String(localized: "この場所では、保存が中断されると回復が必要になる場合があります。保存中にほかのアプリが読み込むと、新旧の巻が混在する場合があります。", bundle: bundle)
        alert.addButton(withTitle: String(localized: "キャンセル", bundle: bundle))
        alert.addButton(withTitle: String(localized: "書き込む", bundle: bundle))
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = ""
        return alert
    }
    static func consent(on window: NSWindow?) async throws -> Bool {
        try await present(hazardAlert(), on: window) == .alertSecondButtonReturn
    }
    static func mutationAlert(schedule: VolumePlan.Schedule? = nil, bundle: Bundle = .main) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "分割アーカイブへの変更は取り消せません。", bundle: bundle)
        switch schedule {
        case .single: alert.informativeText = String(localized: "保存すると1つのファイルにします。", bundle: bundle)
        case .explicit: alert.informativeText = String(localized: "保存すると元の巻サイズを再現します。", bundle: bundle)
        default: alert.informativeText = String(localized: "すべての巻を書き直して、同じ巻サイズで分割し直します。", bundle: bundle)
        }
        alert.addButton(withTitle: String(localized: "変更", bundle: bundle))
        alert.addButton(withTitle: String(localized: "キャンセル", bundle: bundle))
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "今後、このアーカイブでは確認しない", bundle: bundle)
        return alert
    }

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
