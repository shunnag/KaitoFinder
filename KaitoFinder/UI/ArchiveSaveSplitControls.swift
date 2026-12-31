import AppKit

/// 高さ固定の入力欄。ほかの項目と同じグリッド列と自然な行の高さを使う。
@MainActor final class ArchiveSaveSplitControls: NSObject {
    let choices = NSPopUpButton(frame: .zero, pullsDown: false)
    private let sizeField = ArchiveVolumeSizeField()
    var number: NSTextField { sizeField.number }
    var units: NSPopUpButton { sizeField.units }
    let view: NSStackView
    let originalSize: UInt64?
    let originalSchedule: VolumePlan.Schedule?
    var didChange: (() -> Void)?
    var isSplitting: Bool { choices.indexOfSelectedItem > 0 }
    private let bundle: Bundle

    init(layout: ArchiveVolumeLayout?, bundle: Bundle = .main) {
        originalSize = layout?.uniformSize
        originalSchedule = layout?.immediateSchedule
        self.bundle = bundle
        view = ArchiveAccessoryLayout.stack([choices, sizeField.view])
        super.init()
        choices.addItem(withTitle: String(localized: "しない", bundle: bundle))
        if let originalSchedule {
            let size: String
            switch originalSchedule {
            case .uniform(let bytes): size = ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .binary)
            case .single: size = String(localized: "1つのファイルにする", bundle: bundle)
            case .explicit: size = String(localized: "元の巻サイズを再現する", bundle: bundle)
            }
            choices.addItem(withTitle: String(localized: "元と同じ（\(size)）", bundle: bundle))
        }
        choices.addItem(withTitle: String(localized: "サイズを指定…", bundle: bundle))
        choices.selectItem(at: originalSchedule == nil ? 0 : 1)
        choices.setAccessibilityIdentifier("ArchiveSaveSplit")
        choices.setAccessibilityLabel(ArchiveSavePanel.accessibilityLabel(for: String(localized: "分割:", bundle: bundle)))
        number.setAccessibilityIdentifier("ArchiveSaveSplitSize")
        units.setAccessibilityIdentifier("ArchiveSaveSplitUnits")
        choices.target = self; choices.action = #selector(changeChoice(_:))
        changeChoice(nil)
    }

    @objc func changeChoice(_ sender: Any?) {
        sizeField.isEnabled = choices.indexOfSelectedItem == choices.numberOfItems - 1
        didChange?()
    }

    /// nil は通常の単一アーカイブ（.001 の接尾辞も巻のメタデータも付けない）。
    func schedule() throws -> VolumePlan.Schedule? {
        if choices.indexOfSelectedItem == 0 { return nil }
        if choices.indexOfSelectedItem == 1, let originalSchedule { return originalSchedule }
        do { return .uniform(size: try sizeField.value()) }
        catch { throw ArchiveUserError.creation(String(localized: "64 KB以上のサイズを指定してください。", bundle: bundle)) }
    }
}
