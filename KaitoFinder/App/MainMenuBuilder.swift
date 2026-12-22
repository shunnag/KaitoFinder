import AppKit

/// メニューバーを組み立てる。AppDelegate の状態と NSApplication への結び付けは変えず、作ったメニューを返す。
/// 「列」の中身は表示中のアーカイブで変わるため、空のまま返して呼び出し側に任せる。
@MainActor struct MainMenuBuilder {
    struct Menus {
        let menu: NSMenu
        let columns: NSMenu
        // NSApplication が役割ごとに覚えるメニュー。結び付けは呼び出し側が行う。
        let services: NSMenu
        let windows: NSMenu
        let help: NSMenu
    }

    let bundle: Bundle
    let delegate: AppDelegate
    let documentController: ArchiveDocumentController
    let preferences: ArchivePreferences

    func build() -> Menus {
        let menu = NSMenu()
        let appMenu = NSMenu(title: String(localized: "KaitoFinder", bundle: bundle))
        appMenu.addItem(withTitle: String(localized: "KaitoFinderについて", bundle: bundle),
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settings = appMenu.addItem(withTitle: String(localized: "設定…", bundle: bundle),
                                       action: #selector(AppDelegate.showPreferences(_:)), keyEquivalent: ",")
        settings.target = delegate
        let updates = appMenu.addItem(withTitle: String(localized: "アップデートを確認…", bundle: bundle),
                                     action: #selector(AppDelegate.checkForUpdates(_:)), keyEquivalent: "")
        updates.target = delegate
        appMenu.addItem(.separator())
        let services = appMenu.addItem(withTitle: String(localized: "サービス", bundle: bundle), action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: services.title)
        services.submenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "KaitoFinderを非表示", bundle: bundle),
                        action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: String(localized: "ほかを非表示", bundle: bundle),
                                         action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: String(localized: "すべてを表示", bundle: bundle),
                        action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "KaitoFinderを終了", bundle: bundle),
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let fileMenu = NSMenu(title: String(localized: "ファイル", bundle: bundle))
        let create = fileMenu.addItem(withTitle: String(localized: "新規アーカイブ…", bundle: bundle),
                                     action: #selector(AppDelegate.newArchive(_:)), keyEquivalent: "n")
        create.target = delegate
        let extract = fileMenu.addItem(withTitle: String(localized: "アーカイブを展開…", bundle: bundle),
                                      action: #selector(AppDelegate.extractArchivesFromMenu(_:)), keyEquivalent: "")
        extract.target = delegate
        let open = fileMenu.addItem(withTitle: String(localized: "開く…", bundle: bundle),
                                   action: #selector(NSDocumentController.openDocument(_:)), keyEquivalent: "O")
        open.target = documentController
        let recent = fileMenu.addItem(withTitle: String(localized: "最近使った項目を開く", bundle: bundle), action: nil, keyEquivalent: "")
        recent.submenu = makeRecentDocumentsMenu()
        fileMenu.addItem(withTitle: String(localized: "開く", bundle: bundle),
                         action: #selector(ArchiveWindowController.openEntry(_:)), keyEquivalent: "o")
        fileMenu.addItem(withTitle: String(localized: "クイックルック", bundle: bundle),
                         action: #selector(ArchiveWindowController.togglePreviewPanel(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: String(localized: "閉じる", bundle: bundle),
                         action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenu.addItem(withTitle: String(localized: "保存", bundle: bundle),
                         action: #selector(ArchiveDocument.saveArchiveDocument(_:)), keyEquivalent: "s")
        let saveAs = fileMenu.addItem(withTitle: String(localized: "別名で保存…", bundle: bundle),
                                      action: #selector(ArchiveWindowController.saveArchiveAs(_:)), keyEquivalent: "S")
        saveAs.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(withTitle: String(localized: "最後に保存した状態に戻す", bundle: bundle),
                         action: #selector(NSDocument.revertToSaved(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: String(localized: "パスワードを設定…", bundle: bundle),
                         action: #selector(ArchiveWindowController.setArchivePassword(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: String(localized: "パスワードを変更…", bundle: bundle),
                         action: #selector(ArchiveWindowController.changeArchivePassword(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: String(localized: "パスワードを削除", bundle: bundle),
                         action: #selector(ArchiveWindowController.removeArchivePassword(_:)), keyEquivalent: "")
        fileMenu.addItem(.separator())
        let newFolder = fileMenu.addItem(withTitle: String(localized: "新規フォルダ", bundle: bundle),
                                         action: #selector(ArchiveWindowController.newFolder(_:)), keyEquivalent: "n")
        newFolder.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: String(localized: "選択した項目を展開…", bundle: bundle),
                         action: #selector(ArchiveWindowController.extractSelected(_:)), keyEquivalent: "")
        fileMenu.addItem(withTitle: String(localized: "すべて展開…", bundle: bundle),
                         action: #selector(ArchiveWindowController.extractAll(_:)), keyEquivalent: "")
        let editMenu = NSMenu(title: String(localized: "編集", bundle: bundle))
        editMenu.addItem(withTitle: String(localized: "取り消す", bundle: bundle), action: #selector(ArchiveDocument.undo(_:)), keyEquivalent: "z")
        editMenu.addItem(withTitle: String(localized: "やり直す", bundle: bundle), action: #selector(ArchiveDocument.redo(_:)), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "コピー", bundle: bundle),
                         action: #selector(ArchiveWindowController.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "ペースト", bundle: bundle),
                         action: #selector(ArchiveWindowController.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "すべてを選択", bundle: bundle),
                         action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(withTitle: String(localized: "削除", bundle: bundle),
                         action: #selector(ArchiveWindowController.deleteEntries(_:)), keyEquivalent: "\u{7f}")
        editMenu.addItem(withTitle: String(localized: "名称変更", bundle: bundle),
                         action: #selector(ArchiveWindowController.renameEntry(_:)), keyEquivalent: "")
        editMenu.addItem(.separator())
        let forget = editMenu.addItem(withTitle: String(localized: "記憶したパスワードをすべて削除", bundle: bundle),
                                      action: #selector(AppDelegate.forgetArchivePasswords(_:)), keyEquivalent: "")
        // 文書がないときや保管庫が読めないときも、アプリ全体の削除を利用できる。
        forget.target = delegate
        let viewMenu = NSMenu(title: String(localized: "表示", bundle: bundle))
        let preview = viewMenu.addItem(withTitle: String(localized: "プレビューを表示", bundle: bundle),
                                      action: #selector(ArchiveWindowController.togglePreviewSidebar(_:)), keyEquivalent: "p")
        preview.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(.separator())
        let hidden = viewMenu.addItem(withTitle: String(localized: "隠しファイルを表示", bundle: bundle),
                                      action: #selector(AppDelegate.toggleHiddenFiles(_:)), keyEquivalent: ".")
        hidden.keyEquivalentModifierMask = [.command, .shift]
        hidden.target = delegate
        hidden.state = preferences.showsHiddenFiles ? .on : .off
        viewMenu.addItem(.separator())
        let columns = NSMenu(title: String(localized: "列", bundle: bundle))
        viewMenu.addItem(withTitle: columns.title, action: nil, keyEquivalent: "").submenu = columns
        let folders = viewMenu.addItem(withTitle: String(localized: "フォルダを常に先頭に表示", bundle: bundle),
                                      action: #selector(AppDelegate.toggleFoldersOnTop(_:)), keyEquivalent: "")
        folders.target = delegate
        folders.state = preferences.keepsFoldersOnTop ? .on : .off
        viewMenu.addItem(.separator())
        let options = viewMenu.addItem(withTitle: String(localized: "表示オプションを表示", bundle: bundle),
                                      action: #selector(AppDelegate.toggleViewOptions(_:)), keyEquivalent: "j")
        options.target = delegate
        let goMenu = NSMenu(title: String(localized: "移動", table: "GoMenu", bundle: bundle))
        goMenu.addItem(withTitle: String(localized: "戻る", bundle: bundle),
                       action: #selector(ArchiveWindowController.goBack(_:)), keyEquivalent: "[")
        goMenu.addItem(withTitle: String(localized: "進む", bundle: bundle),
                       action: #selector(ArchiveWindowController.goForward(_:)), keyEquivalent: "]")
        goMenu.addItem(.separator())
        goMenu.addItem(withTitle: String(localized: "内包フォルダ", bundle: bundle),
                       action: #selector(ArchiveWindowController.goToEnclosingFolder(_:)), keyEquivalent: "\u{f700}")
        let windowMenu = NSMenu(title: String(localized: "ウインドウ", bundle: bundle))
        let welcome = windowMenu.addItem(withTitle: String(localized: "ようこそKaitoFinderへ", bundle: bundle),
                                        action: #selector(AppDelegate.showWelcome(_:)), keyEquivalent: "1")
        welcome.keyEquivalentModifierMask = [.command, .shift]
        welcome.target = delegate
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: String(localized: "しまう", bundle: bundle),
                           action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: String(localized: "拡大/縮小", bundle: bundle),
                           action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenu.addItem(withTitle: String(localized: "すべてを手前に移動", bundle: bundle),
                           action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        let helpMenu = NSMenu(title: String(localized: "ヘルプ", bundle: bundle))
        let help = helpMenu.addItem(withTitle: String(localized: "KaitoFinderヘルプ", bundle: bundle),
                                    action: #selector(AppDelegate.showHelp(_:)), keyEquivalent: "")
        help.target = delegate
        ArchiveMenuSymbols.apply(to: fileMenu)
        ArchiveMenuSymbols.apply(to: editMenu)
        ArchiveMenuSymbols.apply(to: viewMenu)
        ArchiveMenuSymbols.apply(to: goMenu)
        for submenu in [appMenu, fileMenu, editMenu, viewMenu, goMenu, windowMenu, helpMenu] {
            let item = NSMenuItem(title: submenu.title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.addItem(item)
        }
        return Menus(menu: menu, columns: columns, services: servicesMenu, windows: windowMenu, help: helpMenu)
    }

    private func makeRecentDocumentsMenu() -> NSMenu {
        // タイトルと「メニューを消去」だけでは履歴メニューとして認識されない。
        // Xcode 標準の recentDocuments 接続を nib から読み込み、履歴の更新・再オープンを
        // NSDocumentController に任せる。リソースの所在と言語選択の bundle は分ける。
        var objects: NSArray?
        guard let nib = NSNib(nibNamed: "RecentDocumentsMenu", bundle: Bundle(for: AppDelegate.self)),
              nib.instantiate(withOwner: nil, topLevelObjects: &objects),
              let menu = objects?.compactMap({ $0 as? NSMenu }).first,
              let clear = menu.items.first(where: { $0.action == #selector(NSDocumentController.clearRecentDocuments(_:)) }) else {
            preconditionFailure("RecentDocumentsMenu.nib is missing or invalid")
        }
        menu.title = String(localized: "最近使った項目を開く", bundle: bundle)
        clear.title = String(localized: "メニューを消去", bundle: bundle)
        return menu
    }
}
