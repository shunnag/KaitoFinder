import AppKit
import Synchronization
import QuickLookThumbnailing
import XCTest
@testable import KaitoFinder

nonisolated final class DeferredSaveUITests: XCTestCase {
    @MainActor private func interface(_ fixture: DeferredSaveFixture) async throws -> ArchiveWindowController {
        let controller = ArchiveWindowController(preferencesStore: fixture.store)
        fixture.document.addWindowController(controller)
        let session = try XCTUnwrap(fixture.document.session)
        controller.display(EntryNode.tree(from: try await fixture.document.projectedEntries()), session: session)
        return controller
    }

    @MainActor func testSheetCancellationReachesDeferredSaveTaskBeforePublication() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate()
        defer { gate.release(); document.close() }
        let controller = try await interface(fixture), cancelled = Mutex(false)
        _ = try await document.createFolder(in: "", baseName: "pending", progress: Progress())
        document.deferredWillPublish = {
            gate.pauseOnce()
            cancelled.withLock { $0 = Task.isCancelled }
            try Task.checkCancellation()
        }
        var completionError: Error?
        document.save(to: fixture.archive, ofType: "public.data", for: .saveOperation) { completionError = $0 }
        let task = try XCTUnwrap(document.deferredSaveTask), sheet = try XCTUnwrap(document.deferredSaveSheet)
        XCTAssertNil(controller.window?.attachedSheet)
        XCTAssertTrue(controller.operationInFlight)
        XCTAssertEqual(sheet.window?.alphaValue, 0)
        try await scenarioWait { gate.isEntered }
        sheet.cancelExtraction(nil)
        try await scenarioWait { task.isCancelled }
        gate.release()
        do { try await task.value; XCTFail("Cancelled save succeeded") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertTrue(cancelled.withLock { $0 })
        XCTAssertEqual((completionError as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual(try Data(contentsOf: fixture.archive), fixture.original)
        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertEqual(document.pendingChanges.createdFolders.map(\.path), ["pending/"])
        XCTAssertNil(controller.failureAlert)
        XCTAssertNil(controller.window?.attachedSheet)
    }

    @MainActor func testSheetCancellationAfterDeferredPublicationIsIgnored() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate()
        defer { gate.release(); document.close() }
        let controller = try await interface(fixture), cancelled = Mutex(false)
        _ = try await document.createFolder(in: "", baseName: "saved", progress: Progress())
        document.deferredWillReload = {
            gate.pauseOnce()
            cancelled.withLock { $0 = Task.isCancelled }
        }
        let saving = Task { try await fixture.save() }
        try await scenarioWait { gate.isEntered }
        let task = try XCTUnwrap(document.deferredSaveTask), sheet = try XCTUnwrap(document.deferredSaveSheet)
        sheet.cancelExtraction(nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(sheet.progress.isCancelled)
        XCTAssertFalse(task.isCancelled)
        sheet.progress.cancel()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(task.isCancelled)
        gate.release()
        try await saving.value
        XCTAssertFalse(cancelled.withLock { $0 })
        XCTAssertFalse(document.isDocumentEdited)
        XCTAssertTrue(try DeferredSaveFixture.inventory(fixture.archive).keys.contains("saved/"))
        XCTAssertNil(controller.failureAlert)
    }

    @MainActor func testPendingFolderSelectionSurvivesAdditionAndUndoRedo() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        let controller = try await interface(fixture)
        for name in ["F1", "F2"] { _ = try await document.createFolder(in: "", baseName: name, progress: Progress()) }
        let view = controller.outlineView
        let folder = try XCTUnwrap((0..<view.numberOfRows).compactMap { view.item(atRow: $0) as? EntryNode }.first { $0.path == "F2" })
        let id = try XCTUnwrap(folder.entry?.pendingID), index = try XCTUnwrap(folder.entry?.index)
        view.selectRowIndexes(IndexSet(integer: view.row(forItem: folder)), byExtendingSelection: false)
        _ = try await document.append(urls: [fixture.file("added.txt")], to: "", progress: Progress())
        XCTAssertNotEqual(controller.selectedNodes.first?.entry?.index, index)
        for undo in [true, false, true, false] {
            XCTAssertEqual(controller.selectedNodes.map(\.path), ["F2"])
            XCTAssertEqual(controller.selectedNodes.first?.entry?.pendingID, id)
            if undo { document.undo(nil) } else { document.redo(nil) }
            await document.undoTask?.value
        }
        XCTAssertEqual(controller.selectedNodes.map(\.path), ["F2"])
        XCTAssertEqual(controller.selectedNodes.first?.entry?.pendingID, id)
        controller.deleteEntries(nil)
        await controller.extractionTask?.value
        XCTAssertEqual(document.pendingChanges.createdFolders.map(\.path), ["F1/"])
        XCTAssertEqual(try Data(contentsOf: fixture.archive), fixture.original)
    }

    @MainActor func testUndoShrinksExpandedPendingTreeWithoutLosingSurvivingSelection() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        let controller = try await interface(fixture), view = controller.outlineView
        for (parent, name) in [("", "pending"), ("pending", "nested"), ("pending/nested", "leaf")] {
            _ = try await document.createFolder(in: parent, baseName: name, progress: Progress())
        }
        view.expandItem(nil, expandChildren: true)
        XCTAssertEqual(view.numberOfRows, 7)
        let selected = try XCTUnwrap((0..<view.numberOfRows).compactMap { view.item(atRow: $0) as? EntryNode }
            .first { $0.path == "folder/child.txt" })
        view.selectRowIndexes(IndexSet(integer: view.row(forItem: selected)), byExtendingSelection: false)
        for count in [6, 5, 4] {
            document.undo(nil)
            let undo = try XCTUnwrap(document.undoTask)
            await undo.value
            XCTAssertNil(document.undoFailure)
            XCTAssertEqual(view.numberOfRows, count)
            XCTAssertEqual(controller.selectedNodes.map(\.path), ["folder/child.txt"])
        }
        XCTAssertTrue(document.pendingChanges.isEmpty)
        XCTAssertEqual(Set((0..<view.numberOfRows).compactMap { (view.item(atRow: $0) as? EntryNode)?.path }),
                       ["a.txt", "b.txt", "folder", "folder/child.txt"])
        for count in [5, 6, 7] {
            document.redo(nil)
            let redo = try XCTUnwrap(document.undoTask)
            await redo.value
            XCTAssertNil(document.undoFailure)
            view.expandItem(nil, expandChildren: true)
            XCTAssertEqual(view.numberOfRows, count)
            XCTAssertEqual(controller.selectedNodes.map(\.path), ["folder/child.txt"])
        }
        XCTAssertEqual(try Data(contentsOf: fixture.archive), fixture.original)
    }

    @MainActor func testExternalChangePromptStopsUnrevealedProgress() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        let controller = try await interface(fixture), window = try XCTUnwrap(controller.window)
        _ = try await document.createFolder(in: "", baseName: "pending", progress: Progress())
        try fixture.original.write(to: fixture.archive, options: .atomic)
        controller.newFolder(nil)
        let task = try XCTUnwrap(controller.extractionTask), sheet = try XCTUnwrap(controller.editProgressSheet)
        XCTAssertEqual(sheet.window?.alphaValue, 0)
        try await scenarioWait { window.attachedSheet != nil && window.attachedSheet !== sheet.window }
        let alert = try XCTUnwrap(window.attachedSheet)
        try await Task.sleep(for: ArchiveProgressTiming.revealDelay)
        XCTAssertEqual(sheet.window?.alphaValue, 0)
        XCTAssertTrue(window.attachedSheet === alert)
        window.endSheet(alert, returnCode: .alertFirstButtonReturn)
        await task.value
        XCTAssertEqual(document.pendingChanges.createdFolders.map(\.path), ["pending/"])
        XCTAssertNil(controller.failureAlert)
    }

    @MainActor func testMenusAreVisibleInOrderAndEnabledOnlyForIdleEditedDeferredDocument() async throws {
        preserveApplicationMenus()
        let fixture = try DeferredSaveFixture(), immediate = try DeferredSaveFixture(behavior: .immediate)
        defer { fixture.document.close(); immediate.document.close() }
        let menu = AppDelegate().makeMenu()
        let file = try XCTUnwrap(menu.items.compactMap(\.submenu).first { submenu in
            submenu.items.contains { $0.action == #selector(ArchiveDocument.saveArchiveDocument(_:)) }
        })
        let save = try XCTUnwrap(file.items.first { $0.action == #selector(ArchiveDocument.saveArchiveDocument(_:)) })
        let saveAs = try XCTUnwrap(file.items.first { $0.action == #selector(ArchiveWindowController.saveArchiveAs(_:)) })
        let revert = try XCTUnwrap(file.items.first { $0.action == #selector(NSDocument.revertToSaved(_:)) })
        XCTAssertEqual(file.index(of: save) + 1, file.index(of: saveAs))
        XCTAssertEqual(file.index(of: saveAs) + 1, file.index(of: revert))
        XCTAssertEqual(save.keyEquivalent, "s")
        XCTAssertEqual(save.keyEquivalentModifierMask, [.command])
        XCTAssertNil(save.target)
        XCTAssertFalse(file.items.contains { $0.action == #selector(NSDocument.save(_:)) })
        XCTAssertFalse(save.isHidden)
        XCTAssertFalse(revert.isHidden)
        XCTAssertFalse(fixture.document.validateUserInterfaceItem(save))
        _ = try await fixture.document.createFolder(in: "", progress: Progress())
        XCTAssertTrue(fixture.document.validateUserInterfaceItem(save))
        XCTAssertTrue(fixture.document.validateUserInterfaceItem(revert))
        XCTAssertFalse(immediate.document.validateUserInterfaceItem(save))
        XCTAssertFalse(immediate.document.validateUserInterfaceItem(revert))
    }

    @MainActor func testMenuAndNativeSaveEntrypointsPublishPendingChanges() async throws {
        let routes: [(String, (ArchiveDocument) -> Void)] = [
            ("File Save", { document in
                XCTAssertTrue(NSApp.sendAction(#selector(ArchiveDocument.saveArchiveDocument(_:)), to: document, from: nil))
            }),
            ("Native Save", { document in
                XCTAssertTrue(NSApp.sendAction(#selector(NSDocument.save(_:)), to: document, from: nil))
            }),
            // NSDocument's close/quit prompts use this native save entry point.
            ("Native delegate Save", { $0.save(withDelegate: nil, didSave: nil, contextInfo: nil) })
        ]
        for (route, startSave) in routes {
            let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate()
            defer { gate.release(); document.close() }
            let items = [#selector(ArchiveDocument.saveArchiveDocument(_:)), #selector(NSDocument.save(_:)),
                         #selector(NSDocument.revertToSaved(_:))].map {
                NSMenuItem(title: "", action: $0, keyEquivalent: "")
            }
            _ = try await document.append(urls: [fixture.file("added.txt", contents: "pending bytes")],
                                          to: "", progress: Progress())
            for item in items { XCTAssertTrue(document.validateUserInterfaceItem(item), route) }
            document.deferredWillPublish = { gate.pauseOnce() }
            startSave(document)
            try await scenarioWait { gate.isEntered }
            let saving = try XCTUnwrap(document.deferredSaveTask, route)
            for item in items { XCTAssertFalse(document.validateUserInterfaceItem(item), route) }
            XCTAssertEqual(try Data(contentsOf: fixture.archive), fixture.original, route)
            gate.release()
            try await saving.value
            XCTAssertEqual(try DeferredSaveFixture.contents(fixture.archive)["added.txt"], Data("pending bytes".utf8), route)
            XCTAssertTrue(document.pendingChanges.isEmpty, route)
            XCTAssertFalse(document.isDocumentEdited, route)
            XCTAssertNil(document.deferredSaveTask, route)
            for item in items { XCTAssertFalse(document.validateUserInterfaceItem(item), route) }
            document.close()
            for item in items { XCTAssertFalse(document.validateUserInterfaceItem(item), route) }
            document.saveArchiveDocument(nil)
            XCTAssertNil(document.deferredSaveTask, route)
        }
    }

    @MainActor func testCompressedTarNoticeRefreshesWhenPreferencesChange() async throws {
        let fixture = try DeferredSaveFixture(format: .tarGzip), document = fixture.document
        defer { document.close() }
        let controller = ArchiveWindowController(preferencesStore: fixture.store)
        document.addWindowController(controller)
        controller.display(EntryNode.tree(from: try await document.projectedEntries()), session: document.session)
        XCTAssertEqual(controller.capabilityNotice.stringValue, "")
        fixture.store.preferences.additionPosition = .beginning
        XCTAssertEqual(controller.capabilityNotice.stringValue, String(localized: "保存するとアーカイブ全体を再圧縮します"))
        fixture.store.preferences.additionPosition = .end
        XCTAssertEqual(controller.capabilityNotice.stringValue, "")
        fixture.store.preferences.tarCarriedOwnerIDs = .reset
        XCTAssertEqual(controller.capabilityNotice.stringValue, String(localized: "保存するとアーカイブ全体を再圧縮します"))
        fixture.store.preferences.tarCarriedOwnerIDs = .keep
        XCTAssertEqual(controller.capabilityNotice.stringValue, "")
    }

    @MainActor func testExternalCompressedTarNoticeDisappearsAfterFirstSave() async throws {
        let directory = try ArchiveTestDirectory()
        let archive = try CompressedTarFixture.compress(CompressedTarFixture.externalBytes, in: directory, format: .tarGzip)
        let defaults = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: defaults.defaults)
        store.preferences.saveBehavior = .onSave
        let document = ArchiveDocument(undoStack: ArchiveUndoStack(), preferencesStore: store)
        defer { document.close() }
        try document.read(from: archive, ofType: "public.data")
        document.fileURL = archive; document.fileType = "public.data"
        document.fileModificationDate = try FileManager.default.attributesOfItem(atPath: archive.path)[.modificationDate] as? Date
        let controller = ArchiveWindowController(preferencesStore: store)
        document.addWindowController(controller)
        controller.display(EntryNode.tree(from: try await document.projectedEntries()), session: document.session)
        XCTAssertEqual(controller.capabilityNotice.stringValue, String(localized: "最初の保存でアーカイブ全体を再圧縮します"))
        _ = try await document.createFolder(in: "", baseName: "new", progress: Progress())
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            document.save(to: archive, ofType: "public.data", for: .saveOperation) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        XCTAssertEqual(controller.capabilityNotice.stringValue, "")
        withExtendedLifetime((directory, defaults)) {}
    }

    @MainActor func testProjectionRefreshesNoticeAndEnablesPendingExtractionActions() async throws {
        let fixture = try DeferredSaveFixture(format: .tarGzip), document = fixture.document
        defer { document.close() }
        let controller = ArchiveWindowController(preferencesStore: fixture.store)
        document.addWindowController(controller)
        let session = try XCTUnwrap(document.session)
        controller.display(EntryNode.tree(from: try await document.projectedEntries()), session: session)
        XCTAssertEqual(controller.capabilityNotice.stringValue, "")
        _ = try await document.append(urls: [fixture.file("added")], to: "", progress: Progress())
        XCTAssertTrue(controller.capabilityNotice.stringValue.contains(String(localized: "未保存の変更\(1)件")))
        let entry = try XCTUnwrap((0..<controller.outlineView.numberOfRows).compactMap { controller.outlineView.item(atRow: $0) as? EntryNode }.first { $0.name == "added" })
        let row = controller.outlineView.row(forItem: entry)
        XCTAssertGreaterThanOrEqual(row, 0)
        controller.outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        for selector in [#selector(ArchiveWindowController.copy(_:)), #selector(ArchiveWindowController.openEntry(_:)),
                         #selector(ArchiveWindowController.openWithEntry(_:)), #selector(ArchiveWindowController.togglePreviewPanel(_:)),
                         #selector(ArchiveWindowController.extractSelected(_:)), #selector(ArchiveWindowController.extractAll(_:))] {
            XCTAssertTrue(controller.validateMenuItem(NSMenuItem(title: "", action: selector, keyEquivalent: "")))
        }
        XCTAssertNil(controller.thumbnailProvider?.thumbnail(for: entry))
        controller.deleteEntries(nil)
        XCTAssertNil(controller.deletionConfirmation)
        await controller.extractionTask?.value
        XCTAssertTrue(document.pendingChanges.isEmpty)
        XCTAssertTrue(controller.capabilityNotice.stringValue.contains(String(localized: "未保存の変更\(0)件")))
        try await fixture.save()
        XCTAssertEqual(controller.capabilityNotice.stringValue, "")
    }

    @MainActor func testPendingSidebarOpenWithMenuAndDragCarryCurrentOriginAndBytes() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        let source = try fixture.file("added.txt", contents: "staged preview")
        // 登録された UTType のない拡張子は、「このアプリケーションで開く」の一覧を作るために実体化する。
        let unknown = try fixture.file("added.kfunknown", contents: "staged unknown")
        _ = try await document.append(urls: [source, unknown], to: "", progress: Progress())
        try Data("changed source".utf8).write(to: source)
        try Data("changed unknown".utf8).write(to: unknown)
        let session = try XCTUnwrap(document.session), controller = ArchiveWindowController(preferencesStore: fixture.store)
        document.addWindowController(controller)
        let materialization = try XCTUnwrap(document.materializationController())
        controller.display(EntryNode.tree(from: try await document.projectedEntries()), session: session,
                           materializationController: materialization)
        let row = try XCTUnwrap((0..<controller.outlineView.numberOfRows).first {
            (controller.outlineView.item(atRow: $0) as? EntryNode)?.name == "added.txt"
        })
        controller.outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        let node = try XCTUnwrap(controller.outlineView.item(atRow: row) as? EntryNode)
        let provider = try XCTUnwrap(controller.outlineView(controller.outlineView, pasteboardWriterForItem: node) as? NSFilePromiseProvider)
        let delegate = try XCTUnwrap(provider.delegate as? ArchiveFilePromise)
        XCTAssertEqual(delegate.payload.revision, document.pendingChanges.revision)
        XCTAssertEqual(delegate.payload.origin, .pending(try XCTUnwrap(node.entry?.pendingID)))
        let promised = fixture.directory.url.appendingPathComponent("promised.txt")
        let failure: (any Error)? = await withCheckedContinuation { continuation in
            delegate.filePromiseProvider(provider, writePromiseTo: promised) { @Sendable error in
                continuation.resume(returning: error)
            }
        }
        XCTAssertNil(failure)
        XCTAssertEqual(try Data(contentsOf: promised), Data("staged preview".utf8))
        controller.togglePreviewSidebar(nil)
        try await scenarioWait { controller.previewSidebar.state == .ready }
        let sidebarURL = try XCTUnwrap(controller.previewSidebar.selectedItem?.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: sidebarURL), Data("staged preview".utf8))
        let openWith = try XCTUnwrap(controller.outlineView.menu?.items.first {
            $0.action == #selector(ArchiveWindowController.openWithEntry(_:))
        }?.submenu)
        // 既知の UTType は一時コピーを作らずにアプリ一覧を組み立てる（LaunchServices が handler を返す環境だけ）。
        if !NSWorkspace.shared.urlsForApplications(toOpen: controller.kindResolver.kind(for: node).type).isEmpty {
            controller.menuNeedsUpdate(openWith)
            XCTAssertNil(materialization.task)
            XCTAssertTrue(openWith.items.contains { $0.action == #selector(ArchiveWindowController.openWithEntry(_:)) })
        }
        // 未知の種類は、コントローラーが選択から実体化した一時コピーで照会する。外部のアプリは起動しない。
        let unknownRow = try XCTUnwrap((0..<controller.outlineView.numberOfRows).first {
            (controller.outlineView.item(atRow: $0) as? EntryNode)?.name == "added.kfunknown"
        })
        controller.outlineView.selectRowIndexes(IndexSet(integer: unknownRow), byExtendingSelection: false)
        let unknownNode = try XCTUnwrap(controller.outlineView.item(atRow: unknownRow) as? EntryNode)
        XCTAssertTrue(controller.kindResolver.kind(for: unknownNode).type.isDynamic)
        controller.menuNeedsUpdate(openWith)
        let loading = try XCTUnwrap(openWith.items.first)
        XCTAssertEqual(openWith.items.count, 1)
        XCTAssertFalse(loading.isEnabled)
        await materialization.task?.value
        let item = try XCTUnwrap(materialization.item(at: 0)), openURL = try XCTUnwrap(item.previewItemURL)
        // Open With の実体は、保存前の追加の origin と現在の revision を持ち、追加時に退避した内容を運ぶ。
        XCTAssertEqual(item.payload.path, "added.kfunknown")
        XCTAssertEqual(item.payload.origin, .pending(try XCTUnwrap(unknownNode.entry?.pendingID)))
        XCTAssertEqual(item.payload.revision, document.pendingChanges.revision)
        XCTAssertEqual(try Data(contentsOf: openURL), Data("staged unknown".utf8))
        XCTAssertTrue(ArchiveTemporaryCopy.contains(openURL))
        try await scenarioWait { !openWith.items.contains { $0 === loading } }
        XCTAssertFalse(openWith.items.isEmpty)
        let revision = item.payload.revision
        _ = try await document.rename(fixture.node("added.txt"), to: "renamed.txt", progress: Progress())
        let fresh = try XCTUnwrap(document.materializationController())
        XCTAssertFalse(fresh === materialization)
        XCTAssertNil(fresh.cachedItem(for: item.payload))
        XCTAssertNotEqual(document.pendingChanges.revision, revision)
        await materialization.close().value
        XCTAssertFalse(FileManager.default.fileExists(atPath: openURL.path))
    }

    @MainActor func testPendingThumbnailCacheAndLateResultsAreInvalidatedByRevision() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        let source = try fixture.file("image.png", contents: "old image")
        _ = try await document.append(urls: [source], to: "", progress: Progress())
        let session = try XCTUnwrap(document.session), node = try await fixture.node("image.png")
        let worker = EntryMaterializer(session: session,
            temporaryDirectory: .init(root: fixture.directory.url.appendingPathComponent("thumbnails")))
        let cached = ArchiveThumbnailProvider(materializer: worker, session: session, generation: document.generation) { url, _ in
            XCTAssertEqual(try Data(contentsOf: url), Data("old image".utf8))
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        _ = cached.thumbnail(for: node)
        try await scenarioWait { cached.isIdle }
        XCTAssertNotNil(cached.cachedThumbnail(for: node))
        var release: CheckedContinuation<NSImage, Never>?
        let late = ArchiveThumbnailProvider(materializer: worker, session: session, generation: document.generation) { url, _ in
            XCTAssertEqual(try Data(contentsOf: url), Data("old image".utf8))
            return await withCheckedContinuation { release = $0 }
        }
        defer { release?.resume(returning: NSImage()); release = nil }
        _ = late.thumbnail(for: node)
        try await scenarioWait { release != nil }
        try Data("new image".utf8).write(to: source)
        _ = try await document.append(urls: [source], to: "", progress: Progress(), resolveConflict: { _ in .init(choice: .replace) })
        XCTAssertNil(cached.cachedThumbnail(for: node))
        release?.resume(returning: NSImage(size: NSSize(width: 16, height: 16))); release = nil
        try await scenarioWait { late.isIdle }
        XCTAssertNil(late.cachedThumbnail(for: node))
        let current = try await fixture.node("image.png")
        let fresh = ArchiveThumbnailProvider(materializer: worker, session: session, generation: document.generation) { url, _ in
            XCTAssertEqual(try Data(contentsOf: url), Data("new image".utf8))
            return NSImage(size: NSSize(width: 16, height: 16))
        }
        _ = fresh.thumbnail(for: current)
        try await scenarioWait { fresh.isIdle }
        XCTAssertNotNil(fresh.cachedThumbnail(for: current))
        await cached.cancelAll().value
        await late.cancelAll().value
        await fresh.cancelAll().value
        await worker.close()
    }
}
