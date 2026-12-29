import AppKit

/// 二列のフォームの部品。設定画面・保存パネル・確認シートで、行・注記・グリッドの作り方を共有する。
enum ArchiveFormRow {
    static func make(_ title: String, control: NSView) -> [NSView] {
        let label = NSTextField(labelWithString: title)
        label.alignment = .left
        if label.intrinsicContentSize.width > 260 {
            label.usesSingleLineMode = false
            label.cell?.wraps = true
            label.lineBreakMode = .byWordWrapping
            label.maximumNumberOfLines = 2
            label.preferredMaxLayoutWidth = 260
        }
        control.setAccessibilityLabel(title)
        return [label, control]
    }

    /// 折り返すチェックボックスを一行に置く。チェックの領域を差し引いた幅で、日英どちらの長い文言も折り返す。
    static func checkbox(_ button: NSButton, width: CGFloat) -> [NSView] {
        button.cell?.wraps = true
        button.cell?.lineBreakMode = .byWordWrapping
        button.widthAnchor.constraint(equalToConstant: width).isActive = true
        let size = button.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 1000)) ?? .zero
        button.heightAnchor.constraint(equalToConstant: ceil(size.height)).isActive = true
        return [button, NSGridCell.emptyContentView]
    }

    /// `width` で折り返す注記。
    static func note(_ text: String, width: CGFloat) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        styleAsNote(label, width: width)
        return label
    }

    /// 作成済みのラベルを注記の書体と色にする。`width` を省くと、折り返しの幅は変えない。
    static func styleAsNote(_ label: NSTextField, width: CGFloat? = nil) {
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        if let width { label.preferredMaxLayoutWidth = width }
    }

    /// 左にラベル、右に部品を置くグリッド。部品の実フレームは整列矩形より左右 2 ポイント外側まであるため、両端に余白を取る。
    /// 間隔と列の揃え方は画面ごとに渡す。`yPlacement` が nil なら、縦の揃え方は変えない。
    static func configureTwoColumnGrid(_ grid: NSGridView, labelWidth: CGFloat? = nil, spacing: NSSize,
                                       xPlacement: (label: NSGridCell.Placement, control: NSGridCell.Placement),
                                       yPlacement: NSGridCell.Placement? = .center) {
        grid.columnSpacing = spacing.width
        grid.rowSpacing = spacing.height
        if let yPlacement { grid.yPlacement = yPlacement }
        let label = grid.column(at: 0), control = grid.column(at: 1)
        if let labelWidth { label.width = labelWidth }
        label.xPlacement = xPlacement.label
        label.leadingPadding = 2
        control.xPlacement = xPlacement.control
        control.trailingPadding = 2
    }
}
