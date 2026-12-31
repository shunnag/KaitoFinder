import AppKit

/// 書庫ウインドウの表示部品を整え、配置する。部品は ArchiveWindowController が持ち続け、一覧の操作やメニューの接続も controller が行う。
/// 自動保存の復元や toolbar の構築は設定した順に影響されるので、controller は各段階を宣言の順に呼ぶ。
struct ArchiveWindowLayout {
    let bundle: Bundle
    let outlineView: ArchiveOutlineView
    let searchItem: NSSearchToolbarItem
    let pathControl: NSPathControl
    let statusBar: NSTextField
    let capabilityNotice: NSTextField
    let renameValidationNotice: NSTextField
    let lockedPlaceholder: ArchiveLockedPlaceholderView
    let listLoadingIndicator: NSProgressIndicator
    let previewSplitController: NSSplitViewController
    let previewSplitItem: NSSplitViewItem
    private var searchField: NSSearchField { searchItem.searchField }

    func configure(_ window: NSWindow, delegate: any NSWindowDelegate) {
        window.minSize = NSSize(width: 600, height: 300)
        window.center()
        window.setFrameAutosaveName(ArchiveWindowController.frameAutosaveName)
        window.delegate = delegate
        window.autorecalculatesKeyViewLoop = true
        window.initialFirstResponder = outlineView
        window.tabbingIdentifier = "KaitoFinder.archive"
        window.tabbingMode = .automatic
        window.tab.accessoryView = ArchiveTabSpringLoading(window: window)
    }

    /// 一覧の見た目を整え、一覧を載せる scroll view を返す。一覧は、列と接続を整えた後に controller が載せる。
    func makeListScrollView() -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = true
        outlineView.style = .fullWidth
        outlineView.usesAlternatingRowBackgroundColors = true
        outlineView.allowsMultipleSelection = true
        outlineView.columnAutoresizingStyle = .noColumnAutoresizing
        outlineView.rowSizeStyle = .default
        return scrollView
    }

    /// 列の目録から表の列を作る。並べ順の既定と、列の幅・表示の自動保存もここで決める。
    func configureColumns() {
        for definition in ArchiveColumn.allCases {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(definition.rawValue))
            column.title = definition.title(bundle: bundle)
            column.width = definition.width
            column.minWidth = 60
            column.resizingMask = [.userResizingMask]
            column.sortDescriptorPrototype = NSSortDescriptor(key: definition.rawValue, ascending: true)
            // 保存データにない追加列だけが既定値を使い、既存列は後で AppKit が復元する。
            column.isHidden = definition.hiddenByDefault
            if definition.hiddenByDefault && definition.isNumeric { column.headerCell.alignment = .right }
            outlineView.addTableColumn(column)
            if definition == .name { outlineView.outlineTableColumn = column }
        }
        outlineView.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        outlineView.autosaveName = ArchiveWindowController.columnsAutosaveName
        outlineView.autosaveTableColumns = true
        outlineView.outlineTableColumn?.isHidden = false
    }

    /// 名称変更の検査結果と、書庫の編集の可否を並べる領域。
    func makeFooter() -> NSStackView {
        let footer = NSStackView(views: [renameValidationNotice, capabilityNotice])
        footer.identifier = NSUserInterfaceItemIdentifier("archive.footer")
        footer.orientation = .vertical
        footer.alignment = .leading
        // ラベルの整列用余白もスタックの表示領域に収める。
        footer.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        capabilityNotice.identifier = NSUserInterfaceItemIdentifier("archive.capability-notice")
        capabilityNotice.textColor = .secondaryLabelColor
        capabilityNotice.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        capabilityNotice.isHidden = true
        renameValidationNotice.textColor = .systemRed
        renameValidationNotice.isHidden = true
        return footer
    }

    func configureSearch(target: AnyObject, action: Selector) {
        searchItem.label = ArchiveToolbarItem.search.label(bundle: bundle)
        searchItem.paletteLabel = searchItem.label
        searchItem.toolTip = searchItem.label
        searchItem.isBordered = true
        searchItem.target = target
        searchField.placeholderString = String(localized: "検索", bundle: bundle)
        searchField.setAccessibilityLabel(String(localized: "検索", bundle: bundle))
        searchField.target = target
        searchField.action = action
        searchField.sendsSearchStringImmediately = false
        searchField.sendsWholeSearchString = false
    }

    func installToolbar(on window: NSWindow, delegate: any NSToolbarDelegate) {
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier(ArchiveWindowController.toolbarAutosaveName))
        toolbar.delegate = delegate
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.toolbarStyle = .unified
    }

    func configurePathControl(target: AnyObject, action: Selector) {
        pathControl.pathStyle = .standard
        pathControl.isEditable = false
        pathControl.target = target
        pathControl.action = action
    }

    /// 一覧とプレビューの分割表示、パスバー、注意書き、ステータスバーを上から順に並べる。
    func makeContentController(list scrollView: NSScrollView, footer: NSStackView) -> NSViewController {
        let content = NSView()
        statusBar.identifier = NSUserInterfaceItemIdentifier("archive.status")
        statusBar.alignment = .center
        statusBar.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusBar.textColor = .secondaryLabelColor
        statusBar.setContentHuggingPriority(.required, for: .vertical)
        pathControl.setContentHuggingPriority(.required, for: .vertical)
        footer.setHuggingPriority(.required, for: .vertical)
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        pathControl.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        let listController = NSViewController()
        listController.view = scrollView
        let listItem = NSSplitViewItem(viewController: listController)
        listItem.minimumThickness = 280
        previewSplitItem.minimumThickness = 260
        previewSplitItem.maximumThickness = 520
        previewSplitItem.canCollapse = true
        previewSplitItem.canCollapseFromWindowResize = false
        // 一覧より幅を保ちつつ、ユーザーの divider drag の優先度を超えない。
        previewSplitItem.holdingPriority = NSLayoutConstraint.Priority(251)
        previewSplitItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        previewSplitItem.isCollapsed = true
        previewSplitController.splitView.isVertical = true
        previewSplitController.splitView.dividerStyle = .thin
        previewSplitController.addSplitViewItem(listItem)
        previewSplitController.addSplitViewItem(previewSplitItem)
        let splitView = previewSplitController.view
        splitView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(splitView)
        content.addSubview(separator)
        content.addSubview(lockedPlaceholder)
        content.addSubview(footer)
        content.addSubview(statusBar)
        content.addSubview(listLoadingIndicator)
        content.addSubview(pathControl)
        NSLayoutConstraint.activate([
            splitView.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            splitView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            splitView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            splitView.bottomAnchor.constraint(equalTo: separator.topAnchor),
            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1),
            separator.bottomAnchor.constraint(equalTo: pathControl.topAnchor, constant: -4),
            pathControl.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            pathControl.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            pathControl.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -6),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: statusBar.topAnchor, constant: -6),
            statusBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 38),
            statusBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -38),
            statusBar.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -6),
            listLoadingIndicator.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            listLoadingIndicator.centerYAnchor.constraint(equalTo: statusBar.centerYAnchor),
            listLoadingIndicator.widthAnchor.constraint(equalToConstant: 16),
            listLoadingIndicator.heightAnchor.constraint(equalToConstant: 16),
            lockedPlaceholder.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            lockedPlaceholder.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            lockedPlaceholder.topAnchor.constraint(equalTo: content.safeAreaLayoutGuide.topAnchor),
            lockedPlaceholder.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor)
        ])
        let contentController = NSViewController()
        contentController.view = content
        contentController.addChild(previewSplitController)
        return contentController
    }
}
