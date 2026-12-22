import AppKit

/// 分割の巻サイズの入力欄。数値と単位を一行に並べ、入力を byte 数へ直す。
@MainActor final class ArchiveVolumeSizeField {
    let number = NSTextField(string: "10")
    let units = NSPopUpButton(frame: .zero, pullsDown: false)
    let view: NSStackView
    var isEnabled: Bool {
        get { number.isEnabled }
        set { number.isEnabled = newValue; units.isEnabled = newValue }
    }

    init() {
        units.addItems(withTitles: ["KB", "MB", "GB"])
        units.selectItem(at: 1)
        number.widthAnchor.constraint(equalToConstant: 120).isActive = true
        view = NSStackView(views: [number, units])
        view.spacing = 8
    }

    /// 数値として読めない入力と、下限（64 KB）に満たない・Int64 に収まらないサイズは VolumePublishError.invalidPlan。
    func value() throws -> UInt64 {
        let formatter = NumberFormatter(), unit = units.indexOfSelectedItem
        formatter.numberStyle = .decimal
        guard (0...2).contains(unit), let value = formatter.number(from: number.stringValue)?.doubleValue, value.isFinite, value > 0 else {
            throw VolumePublishError.invalidPlan
        }
        let bytes = value * pow(1024, Double(unit + 1))
        guard bytes >= Double(ArchiveSplitScheduleChoice.minimumVolumeSize), bytes < Double(Int64.max) else { throw VolumePublishError.invalidPlan }
        return UInt64(bytes)
    }
}
