import AppKit
import UniformTypeIdentifiers
import XCTest
@testable import KaitoFinder

/// アプリ本体と小さな UI の共通化で振る舞いが変わらないことを固定する。
/// メニュー全体の構成・ドロップの受け入れ・巻サイズの解釈・進捗シートの表示を対象にする。
nonisolated final class AppShellTidyTests: XCTestCase {
    // MARK: - メニュー

    /// 項目を「題名 action ショートカット delegate/on」の一行にする。区切り線は「-」、サブメニューは「▸」。
    @MainActor private func describe(_ menu: NSMenu, delegate: AppDelegate) -> [String] {
        menu.items.map { item in
            guard !item.isSeparatorItem else { return "-" }
            var parts = [LocalizationAcceptance.normalizedTitle(item.title)]
            parts.append(item.hasSubmenu ? "▸" : item.action.map(NSStringFromSelector) ?? "nil")
            if !item.keyEquivalent.isEmpty {
                let modifiers: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
                let key = item.keyEquivalent.unicodeScalars.map {
                    (0x21...0x7e).contains($0.value) ? String($0) : "U+" + String($0.value, radix: 16)
                }.joined()
                parts.append(modifiers.filter { item.keyEquivalentModifierMask.contains($0.0) }.map(\.1).joined() + key)
            }
            if item.target === delegate { parts.append("delegate") }
            if item.state == .on { parts.append("on") }
            return parts.joined(separator: " ")
        }
    }

    @MainActor func testMainMenuKeepsEveryItemShortcutTargetAndState() throws {
        preserveApplicationMenus()
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        store.preferences.showsHiddenFiles = true
        store.preferences.keepsFoldersOnTop = false
        let delegate = AppDelegate(preferencesStore: store)
        delegate.mainWindowForTesting = { nil }
        let menu = delegate.makeMenu(bundle: try LocalizationAcceptance.bundle("ja"))
        XCTAssertEqual(menu.items.map(\.title), ["KaitoFinder", "ファイル", "編集", "表示", "移動", "ウインドウ", "ヘルプ"])
        let submenus = try menu.items.map { try XCTUnwrap($0.submenu) }
        XCTAssertEqual(submenus.map(\.title), menu.items.map(\.title))
        XCTAssertEqual(describe(submenus[0], delegate: delegate), [
            "KaitoFinderについて orderFrontStandardAboutPanel:", "-",
            "設定… showPreferences: ⌘, delegate", "アップデートを確認… checkForUpdates: delegate", "-",
            "サービス ▸", "-",
            "KaitoFinderを非表示 hide: ⌘h", "ほかを非表示 hideOtherApplications: ⌥⌘h", "すべてを表示 unhideAllApplications:", "-",
            "KaitoFinderを終了 terminate: ⌘q"
        ])
        XCTAssertEqual(describe(submenus[1], delegate: delegate), [
            "新規アーカイブ… newArchive: ⌘n delegate", "アーカイブを展開… extractArchivesFromMenu: delegate",
            "開く… openDocument: ⌘O", "最近使った項目を開く ▸", "開く openEntry: ⌘o", "クイックルック togglePreviewPanel:",
            "閉じる performClose: ⌘w", "保存 saveArchiveDocument: ⌘s", "別名で保存… saveArchiveAs: ⇧⌘S",
            "最後に保存した状態に戻す revertDocumentToSaved:", "パスワードを設定… setArchivePassword:",
            "パスワードを変更… changeArchivePassword:", "パスワードを削除 removeArchivePassword:", "-",
            "新規フォルダ newFolder: ⇧⌘n", "-", "選択した項目を展開… extractSelected:", "すべて展開… extractAll:"
        ])
        XCTAssertEqual(describe(submenus[2], delegate: delegate), [
            "取り消す undo: ⌘z", "やり直す redo: ⌘Z", "-", "コピー copy: ⌘c", "ペースト paste: ⌘v", "すべてを選択 selectAll: ⌘a",
            "削除 deleteEntries: ⌘U+7f", "名称変更 renameEntry:", "-", "記憶したパスワードをすべて削除 forgetArchivePasswords: delegate"
        ])
        XCTAssertEqual(describe(submenus[3], delegate: delegate), [
            "プレビューを表示 togglePreviewSidebar: ⇧⌘p", "-", "隠しファイルを表示 toggleHiddenFiles: ⇧⌘. delegate on", "-",
            "列 ▸", "フォルダを常に先頭に表示 toggleFoldersOnTop: delegate", "-", "表示オプションを表示 toggleViewOptions: ⌘j delegate"
        ])
        XCTAssertEqual(describe(submenus[4], delegate: delegate), [
            "戻る goBack: ⌘[", "進む goForward: ⌘]", "-", "内包フォルダ goToEnclosingFolder: ⌘U+f700"
        ])
        // ウインドウメニューの末尾には、開いているウインドウを AppKit が足す。
        XCTAssertEqual(Array(describe(submenus[5], delegate: delegate).prefix(5)), [
            "ようこそKaitoFinderへ showWelcome: ⇧⌘1 delegate", "-", "しまう performMiniaturize: ⌘m", "拡大/縮小 performZoom:",
            "すべてを手前に移動 arrangeInFront:"
        ])
        XCTAssertEqual(describe(submenus[6], delegate: delegate), ["KaitoFinderヘルプ showHelp: delegate"])

        let columns = try XCTUnwrap(submenus[3].items[4].submenu)
        XCTAssertEqual(columns.title, "列")
        XCTAssertTrue(columns.delegate === delegate)
        XCTAssertEqual(describe(columns, delegate: delegate),
            ["サイズ", "圧縮サイズ", "変更日", "種類", "圧縮方式", "暗号化", "圧縮率", "CRC-32", "アクセス権", "格納順"]
                .map { $0 + " toggleArchiveColumn: delegate" })
        XCTAssertEqual(columns.items.compactMap { $0.representedObject as? String },
                       ArchiveColumn.allCases.filter { $0 != .name }.map(\.rawValue))
        let recent = try XCTUnwrap(submenus[1].items[3].submenu)
        XCTAssertEqual(recent.title, "最近使った項目を開く")
        XCTAssertEqual(recent.items.last?.title, "メニューを消去")
        XCTAssertEqual(submenus[0].items[5].submenu?.title, "サービス")
        XCTAssertTrue(NSApp.helpMenu === submenus[6])
        // SF Symbol を付ける項目。AppKit が標準の項目へ足す画像は対象にしない。
        for action in [#selector(AppDelegate.newArchive(_:)), #selector(NSDocumentController.openDocument(_:)),
                       #selector(ArchiveWindowController.deleteEntries(_:)), #selector(ArchiveWindowController.togglePreviewSidebar(_:)),
                       #selector(ArchiveWindowController.goBack(_:))] {
            XCTAssertNotNil(try menuItem(action, in: menu).image, NSStringFromSelector(action))
        }
    }

    @MainActor func testOpenItemTargetsTheSharedArchiveDocumentController() throws {
        preserveApplicationMenus()
        XCTAssertTrue(NSDocumentController.shared === AppDelegate.sharedDocumentController)
        let item = try menuItem(#selector(NSDocumentController.openDocument(_:)), in: AppDelegate().makeMenu())
        XCTAssertTrue(item.target === NSDocumentController.shared)
    }

    // MARK: - ドロップの受け入れ

    @MainActor private func dropZone(_ kind: WelcomeDropZoneView.Kind,
                                     drop: @escaping ([URL]) -> Void = { _ in }) -> WelcomeDropZoneView {
        WelcomeDropZoneView(kind: kind,
            archiveTypes: ArchiveBatchExtractionController.archiveContentTypes(bundle: Bundle(for: ArchiveDocument.self)),
            clickAction: {}, dropAction: drop)
    }

    @MainActor func testDropZoneGivesTheSameAnswerAtEveryStageOfADrag() throws {
        let directory = try ArchiveTestDirectory(), root = directory.url
        let archive = root.appendingPathComponent("photos.zip"), volume = root.appendingPathComponent("set.7z.001")
        let text = root.appendingPathComponent("notes.txt"), folder = root.appendingPathComponent("folder.zip")
        for file in [archive, volume, text] { try Data("x".utf8).write(to: file) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let selections: [(urls: [URL], opens: Bool)] = [([archive], true), ([archive, volume], true), ([text], false),
                                                        ([folder], false), ([archive, text], false), ([volume, folder], false)]
        for kind in [WelcomeDropZoneView.Kind.open, .create] {
            for (urls, opens) in selections {
                let label = "\(kind) \(urls.map(\.lastPathComponent))"
                let accepted = kind == .create || opens, operation: NSDragOperation = accepted ? .copy : []
                var dropped: [[URL]] = []
                let zone = dropZone(kind, drop: { dropped.append($0) }), info = TestDraggingInfo(urls: urls)
                defer { info.pasteboard.releaseGlobally() }
                XCTAssertEqual(zone.draggingEntered(info), operation, label)
                for _ in 0..<3 {
                    XCTAssertEqual(zone.draggingUpdated(info), operation, label)
                    XCTAssertEqual(zone.isDragHighlighted, accepted, label)
                }
                XCTAssertEqual(zone.prepareForDragOperation(info), accepted, label)
                XCTAssertTrue(dropped.isEmpty, label)
                XCTAssertEqual(zone.performDragOperation(info), accepted, label)
                XCTAssertEqual(dropped, accepted ? [urls] : [], label)
                XCTAssertFalse(zone.isDragHighlighted, label)
            }
        }
    }

    /// 修飾キーを押すと、同じドラッグの途中でも許される操作が変わる。
    @MainActor func testDropZoneFollowsTheOperationMaskAndAvailabilityDuringOneDrag() throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("photos.zip")
        try Data("x".utf8).write(to: archive)
        var dropped: [[URL]] = [], available = true
        let zone = dropZone(.open, drop: { dropped.append($0) }), info = TestDraggingInfo(urls: [archive])
        defer { info.pasteboard.releaseGlobally() }
        zone.canAcceptDrop = { available }
        XCTAssertEqual(zone.draggingEntered(info), .copy)
        info.draggingSourceOperationMask = .move
        XCTAssertEqual(zone.draggingUpdated(info), [])
        XCTAssertFalse(zone.isDragHighlighted)
        XCTAssertFalse(zone.prepareForDragOperation(info))
        info.draggingSourceOperationMask = [.copy, .move]
        XCTAssertEqual(zone.draggingUpdated(info), .copy)
        XCTAssertTrue(zone.isDragHighlighted)
        available = false
        XCTAssertEqual(zone.draggingUpdated(info), [])
        XCTAssertFalse(zone.prepareForDragOperation(info))
        available = true
        XCTAssertEqual(zone.draggingUpdated(info), .copy)
        info.draggingSourceOperationMask = .move
        XCTAssertFalse(zone.performDragOperation(info))
        XCTAssertTrue(dropped.isEmpty)
        info.draggingSourceOperationMask = .copy
        XCTAssertEqual(zone.draggingEntered(info), .copy)
        XCTAssertTrue(zone.performDragOperation(info))
        XCTAssertEqual(dropped, [[archive]])
    }

    @MainActor func testDropZoneExaminesTheFilesOncePerDrag() throws {
        let directory = try ArchiveTestDirectory(), root = directory.url
        let archive = root.appendingPathComponent("photos.zip"), text = root.appendingPathComponent("notes.txt")
        for file in [archive, text] { try Data("x".utf8).write(to: file) }
        var dropped: [[URL]] = [], available = true
        let counter = ArchiveTestCounter(), zone = dropZone(.open, drop: { dropped.append($0) })
        zone.dropEvaluationCounter = counter
        zone.canAcceptDrop = { available }
        let accepted = TestDraggingInfo(urls: [archive]), rejected = TestDraggingInfo(urls: [text])
        rejected.draggingSequenceNumber = 2
        defer { accepted.pasteboard.releaseGlobally(); rejected.pasteboard.releaseGlobally() }

        XCTAssertEqual(zone.draggingEntered(accepted), .copy)
        for _ in 0..<20 { XCTAssertEqual(zone.draggingUpdated(accepted), .copy) }
        XCTAssertTrue(zone.prepareForDragOperation(accepted))
        XCTAssertTrue(zone.performDragOperation(accepted))
        XCTAssertEqual(dropped, [[archive]])
        XCTAssertEqual(counter.value, 1)

        // 受け入れないという結果も、同じドラッグの間は使い回す。
        XCTAssertEqual(zone.draggingEntered(rejected), [])
        for _ in 0..<20 { XCTAssertEqual(zone.draggingUpdated(rejected), []) }
        XCTAssertFalse(zone.prepareForDragOperation(rejected))
        XCTAssertFalse(zone.performDragOperation(rejected))
        XCTAssertEqual(counter.value, 2)

        // ビューを出たら捨て、入り直したら調べ直す。
        XCTAssertEqual(zone.draggingEntered(accepted), .copy)
        zone.draggingExited(accepted)
        XCTAssertEqual(zone.draggingEntered(accepted), .copy)
        XCTAssertEqual(counter.value, 4)
        // 終了の通知がないまま次のドラッグが来ても、前の結果を使わない。
        XCTAssertEqual(zone.draggingEntered(rejected), [])
        XCTAssertEqual(counter.value, 5)
        zone.draggingEnded(rejected)

        available = false
        XCTAssertEqual(zone.draggingEntered(accepted), [])
        XCTAssertEqual(counter.value, 5)
        available = true
        XCTAssertEqual(zone.draggingUpdated(accepted), .copy)
        XCTAssertEqual(counter.value, 6)
        zone.draggingEnded(accepted)
        XCTAssertEqual(dropped, [[archive]])
    }

    @MainActor func testArchiveContentTypesOfTheApplicationMatchItsInfoPlist() throws {
        let documents = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])
        let identifiers = Set(documents.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }).sorted()
        XCTAssertFalse(identifiers.isEmpty)
        let expected = identifiers.map { UTType($0) ?? UTType(importedAs: $0) }
        for _ in 0..<2 {
            XCTAssertEqual(ArchiveBatchExtractionController.archiveContentTypes(), expected)
            XCTAssertEqual(ArchiveBatchExtractionController.archiveContentTypes(bundle: .main), expected)
        }
        // ほかの bundle には、アプリの一覧を返さない。
        XCTAssertEqual(ArchiveBatchExtractionController.archiveContentTypes(bundle: Bundle(for: AppShellTidyTests.self)), [])
    }

    // MARK: - 巻サイズ

    /// 入力欄の文字列と単位（0 は KB、1 は MB、2 は GB）から得る byte 数。nil は拒否する入力。
    private static var volumeSizes: [(text: String, unit: Int, bytes: UInt64?)] {
        let point = Locale.current.decimalSeparator ?? "."
        return [
            ("64", 0, 65_536), ("63", 0, nil), ("64\(point)5", 0, 66_048), ("63\(point)99", 0, nil),
            ("1", 1, 1_048_576), ("1\(point)5", 1, 1_572_864), ("0\(point)0625", 1, 65_536), ("0\(point)0624", 1, nil),
            ("1", 2, 1_073_741_824), ("0\(point)1", 2, 107_374_182),
            ("8589934591", 2, 9_223_372_035_781_033_984), ("8589934592", 2, nil),
            ("0", 1, nil), ("-64", 0, nil), ("", 1, nil), ("abc", 1, nil), ("nan", 1, nil), ("10 MB", 1, nil),
            ("999999999999999999999999999", 0, nil)
        ]
    }

    /// 共通化する前の ArchiveSplitSaveSheet.volumeSize をそのまま写したもの。書式の細部は言語と地域で変わる。
    private static func referenceVolumeSize(number: String, unit: Int) -> UInt64? {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        guard (0...2).contains(unit), let value = formatter.number(from: number)?.doubleValue, value.isFinite, value > 0 else { return nil }
        let bytes = value * pow(1024, Double(unit + 1))
        guard bytes >= 65_536, bytes < Double(Int64.max) else { return nil }
        return UInt64(bytes)
    }

    @MainActor func testSplitSizeInputsKeepTheirParsingAndErrors() throws {
        let bundle = try LocalizationAcceptance.bundle("ja")
        let controls = ArchiveSaveSplitControls(layout: nil, bundle: bundle), sheet = ArchiveSplitSaveSheet(bundle: bundle)
        XCTAssertEqual(controls.choices.accessibilityIdentifier(), "ArchiveSaveSplit")
        XCTAssertEqual(controls.number.accessibilityIdentifier(), "ArchiveSaveSplitSize")
        XCTAssertEqual(controls.units.accessibilityIdentifier(), "ArchiveSaveSplitUnits")
        for (number, units) in [(controls.number, controls.units), (sheet.number, sheet.units)] {
            XCTAssertEqual(number.stringValue, "10")
            XCTAssertEqual(units.itemTitles, ["KB", "MB", "GB"])
            XCTAssertEqual(units.indexOfSelectedItem, 1)
            XCTAssertFalse(number.isEnabled)
            XCTAssertFalse(units.isEnabled)
            XCTAssertTrue(number.constraints.contains { $0.firstAttribute == .width && $0.relation == .equal && $0.constant == 120 })
            let row = try XCTUnwrap(number.superview as? NSStackView)
            XCTAssertEqual(row.arrangedSubviews, [number, units])
            XCTAssertEqual(row.spacing, 8)
        }
        controls.choices.selectItem(at: controls.choices.numberOfItems - 1); controls.changeChoice(nil)
        sheet.choices.selectItem(at: 3); sheet.choices.sendAction(sheet.choices.action, to: sheet.choices.target)
        XCTAssertTrue(controls.number.isEnabled && controls.units.isEnabled)
        XCTAssertTrue(sheet.number.isEnabled && sheet.units.isEnabled)

        func check(_ text: String, _ unit: Int, _ expected: UInt64?) {
            let label = "\(text) / \(unit)"
            for (number, units) in [(controls.number, controls.units), (sheet.number, sheet.units)] {
                number.stringValue = text
                units.selectItem(at: unit)
            }
            if let expected {
                XCTAssertEqual(try controls.schedule(), .uniform(size: expected), label)
                XCTAssertEqual(try sheet.choice(), .size(expected), label)
            } else {
                XCTAssertThrowsError(try controls.schedule(), label) {
                    XCTAssertEqual(($0 as NSError).domain, KaitoFinderErrorDomain.creation, label)
                    XCTAssertEqual($0.localizedDescription, "64 KB以上のサイズを指定してください。", label)
                }
                XCTAssertThrowsError(try sheet.choice(), label) { XCTAssertEqual($0 as? VolumePublishError, .invalidPlan, label) }
            }
        }
        for (text, unit, bytes) in Self.volumeSizes {
            XCTAssertEqual(Self.referenceVolumeSize(number: text, unit: unit), bytes, "\(text) / \(unit)")
            check(text, unit, bytes)
        }
        for text in [" 64", "64 ", "1,024", "1.024", "1 024", "６４", "+64", "1e3", "1E3", "0x40", "٦٤", "∞", "64%"] {
            for unit in 0...2 { check(text, unit, Self.referenceVolumeSize(number: text, unit: unit)) }
        }
        // 単位の選択がない状態も拒否する。
        check("64", -1, nil)
    }

    @MainActor func testVolumeSizeFieldParsesTheSameInputs() {
        let field = ArchiveVolumeSizeField()
        XCTAssertEqual(try field.value(), 10 * 1_048_576)
        for (text, unit, bytes) in Self.volumeSizes {
            field.number.stringValue = text
            field.units.selectItem(at: unit)
            if let bytes {
                XCTAssertEqual(try field.value(), bytes, "\(text) / \(unit)")
            } else {
                XCTAssertThrowsError(try field.value(), "\(text) / \(unit)") { XCTAssertEqual($0 as? VolumePublishError, .invalidPlan) }
            }
        }
        for enabled in [false, true] {
            field.isEnabled = enabled
            XCTAssertEqual([field.isEnabled, field.number.isEnabled, field.units.isEnabled], [enabled, enabled, enabled])
        }
    }

    @MainActor func testSplitSizeRetryTextUsesTheInjectedLanguage() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.orderFront(nil)
        // アプリの言語がどちらでも、一方は Bundle.main と違う言語になる。
        for (language, expected) in [("ja", "64 KB以上のサイズを指定してください。"), ("en", "Enter a size of at least 64 KB.")] {
            let sheet = ArchiveSplitSaveSheet(bundle: try LocalizationAcceptance.bundle(language))
            sheet.choices.selectItem(at: 3)
            sheet.number.stringValue = "1"; sheet.units.selectItem(at: 0)
            let original = sheet.alert.informativeText
            let task = Task { try await sheet.choose(on: window) }
            try await waitUntil { window.attachedSheet === sheet.alert.window }
            window.endSheet(sheet.alert.window, returnCode: .alertFirstButtonReturn)
            try await waitUntil { sheet.alert.informativeText != original }
            XCTAssertEqual(sheet.alert.informativeText, expected, language)
            task.cancel()
            do { _ = try await task.value; XCTFail("取り消した選択が成功しました") }
            catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            try await waitUntil { window.attachedSheet == nil }
        }
    }

    // MARK: - 進捗シート

    /// 作ったばかりのシートは、前の表示を持たずにすべてを描く。同じ進捗から作ったものと比べる。
    @MainActor private func assertMatchesFreshRendering(_ sheet: ExtractionProgressSheet, bundle: Bundle, _ step: String,
                                                        file: StaticString = #filePath, line: UInt = #line) {
        let fresh = ExtractionProgressSheet(progress: sheet.progress, title: sheet.titleLabel.stringValue, detail: sheet.detail,
                                            bundle: bundle, revealDelay: .seconds(60))
        XCTAssertEqual(sheet.indicator.isIndeterminate, fresh.indicator.isIndeterminate, step, file: file, line: line)
        XCTAssertEqual(sheet.indicator.doubleValue, fresh.indicator.doubleValue, step, file: file, line: line)
        XCTAssertEqual(sheet.statusLabel.stringValue, fresh.statusLabel.stringValue, step, file: file, line: line)
        XCTAssertEqual(sheet.statusLabel.isHidden, fresh.statusLabel.isHidden, step, file: file, line: line)
        XCTAssertEqual(sheet.detailLabel.stringValue, fresh.detailLabel.stringValue, step, file: file, line: line)
        XCTAssertEqual(sheet.detailLabel.isHidden, fresh.detailLabel.isHidden, step, file: file, line: line)
        XCTAssertEqual(sheet.window?.contentView?.bounds.size, fresh.window?.contentView?.bounds.size, step, file: file, line: line)
    }

    @MainActor func testProgressSheetRendersEveryChangeBeforeAndAfterReveal() throws {
        enum Stage: CaseIterable { case unattached, pending, revealed }
        let bundle = try LocalizationAcceptance.bundle("ja")
        for stage in Stage.allCases {
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            let progress = Progress(totalUnitCount: 0)
            let sheet = ExtractionProgressSheet(progress: progress, bundle: bundle, revealDelay: stage == .revealed ? .zero : .seconds(60))
            defer { sheet.finish(); parent.close() }
            switch stage {
            case .unattached: break
            case .pending: sheet.begin(on: parent)
            case .revealed: sheet.beginStandalone()
            }
            XCTAssertEqual(sheet.window?.alphaValue, stage == .revealed ? 1 : 0)
            func step(_ name: String, status: String?, detail: String = "", _ change: () -> Void) {
                change()
                sheet.refresh()
                let label = "\(stage) \(name)"
                XCTAssertEqual(sheet.statusLabel.isHidden, status == nil, label)
                if let status { XCTAssertEqual(sheet.statusLabel.stringValue, status, label) }
                XCTAssertEqual(sheet.detailLabel.stringValue, detail, label)
                if status != nil { XCTAssertEqual(sheet.indicator.doubleValue, progress.fractionCompleted, accuracy: 1e-9, label) }
                assertMatchesFreshRendering(sheet, bundle: bundle, label)
            }
            step("総数が不明", status: nil) {}
            step("総数が決まる", status: "2 / 8項目") { progress.totalUnitCount = 8; progress.completedUnitCount = 2 }
            step("変化なし", status: "2 / 8項目") {}
            step("件数を別に数える", status: "0 / 3項目") {
                progress.setUserInfoObject(3, forKey: .fileTotalCountKey)
                progress.setUserInfoObject(0, forKey: .fileCompletedCountKey)
            }
            // 一つの大きな項目を処理する間は、件数が変わらずに割合だけが進む。
            step("割合だけが進む", status: "0 / 3項目") { progress.completedUnitCount = 5 }
            step("項目名が付く", status: "0 / 3項目", detail: "photo.jpg") { sheet.detail = "photo.jpg" }
            step("件数だけが進む", status: "1 / 3項目", detail: "photo.jpg") { progress.setUserInfoObject(1, forKey: .fileCompletedCountKey) }
            step("項目名が変わる", status: "1 / 3項目", detail: "notes.txt") { sheet.detail = "notes.txt" }
            step("総数が不明に戻る", status: nil, detail: "notes.txt") { progress.totalUnitCount = -1 }
            step("項目名が消える", status: nil) { sheet.detail = "" }
            step("総数が再び決まる", status: "1 / 3項目") { progress.totalUnitCount = 10 }
        }
    }

    @MainActor func testRevealedProgressSheetFollowsProgressAndResumesAfterFinishing() async throws {
        let bundle = try LocalizationAcceptance.bundle("ja")
        let progress = Progress(totalUnitCount: 4)
        let sheet = ExtractionProgressSheet(progress: progress, bundle: bundle, revealDelay: .zero)
        defer { sheet.finish() }
        for completed in [Int64(1), 3] {
            sheet.beginStandalone()
            XCTAssertEqual(sheet.window?.alphaValue, 1)
            // 表示した後は、refresh() を呼ばなくても定期的な更新が追い付く。
            progress.completedUnitCount = completed
            try await waitUntil { sheet.statusLabel.stringValue == "\(completed) / 4項目" }
            XCTAssertEqual(sheet.indicator.doubleValue, Double(completed) / 4)
            // パスワードの入力などで一度閉じ、間に進んだ内容を開き直した時点で表示する。
            sheet.finish()
            progress.completedUnitCount = completed + 1
            sheet.beginStandalone()
            XCTAssertEqual(sheet.statusLabel.stringValue, "\(completed + 1) / 4項目")
            sheet.finish()
        }
    }

    @MainActor func testProgressSheetLeavesUnchangedLabelsAloneUntilForced() throws {
        let bundle = try LocalizationAcceptance.bundle("ja")
        let progress = Progress(totalUnitCount: 4)
        let sheet = ExtractionProgressSheet(progress: progress, detail: "photo.jpg", bundle: bundle, revealDelay: .seconds(60))
        defer { sheet.finish() }
        XCTAssertEqual(sheet.statusLabel.stringValue, "0 / 4項目")
        // 表示を外から書き換え、描き直したところだけが元に戻ることを見る。
        sheet.statusLabel.stringValue = "status"
        sheet.detailLabel.stringValue = "detail"
        sheet.refresh()
        XCTAssertEqual(sheet.statusLabel.stringValue, "status")
        XCTAssertEqual(sheet.detailLabel.stringValue, "detail")
        progress.completedUnitCount = 1
        sheet.refresh()
        XCTAssertEqual(sheet.statusLabel.stringValue, "1 / 4項目")
        XCTAssertEqual(sheet.indicator.doubleValue, 0.25)
        XCTAssertEqual(sheet.detailLabel.stringValue, "detail")
        sheet.refresh(force: true)
        assertMatchesFreshRendering(sheet, bundle: bundle, "force")
    }

    /// 総数も項目名も変わらない「開いています…」のような表示でも、画面に出た時点ですべてを描き直す。
    @MainActor func testUnchangedIndeterminateProgressSheetIsFullyRenderedAtReveal() throws {
        let bundle = try LocalizationAcceptance.bundle("ja")
        for standalone in [true, false] {
            let label = standalone ? "単独のパネル" : "シート"
            let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            parent.isReleasedWhenClosed = false
            let sheet = ExtractionProgressSheet(progress: Progress(totalUnitCount: 0), detail: "photos.zip", bundle: bundle, revealDelay: .zero)
            defer { sheet.finish(); parent.close() }
            // 見える前の表示を外から崩し、進捗を変えずに出す。
            sheet.statusLabel.stringValue = "status"
            sheet.statusLabel.isHidden = false
            sheet.detailLabel.stringValue = "detail"
            sheet.window?.setContentSize(NSSize(width: 420, height: 300))
            if standalone { sheet.beginStandalone() } else { sheet.begin(on: parent) }
            XCTAssertEqual(sheet.window?.alphaValue, 1, label)
            assertMatchesFreshRendering(sheet, bundle: bundle, label)
        }
    }

    /// 棒の状態とアニメーションの開始は、ほかの表示に変化がなくても毎回伝え直す。開始の呼び出し自体は外から
    /// 見えないため、同じ場所で設定する isIndeterminate で確かめる。
    @MainActor func testProgressSheetReappliesTheIndicatorStateOnEveryRefresh() throws {
        for total in [Int64(0), 4] {
            let sheet = ExtractionProgressSheet(progress: Progress(totalUnitCount: total), revealDelay: .zero)
            defer { sheet.finish() }
            sheet.beginStandalone()
            sheet.indicator.isIndeterminate.toggle()
            sheet.refresh()
            XCTAssertEqual(sheet.indicator.isIndeterminate, total == 0, "\(total)")
        }
    }

    @MainActor func testProgressSheetUpdatesPeriodicallyOnlyAfterReveal() async throws {
        let bundle = try LocalizationAcceptance.bundle("ja")
        let parent = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        parent.isReleasedWhenClosed = false
        defer { parent.close() }
        let hidden = ExtractionProgressSheet(progress: Progress(totalUnitCount: 4), bundle: bundle, revealDelay: .seconds(60))
        hidden.begin(on: parent)
        hidden.progress.completedUnitCount = 1
        // 定期的な更新（100 ms ごと）の二回分を待っても、見えないシートは描き直さない。
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(hidden.statusLabel.stringValue, "0 / 4項目")
        hidden.refresh()
        XCTAssertEqual(hidden.statusLabel.stringValue, "1 / 4項目")
        hidden.finish()

        let sheet = ExtractionProgressSheet(progress: Progress(totalUnitCount: 4), bundle: bundle, revealDelay: .milliseconds(50))
        defer { sheet.finish() }
        sheet.begin(on: parent)
        sheet.progress.completedUnitCount = 2
        try await waitUntil { parent.attachedSheet === sheet.window }
        // 最初に見えた時点で、待っている間の進みが反映されている。
        XCTAssertEqual(sheet.statusLabel.stringValue, "2 / 4項目")
        sheet.progress.completedUnitCount = 3
        try await waitUntil { sheet.statusLabel.stringValue == "3 / 4項目" }
    }
}
