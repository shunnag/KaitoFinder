import AppKit
import UniformTypeIdentifiers

/// 項目の文脈メニューにある「このアプリケーションで開く」。
extension ArchiveWindowController {
    @objc func openWithEntry(_ sender: Any?) {
        guard let application = (sender as? NSMenuItem)?.representedObject as? URL else { return }
        openSelection(application: application)
    }

    /// メニューを開く直前に、選択した先頭の項目を開けるアプリケーションを並べる。
    func updateOpenWithMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let items = readableSelection(), let item = items.first, let materialization else { return }
        // 既知のファイル種別（UTType）は一時展開せず LaunchServices へ直接照会し、大容量・ソリッド項目の不要な展開を避ける。
        if let node = selectedNodes.first, !node.isDirectory {
            let type = kindResolver.kind(for: node).type
            if !type.isDynamic && type != .data {
                let applications = NSWorkspace.shared.urlsForApplications(toOpen: type)
                if !applications.isEmpty {
                    populateOpenWithMenu(menu, applications: applications)
                    return
                }
            }
        }
        // 未知・動的種別だけ実体を作って URL ベースで handler を照会する。
        let loading = menu.addItem(withTitle: String(localized: "アプリケーションを調べています…", bundle: bundle), action: nil, keyEquivalent: "")
        loading.isEnabled = false
        closePreview()
        materialization.setSelection([item])
        materialization.display(index: 0) { [weak self, weak menu] item in
            guard let self, let menu, let url = item.previewItemURL else { return }
            self.populateOpenWithMenu(menu, applications: NSWorkspace.shared.urlsForApplications(toOpen: url))
        }
    }

    private func populateOpenWithMenu(_ menu: NSMenu, applications: [URL]) {
        menu.removeAllItems()
        let sorted = applications.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        for application in sorted {
            let action = menu.addItem(withTitle: FileManager.default.displayName(atPath: application.path),
                action: #selector(openWithEntry(_:)), keyEquivalent: "")
            action.target = self
            action.representedObject = application
        }
        if sorted.isEmpty {
            menu.addItem(withTitle: String(localized: "対応するアプリケーションが見つかりません", bundle: bundle), action: nil, keyEquivalent: "")
        }
    }
}
