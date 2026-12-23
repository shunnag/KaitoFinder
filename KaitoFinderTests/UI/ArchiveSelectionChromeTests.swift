import AppKit
import GyoshukuKit
import KaitoKit
import XCTest
@testable import KaitoFinder

/// 選択に連動する表示（ArchiveWindowController のパスバー・ステータスバー・プレビューサイドバー・項目を開けない理由）と、
/// フォルダを離れるときに覚える表示状態を、結果を使い回さない参照実装と比べる。
/// 参照実装は、書庫全体と選択全体を毎回調べていた元の計算をテストの中に写したもの。
nonisolated final class ArchiveSelectionChromeTests: XCTestCase {
    // MARK: - 参照実装

    @MainActor private func selection(in controller: ArchiveWindowController) -> [EntryNode] {
        let view = controller.outlineView
        return view.selectedRowIndexes.compactMap { view.item(atRow: $0) as? EntryNode }
    }

    private func ancestors(of node: EntryNode) -> [EntryNode] {
        Array(sequence(first: node) { $0.parent }.dropFirst())
    }

    @MainActor private func referenceStatus(_ controller: ArchiveWindowController, root: EntryNode, showsHiddenFiles: Bool) -> String {
        let selected = selection(in: controller)
        let roots = selected.filter { node in
            !ancestors(of: node).contains { ancestor in selected.contains { $0 === ancestor } }
        }
        let size = roots.reduce(UInt64?(0)) { total, node in
            guard let total, let bytes = node.size else { return nil }
            let sum = total.addingReportingOverflow(bytes)
            return sum.overflow ? nil : sum.partialValue
        }
        let filter = EntryTreeFilter(root: root, query: controller.filterQuery, showsHiddenFiles: showsHiddenFiles)
        return ArchiveStatusBarText.text(totalCount: filter.totalCount, totalSize: filter.totalSize,
            filteredCount: controller.filterQuery.isEmpty ? nil : filter.matchingCount,
            selectedCount: selected.count, selectedSize: size)
    }

    @MainActor private func referenceRefusal(_ controller: ArchiveWindowController, session: ArchiveSession, skippingDirectories: Bool) -> String? {
        for node in selection(in: controller) where !skippingDirectories || !node.isDirectory {
            let capability = EntryReadCapability(entry: node.entry, isDirectory: node.isDirectory, format: session.format)
            if !capability.canOpen { return capability.reason }
        }
        return nil
    }

    /// 元の captureViewState と同じく、表示中のフォルダに関係なく書庫の全フォルダの開閉を AppKit に照会する。
    @MainActor private func expandedPaths(_ controller: ArchiveWindowController, root: EntryNode) -> Set<String> {
        Set(root.directoryNodes.filter { controller.outlineView.isItemExpanded($0) }.map(\.path))
    }

    /// 遅延描画される複数解像度の画像を、16 pt / 2x の画素で比べる。
    @MainActor private func pixels(_ image: NSImage?) throws -> Data {
        let image = try XCTUnwrap(image)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 32, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 128, bitsPerPixel: 32))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(CGRect(x: 0, y: 0, width: 32, height: 32))
        context.cgContext.scaleBy(x: 2, y: 2)
        image.draw(in: NSRect(x: 0, y: 0, width: 16, height: 16), from: .zero, operation: .copy, fraction: 1,
                   respectFlipped: false, hints: [.interpolation: NSImageInterpolation.high])
        return Data(bytes: try XCTUnwrap(bitmap.bitmapData), count: bitmap.bytesPerRow * bitmap.pixelsHigh)
    }

    @MainActor private func assertBars(_ controller: ArchiveWindowController, root: EntryNode, archive: URL, showsHiddenFiles: Bool,
                                       _ step: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let displayed = controller.filterQuery.isEmpty
            ? try XCTUnwrap(root.nodes(at: controller.currentFolderPath).first(where: \.isDirectory), step, file: file, line: line) : root
        let node = selection(in: controller).first ?? displayed
        let chain = node === root ? [] : ([node] + ancestors(of: node)).reversed().filter { $0 !== root }
        let items = controller.pathControl.pathItems
        XCTAssertEqual(items.map(\.title), [archive.lastPathComponent] + chain.map(\.name), step, file: file, line: line)
        XCTAssertNil(items.first?.representedObject, step, file: file, line: line)
        XCTAssertEqual(items.dropFirst().map { ($0.representedObject as? EntryNode).map(ObjectIdentifier.init) },
                       chain.map { ObjectIdentifier($0) }, step, file: file, line: line)
        XCTAssertEqual(try pixels(items.first?.image), try pixels(NSWorkspace.shared.icon(forFile: archive.path)), step, file: file, line: line)
        for (item, node) in zip(items.dropFirst(), chain) {
            XCTAssertEqual(try pixels(item.image), try pixels(controller.kindResolver.icon(for: node)), step, file: file, line: line)
        }
        XCTAssertEqual(controller.statusBar.stringValue, referenceStatus(controller, root: root, showsHiddenFiles: showsHiddenFiles),
                       step, file: file, line: line)
    }

    // MARK: - パスバーとステータスバー

    @MainActor func testBarsMatchTheReferenceAfterSelectionSortNavigationSearchAndRedisplay() async throws {
        let (fixture, controller) = try await folderNavigationInterface()
        fixture.store.preferences.keepsFoldersOnTop = false
        let session = try XCTUnwrap(fixture.document.session), view = controller.outlineView
        let entries = await session.entries()
        var root = EntryNode.tree(from: entries), archive = fixture.archive
        func check(_ step: String, line: UInt = #line) throws {
            try assertBars(controller, root: root, archive: archive, showsHiddenFiles: fixture.store.preferences.showsHiddenFiles,
                           step, line: line)
        }
        func folder(_ path: String) throws -> EntryNode { try XCTUnwrap(root.nodes(at: path).first(where: \.isDirectory)) }

        controller.display(root, session: session)
        try check("表示")
        for paths in [["a"], ["e.txt"], [], ["a", "e.txt"]] {
            try controller.select(paths: paths)
            try check("選択 \(paths)")
        }
        // 二行を選んだまま並べ替えると、行番号の集合は変わらず、先頭の項目だけが入れ替わる。
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<2))
        for (ascending, first) in [(false, "e.txt"), (true, "a")] {
            view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: ascending)]
            XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<2))
            XCTAssertEqual(controller.pathControl.pathItems.last?.title, first)
            try check("並べ替え \(ascending)")
        }
        view.expandItem(try folder("a"))
        try check("選択より上の展開")
        try controller.select(paths: ["a", "a/d.txt"])
        try check("親と子の選択")
        view.collapseItem(try folder("a"))
        try check("選択した子を隠す折りたたみ")

        try controller.select(paths: ["a"])
        XCTAssertTrue(controller.navigate(to: try folder("a"), history: .push))
        try check("フォルダに入る")
        try controller.select(paths: ["a/b"])
        XCTAssertTrue(controller.navigate(to: try folder("a/b"), history: .push))
        try check("さらに入る")
        XCTAssertTrue(controller.navigate(to: try folder("a/b"), history: .push))
        try check("同じフォルダへの移動")
        for (step, action) in [("戻る", controller.goBack), ("もう一度戻る", controller.goBack), ("進む", controller.goForward),
                               ("内包フォルダ", controller.goToEnclosingFolder)] {
            action(nil)
            try check(step)
        }
        controller.goBack(nil)
        XCTAssertEqual(controller.currentFolderPath, "a")
        controller.selectPathItem(controller.pathControl.pathItems[0])
        try check("パスバーで先頭へ移動")

        for query in ["c", "txt", "missing", ""] {
            controller.setFilterQuery(query)
            try check("検索 \(query)")
            if !query.isEmpty, view.numberOfRows > 0 {
                view.selectRowIndexes(IndexSet(integer: view.numberOfRows - 1), byExtendingSelection: false)
                try check("検索結果の選択 \(query)")
            }
        }
        for shown in [true, false] {
            fixture.store.preferences.showsHiddenFiles = shown
            try check("隠しファイル \(shown)")
        }

        try controller.select(paths: ["e.txt"])
        root = EntryNode.tree(from: entries)
        controller.display(root, session: session)
        XCTAssertEqual(selection(in: controller).map(\.path), ["e.txt"])
        try check("同じ内容の再表示")
        controller.setFilterQuery("txt")
        root = EntryNode.tree(from: entries.filter { $0.name != "e.txt" })
        controller.display(root, session: session)
        try check("検索中に選択した項目が消える再表示")
        controller.setFilterQuery("")
        try check("再表示後の検索解除")
        XCTAssertTrue(controller.navigate(to: try folder("a"), history: .push))
        root = EntryNode.tree(from: entries.filter { $0.name == "e.txt" })
        controller.display(root, session: session)
        XCTAssertEqual(controller.currentFolderPath, "")
        try check("現在のフォルダが消える再表示")

        // 別の書庫の session へ切り替わると、先頭の項目も切り替わる。
        let other = try DeferredSaveFixture(format: .sevenZip, behavior: .immediate)
        closeDocumentAfterTest(other.document, controller: nil, retaining: other)
        let otherSession = try XCTUnwrap(other.document.session)
        root = EntryNode.tree(from: await otherSession.entries())
        archive = other.archive
        controller.display(root, session: otherSession)
        XCTAssertNotEqual(other.archive.lastPathComponent, fixture.archive.lastPathComponent)
        try check("別の書庫の表示")
    }

    @MainActor func testStatusSizeOfUnknownOverflowingAndNestedSelections() throws {
        let defaults = try ArchivePreferencesTestDefaults()
        let store = ArchivePreferencesStore(defaults: defaults.defaults)
        let controller = ArchiveWindowController(preferencesStore: store), view = controller.outlineView
        defer { controller.close() }
        let root = EntryNode.tree(from: [
            archiveColumnEntry("folder/nested/inside.txt", index: 0, size: 7), archiveColumnEntry("folder/beside.txt", index: 1, size: 11),
            archiveColumnEntry("huge", index: 2, size: .max), archiveColumnEntry("unknown", index: 3, size: nil),
            archiveColumnEntry("zero", index: 4, size: 0)
        ])
        controller.display(root)
        view.expandItem(nil, expandChildren: true)
        for paths in [["huge"], ["unknown"], ["zero"], ["huge", "zero"], ["huge", "folder"], ["unknown", "folder"],
                      ["folder", "folder/nested", "folder/nested/inside.txt"], ["folder/nested/inside.txt", "folder/beside.txt"], []] {
            try controller.select(paths: paths)
            XCTAssertEqual(controller.statusBar.stringValue, referenceStatus(controller, root: root, showsHiddenFiles: false), "\(paths)")
        }
        // 書庫を伴わない一覧では、先頭の項目は一般名のままになる。
        XCTAssertEqual(controller.pathControl.pathItems.map(\.title), [String(localized: "アーカイブ")])
        XCTAssertEqual(try pixels(controller.pathControl.pathItems.first?.image), try pixels(NSWorkspace.shared.icon(for: .archive)))
    }

    @MainActor func testBarsFollowEveryMoveOfTheOpenArchive() async throws {
        let (fixture, controller) = try await folderNavigationInterface()
        let session = try XCTUnwrap(fixture.document.session)
        let root = EntryNode.tree(from: await session.entries())
        controller.display(root, session: session)
        try controller.select(paths: ["a", "e.txt"])
        let nested = fixture.directory.url.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        var current = fixture.archive
        // 名前だけ、場所だけ、両方の変更に続けて、元の場所へ戻す。
        for target in [fixture.directory.url.appendingPathComponent("renamed.txt"), nested.appendingPathComponent("renamed.txt"),
                       nested.appendingPathComponent("moved.zip"), fixture.archive] {
            try FileManager.default.moveItem(at: current, to: target)
            try await fixture.document.synchronizeDeferredLocation(to: target)
            XCTAssertEqual(session.sourceURL, target)
            try assertBars(controller, root: root, archive: target, showsHiddenFiles: false, "移動 \(target.lastPathComponent)")
            try controller.select(paths: ["e.txt"])
            try assertBars(controller, root: root, archive: target, showsHiddenFiles: false, "移動後の選択 \(target.lastPathComponent)")
            try controller.select(paths: ["a", "e.txt"])
            current = target
        }
    }

    @MainActor func testPreviewSidebarFollowsTheSelectionAfterEveryProgrammaticRestore() async throws {
        let (fixture, controller) = try await folderNavigationInterface()
        let session = try XCTUnwrap(fixture.document.session)
        let entries = await session.entries()
        var root = EntryNode.tree(from: entries)
        controller.display(root, session: session, materializationController: fixture.document.materializationController())
        controller.togglePreviewSidebar(nil)
        XCTAssertTrue(controller.showsPreviewSidebar)
        func check(_ step: String, line: UInt = #line) {
            let selected = selection(in: controller)
            XCTAssertEqual(controller.previewSidebar.nameLabel.toolTip, selected.count == 1 ? selected[0].path : nil, step, line: line)
            XCTAssertEqual(controller.previewSidebar.selectedItem == nil, selected.count != 1, step, line: line)
        }
        func folder(_ path: String) throws -> EntryNode { try XCTUnwrap(root.nodes(at: path).first(where: \.isDirectory)) }
        for paths in [["a"], ["a", "e.txt"], [], ["e.txt"]] {
            try controller.select(paths: paths)
            check("選択 \(paths)")
        }
        root = EntryNode.tree(from: entries)
        controller.display(root, session: session, materializationController: fixture.document.materializationController())
        XCTAssertEqual(selection(in: controller).map(\.path), ["e.txt"])
        check("選択が残る再表示")
        controller.setFilterQuery("e")
        check("検索")
        controller.setFilterQuery("")
        check("検索解除")
        XCTAssertTrue(controller.navigate(to: try folder("a"), history: .push))
        check("フォルダに入る")
        controller.goBack(nil)
        XCTAssertEqual(selection(in: controller).map(\.path), ["e.txt"])
        check("戻る")
        controller.goForward(nil)
        controller.goToEnclosingFolder(nil)
        XCTAssertEqual(selection(in: controller).map(\.path), ["a"])
        check("内包フォルダ")
        let moved = fixture.directory.url.appendingPathComponent("moved.zip")
        try FileManager.default.moveItem(at: fixture.archive, to: moved)
        try await fixture.document.synchronizeDeferredLocation(to: moved)
        check("書庫の移動")
    }

    // MARK: - 項目を開けない理由

    @MainActor func testOpenRefusalMatchesTheReferenceWheneverTheSelectedRowsChange() async throws {
        let fixture = try DeferredSaveFixture(behavior: .immediate)
        let other = try DeferredSaveFixture(format: .sevenZip, behavior: .immediate)
        closeDocumentAfterTest(fixture.document, controller: nil, retaining: fixture)
        closeDocumentAfterTest(other.document, controller: nil, retaining: other)
        fixture.store.preferences.folderOpening = .enter
        fixture.store.preferences.keepsFoldersOnTop = false
        let controller = ArchiveWindowController(preferencesStore: fixture.store), view = controller.outlineView
        defer { controller.close() }
        view.autosaveTableColumns = false
        view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        let zip = try XCTUnwrap(fixture.document.session), sevenZip = try XCTUnwrap(other.document.session)
        var session = zip
        let quickLook = try XCTUnwrap(controller.window?.toolbar?.items.first { $0.itemIdentifier.rawValue == "quickLook" })
        func display(_ entries: [ArchiveEntry]) -> EntryNode {
            let root = EntryNode.tree(from: entries)
            controller.display(root, session: session)
            return root
        }
        func check(_ expected: EntryReadCapability.Refusal?, _ step: String, line: UInt = #line) {
            XCTAssertEqual(controller.selectionOpenRefusal(), expected?.message(), step, line: line)
            // 続けて調べた二度目も、選択を調べ直した結果と同じ値を返す。
            for _ in 0..<2 {
                for (action, skipping) in [(#selector(ArchiveWindowController.openEntry(_:)), true),
                                           (#selector(ArchiveWindowController.openWithEntry(_:)), false),
                                           (#selector(ArchiveWindowController.togglePreviewPanel(_:)), false)] {
                    let reason = referenceRefusal(controller, session: session, skippingDirectories: skipping)
                    XCTAssertEqual(controller.selectionOpenRefusal(skippingDirectories: skipping), reason, step, line: line)
                    let item = NSMenuItem(title: "", action: action, keyEquivalent: "")
                    XCTAssertEqual(controller.validateMenuItem(item), view.numberOfSelectedRows > 0 && reason == nil, step, line: line)
                    XCTAssertEqual(item.toolTip, reason, step, line: line)
                }
                let reason = referenceRefusal(controller, session: session, skippingDirectories: false)
                XCTAssertEqual(controller.validateToolbarItem(quickLook), view.numberOfSelectedRows > 0 && reason == nil, step, line: line)
                XCTAssertEqual(quickLook.toolTip, reason ?? quickLook.label, step, line: line)
            }
        }

        let link = archiveColumnEntry("a-link", index: 0, kind: .symlink, method: "stored")
        let partial = archiveColumnEntry("b-partial", index: 1, method: "stored", incomplete: true)
        _ = display([link, partial])
        check(nil, "選択なし")
        view.selectAll(nil)
        check(.linkOrSpecial, "すべて選択")
        // 選択行の番号は変わらず、先に見つかる理由だけが並べ替えで入れ替わる。
        view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<2))
        check(.incomplete, "降順")
        view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        check(.linkOrSpecial, "昇順")
        try controller.select(paths: ["b-partial"])
        check(.incomplete, "選択の変更")
        view.deselectAll(nil)
        check(nil, "選択の解除")

        // 再表示では選択行の番号も項目のパスも変わらず、内容だけが変わる。
        try controller.select(paths: ["a-link"])
        check(.linkOrSpecial, "再表示の前")
        let readable = [archiveColumnEntry("a-link", index: 0, method: "deflate"), archiveColumnEntry("b-partial", index: 1, method: "deflate")]
        _ = display(readable)
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(integer: 0))
        check(nil, "読める項目での再表示")
        _ = display([link, partial])
        check(.linkOrSpecial, "読めない項目での再表示")
        _ = display(readable)
        check(nil, "session の切り替えの前")
        session = sevenZip
        _ = display(readable)
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(integer: 0))
        check(.unsupportedMethod("deflate"), "7z の session への切り替え")
        session = zip
        _ = display(readable)
        check(nil, "ZIP の session への切り替え")

        let root = display([link, archiveColumnEntry("b/0-inside", index: 1, method: "stored"),
                            archiveColumnEntry("b/1-link", index: 2, kind: .symlink, method: "stored"),
                            archiveColumnEntry(".0-hidden", index: 3, method: "stored")])
        let folder = try XCTUnwrap(root.nodes(at: "b").first)
        try controller.select(paths: ["a-link"])
        check(.linkOrSpecial, "検索の前")
        controller.setFilterQuery("0-inside")
        check(nil, "選択が隠れる検索")
        view.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        check(.directory, "検索結果のフォルダ")
        view.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        check(nil, "検索結果のファイル")
        controller.setFilterQuery("")
        check(.linkOrSpecial, "検索解除で戻る選択")
        fixture.store.preferences.showsHiddenFiles = true
        check(.linkOrSpecial, "隠しファイルの表示")
        try controller.select(paths: [".0-hidden"])
        check(nil, "隠しファイルの選択")
        fixture.store.preferences.showsHiddenFiles = false
        check(nil, "隠しファイルの非表示")

        try controller.select(paths: ["a-link", "b"])
        check(.linkOrSpecial, "リンクとフォルダ")
        fixture.store.preferences.keepsFoldersOnTop = true
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<2))
        check(.directory, "フォルダを先頭に表示")
        fixture.store.preferences.keepsFoldersOnTop = false
        check(.linkOrSpecial, "フォルダを混ぜて表示")

        view.expandItem(folder)
        try controller.select(paths: ["b/1-link"])
        check(.linkOrSpecial, "フォルダの中のリンク")
        view.collapseItem(folder)
        check(selection(in: controller).isEmpty ? nil : .directory, "折りたたみで隠れる選択")
        view.expandItem(folder)
        try controller.select(paths: ["b/0-inside"])
        check(nil, "フォルダの中のファイル")
        try controller.select(paths: ["a-link"])
        check(.linkOrSpecial, "移動の前")
        XCTAssertTrue(controller.navigate(to: folder, history: .push))
        check(nil, "フォルダへの移動")
        view.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        check(nil, "移動先の先頭")
        controller.goBack(nil)
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(integer: 0))
        check(.linkOrSpecial, "戻った先の先頭")
        controller.displayLocked()
        XCTAssertNil(controller.selectionOpenRefusal())
        XCTAssertNil(controller.selectionOpenRefusal(skippingDirectories: true))
    }

    /// 並べ替え・移動・再表示の後の表示は、AppKit が選択の通知を送るかどうかに頼らない。
    @MainActor func testBarsAndOpenRefusalDoNotDependOnSelectionNotifications() async throws {
        let (fixture, controller) = try await folderNavigationInterface()
        fixture.store.preferences.keepsFoldersOnTop = false
        let session = try XCTUnwrap(fixture.document.session), view = controller.outlineView
        let delegate = try XCTUnwrap(view.delegate)
        defer { view.delegate = delegate }
        let link = archiveColumnEntry("a-link", index: 0, kind: .symlink, method: "stored")
        let partial = archiveColumnEntry("b-partial", index: 1, method: "stored", incomplete: true)
        var root = EntryNode.tree(from: [link, partial, archiveColumnEntry("c/0-inside", index: 2, method: "stored")])
        func check(_ expected: EntryReadCapability.Refusal?, _ step: String, line: UInt = #line) throws {
            try assertBars(controller, root: root, archive: fixture.archive, showsHiddenFiles: false, step, line: line)
            XCTAssertEqual(controller.selectionOpenRefusal(), expected?.message(), step, line: line)
            XCTAssertEqual(controller.selectionOpenRefusal(), referenceRefusal(controller, session: session, skippingDirectories: false),
                           step, line: line)
        }
        controller.display(root, session: session)
        view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        view.selectRowIndexes(IndexSet(0..<3), byExtendingSelection: false)
        try check(.linkOrSpecial, "すべて選択")

        // 選択の通知は delegate に届く。外しておくと、通知が送られない場合と同じになる。
        view.delegate = nil
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<3))
        view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<3))
        try check(.directory, "降順")
        view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<3))
        try check(.linkOrSpecial, "昇順")

        let folder = try XCTUnwrap(root.nodes(at: "c").first)
        XCTAssertTrue(controller.navigate(to: folder, selecting: folder.children.first, history: .push))
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(integer: 0))
        try check(nil, "項目を選択する移動")
        controller.goBack(nil)
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<3))
        try check(.linkOrSpecial, "戻る")

        root = EntryNode.tree(from: [archiveColumnEntry("a-link", index: 0, method: "stored"), partial,
                                     archiveColumnEntry("c/0-inside", index: 2, method: "stored")])
        controller.display(root, session: session)
        XCTAssertEqual(view.selectedRowIndexes, IndexSet(0..<3))
        try check(.incomplete, "再表示")
    }

    // MARK: - フォルダごとに覚える表示状態

    @MainActor func testRememberedFolderStateMatchesAScanOfTheWholeArchive() throws {
        let defaults = try ArchivePreferencesTestDefaults()
        let store = ArchivePreferencesStore(defaults: defaults.defaults)
        store.preferences.folderOpening = .enter
        let controller = ArchiveWindowController(preferencesStore: store), view = controller.outlineView
        defer { controller.close() }
        view.autosaveTableColumns = false
        let paths = ["a/b/c/one.txt", "a/b/c/deep/two.txt", "a/b/d/three.txt", "a/bc/four.txt", "a/bc/deep/five.txt", "a/b.txt",
                     "other/p/x/six.txt", "other/q/seven.txt", ".hidden/h/eight.txt", "a/.secret/s/nine.txt", "top.txt"]
        let root = EntryNode.tree(from: paths.enumerated().map { archiveColumnEntry($1, index: $0) })
        controller.display(root)
        func folder(_ path: String) throws -> EntryNode { try XCTUnwrap(root.nodes(at: path).first(where: \.isDirectory), path) }
        func expand(_ paths: [String]) throws { for path in paths { view.expandItem(try folder(path)) } }
        /// 移動の直前に書庫全体を調べた結果と、移動が覚えた状態を比べる。hidden は非表示のあいだ持ち越す展開状態。
        func leave(for path: String? = nil, hidden: Set<String> = [], _ step: String, line: UInt = #line) throws {
            let from = controller.currentFolderPath, selected = selection(in: controller)
            let expanded = expandedPaths(controller, root: root).union(hidden)
            let top = view.item(atRow: view.rows(in: view.visibleRect).location) as? EntryNode
            if let path { XCTAssertTrue(controller.navigate(to: try folder(path), history: .push), step, line: line) }
            else { controller.goBack(nil) }
            let state = try XCTUnwrap(controller.folderViewStates[from], step, line: line)
            XCTAssertEqual(state.expandedPaths, expanded, step, line: line)
            XCTAssertEqual(state.collapsedPaths, [], step, line: line)
            XCTAssertEqual(state.selectedPaths, Set(selected.map(\.path)), step, line: line)
            XCTAssertEqual(state.selectedEntryIndices, Set(selected.compactMap { $0.entry?.index }), step, line: line)
            XCTAssertEqual(state.selectedPendingIDs, [], step, line: line)
            XCTAssertEqual(state.topPath, top?.path, step, line: line)
        }

        try expand(["a", "a/b", "a/b/c", "a/bc", "other", "other/p", "other/p/x"])
        // 閉じた親の中に、開いたままのフォルダを残す。
        view.collapseItem(try folder("other/p"))
        view.collapseItem(try folder("a/b"))
        try controller.select(paths: ["a/bc", "top.txt"])
        XCTAssertTrue(expandedPaths(controller, root: root).isSuperset(of: ["a", "a/bc", "other"]))
        try leave(for: "a/b", "先頭から a/b へ")
        // 閉じた親の中に残した a/b/c の開閉は、移動先でも AppKit が覚えていることがある。表示中のフォルダの外は開いたことにならない。
        XCTAssertTrue(expandedPaths(controller, root: root).isSubset(of: ["a/b/c"]))
        try expand(["a/b/c", "a/b/c/deep"])
        try controller.select(paths: ["a/b/c/one.txt"])
        XCTAssertEqual(expandedPaths(controller, root: root), ["a/b/c", "a/b/c/deep"])
        try leave(for: "a/bc", "a/b から名前の前方だけが一致する a/bc へ")
        XCTAssertEqual(expandedPaths(controller, root: root), [])
        try expand(["a/bc/deep"])
        try leave("a/bc から戻る")
        XCTAssertEqual(controller.currentFolderPath, "a/b")
        XCTAssertEqual(expandedPaths(controller, root: root), ["a/b/c", "a/b/c/deep"])
        XCTAssertEqual(selection(in: controller).map(\.path), ["a/b/c/one.txt"])
        view.collapseItem(try folder("a/b/c"))
        try leave("a/b から戻る")
        XCTAssertEqual(controller.currentFolderPath, "")
        XCTAssertEqual(Set(selection(in: controller).map(\.path)), ["a/bc", "top.txt"])
        try leave(for: "a/b", "先頭に復元した状態")
        try leave(for: "a/b/c/deep", "中にフォルダのないフォルダへ")
        try leave(for: "other/p", "フォルダのない場所から")
        try leave(for: "", "何も開かないまま先頭へ")

        // 隠しファイルを消しても、隠れたフォルダの展開は持ち越す。持ち越すのは最後に調べた場所の分だけ。
        store.preferences.showsHiddenFiles = true
        try expand([".hidden", ".hidden/h", "a", "a/.secret"])
        store.preferences.showsHiddenFiles = false
        try leave(for: "a", hidden: [".hidden", ".hidden/h", "a/.secret"], "先頭の隠れた展開")
        try expand(["a/b"])
        store.preferences.showsHiddenFiles = true
        try expand(["a/.secret", "a/.secret/s"])
        store.preferences.showsHiddenFiles = false
        XCTAssertFalse(controller.displayedPaths.contains("a/.secret"))
        try leave(for: "other", hidden: ["a/.secret", "a/.secret/s"], "フォルダの中の隠れた展開")
        controller.goBack(nil)
        store.preferences.showsHiddenFiles = true
        XCTAssertTrue(view.isItemExpanded(try folder("a/.secret/s")))
        try leave(for: "a/b", "隠しファイルを表示したまま移動")
    }

    @MainActor func testSearchStateKeepsCollapsedFoldersAcrossRedisplay() throws {
        let defaults = try ArchivePreferencesTestDefaults()
        let store = ArchivePreferencesStore(defaults: defaults.defaults)
        store.preferences.folderOpening = .enter
        let controller = ArchiveWindowController(preferencesStore: store), view = controller.outlineView
        defer { controller.close() }
        view.autosaveTableColumns = false
        let entries = ["a/b/one.txt", "a/bc/two.txt", "other/p/three.txt", "other/q/four.txt"].enumerated().map { archiveColumnEntry($1, index: $0) }
        var root = EntryNode.tree(from: entries)
        controller.display(root)
        XCTAssertTrue(controller.navigate(to: try XCTUnwrap(root.nodes(at: "a").first), history: .push))
        // 検索は現在のフォルダに関係なく書庫全体を対象にする。閉じたフォルダは現在のフォルダの外にもある。
        controller.setFilterQuery("txt")
        for path in ["other/q", "a/b", "other"] { view.collapseItem(try XCTUnwrap(root.nodes(at: path).first)) }
        for generation in 1...2 as ClosedRange<UInt64> {
            root = EntryNode.tree(from: entries)
            controller.display(root, generation: generation)
            XCTAssertEqual(controller.displayedPaths, ["a", "a/b", "a/bc", "a/bc/two.txt", "other"])
            XCTAssertEqual(expandedPaths(controller, root: root).intersection(controller.displayedPaths), ["a", "a/bc"])
        }
        controller.setFilterQuery("")
        XCTAssertEqual(controller.currentFolderPath, "a")
        XCTAssertEqual(controller.displayedPaths, ["a/b", "a/bc"])
        controller.setFilterQuery("t")
        XCTAssertEqual(controller.displayedPaths.count, root.nodeCount, "新しい検索語はすべてのフォルダを開く")
    }

    // MARK: - 失敗の報告

    @MainActor func testFailureAlertTextsForEveryKind() throws {
        let bundle = try LocalizationAcceptance.bundle("ja")
        let alerts = [
            (ArchiveWindowController.makeEditFailureAlert("理由。", bundle: bundle), "項目を変更できませんでした"),
            (ArchiveWindowController.makeEditFailureAlert("理由。", published: true, bundle: bundle), "項目を変更しましたが、アーカイブを読み直せませんでした"),
            (ArchiveWindowController.makeImportFailureAlert("理由。", bundle: bundle), "項目を追加できませんでした"),
            (ArchiveWindowController.makeImportFailureAlert("理由。", added: true, bundle: bundle), "項目を追加しましたが、アーカイブを読み直せませんでした"),
            (ArchiveWindowController.makeFailureAlert("理由。", bundle: bundle), "項目を展開できませんでした"),
            (ArchiveWindowController.makeFailureAlert("理由。", title: "項目を開けませんでした", bundle: bundle), "項目を開けませんでした")
        ]
        for (alert, title) in alerts {
            XCTAssertEqual(alert.messageText, title)
            XCTAssertEqual(alert.informativeText, "理由。", title)
            XCTAssertEqual(alert.alertStyle, .warning, title)
        }
    }
}
