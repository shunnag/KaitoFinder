import AppKit
import Foundation
import GyoshukuKit
import KaitoKit
import QuickLookUI
import XCTest
@testable import KaitoFinder

nonisolated final class UncoordinatedMoveTests: XCTestCase {
    private func writeZIP(_ url: URL, value: String) throws {
        let writer = try ArchiveWriter.create(url: url, format: .zip)
        try writer.add(data: Data(value.utf8), as: "a.txt")
        try writer.add(data: Data((value + "2").utf8), as: "b.txt")
        try writer.finish()
    }

    func testExternalMoveWithoutDocumentOrHintRequiresOriginalIdentity() async throws {
        let directory = try ArchiveTestDirectory()
        let original = directory.url.appendingPathComponent("original.zip")
        let moved = directory.url.appendingPathComponent("moved.zip")
        try writeZIP(original, value: "first")
        let session = try ArchiveSession(url: original)
        try directory.run("/bin/mv", [original.path, moved.path])
        try writeZIP(original, value: "other")
        let reader = try await session.extractionReader()
        XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.first)), Data("first".utf8))
        XCTAssertEqual(session.sourceURL.standardizedFileURL.resolvingSymlinksInPath(), moved.standardizedFileURL.resolvingSymlinksInPath())
        try FileManager.default.removeItem(at: moved)
        try writeZIP(moved, value: "third")
        do {
            _ = try await session.extractionReader()
            XCTFail("開いた書庫が消えた後は同じ名前の別ファイルを読まない")
        } catch { XCTAssertEqual(error as? ArchiveEditError, .archiveChanged) }
    }

    func testMoveAfterArchivePublicationFollowsNewIdentity() async throws {
        let directory = try ArchiveTestDirectory()
        let archive = directory.url.appendingPathComponent("book.zip")
        let replacement = directory.url.appendingPathComponent("updated.zip")
        let moved = directory.url.appendingPathComponent("moved.zip")
        try writeZIP(archive, value: "first")
        let session = try ArchiveSession(url: archive)
        try writeZIP(replacement, value: "new")
        try directory.run("/bin/mv", [replacement.path, archive.path])
        try await session.reloadAfterMutation()
        try directory.run("/bin/mv", [archive.path, moved.path])
        let reader = try await session.extractionReader()
        XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.first)), Data("new".utf8))
        XCTAssertEqual(session.sourceURL.standardizedFileURL.resolvingSymlinksInPath(), moved.standardizedFileURL.resolvingSymlinksInPath())
    }

    @MainActor func testPreviewQuickLookAndExtractionAfterExternalMove() async throws {
        for behavior in [ArchivePreferences.SaveBehavior.immediate, .onSave] {
            let directory = try ArchiveTestDirectory()
            let original = directory.url.appendingPathComponent("original.zip")
            let moved = directory.url.appendingPathComponent("moved.zip")
            try writeZIP(original, value: "first")
            let defaults = try ArchivePreferencesTestDefaults()
            let store = ArchivePreferencesStore(defaults: defaults.defaults)
            store.preferences.saveBehavior = behavior
            let document = ArchiveDocument(undoStack: ArchiveUndoStack(), preferencesStore: store)
            try document.read(from: original, ofType: "public.zip-archive")
            document.fileURL = original
            document.makeWindowControllers()
            await document.waitForDeferredPreparationForTesting()
            let controller = try XCTUnwrap(document.windowControllers.first as? ArchiveWindowController)
            closeDocumentAfterTest(document, controller: controller, retaining: (directory, defaults))
            let session = try XCTUnwrap(document.session)
            let nodes = (0..<controller.outlineView.numberOfRows).compactMap { controller.outlineView.item(atRow: $0) as? EntryNode }
            let first = try XCTUnwrap(nodes.first { $0.name == "a.txt" })
            let second = try XCTUnwrap(nodes.first { $0.name == "b.txt" })
            let items = ArchiveEntryPayload.payloads(for: [first, second], session: session, generation: session.generation)
            try directory.run("/bin/mv", [original.path, moved.path])
            try writeZIP(original, value: "other")
            controller.outlineView.selectRowIndexes(IndexSet(integer: controller.outlineView.row(forItem: first)), byExtendingSelection: false)
            controller.togglePreviewSidebar(nil)
            try await waitUntil("プレビューが移動した書庫を読み出すこと") { controller.previewSidebar.state == .ready }
            try await waitUntil("移動先の書庫名を表示すること") {
                controller.pathControl.pathItems.first?.title == moved.lastPathComponent
            }
            let sidebarURL = try XCTUnwrap(controller.previewSidebar.selectedItem?.previewItemURL)
            XCTAssertEqual(try Data(contentsOf: sidebarURL), Data("first".utf8))
            let otherSession = try ArchiveSession(url: original)
            XCTAssertFalse(items[0].belongs(to: otherSession))
            let preview = ArchivePreviewItem(payload: items[1],
                capability: EntryReadCapability(entry: second.entry, isDirectory: false, format: session.format),
                requiresProgress: false)
            let panel = try XCTUnwrap(QLPreviewPanel.shared())
            controller.beginPreviewPanelControl(panel)
            defer { controller.endPreviewPanelControl(panel) }
            var materialized: URL?
            let materialization = try XCTUnwrap(controller.materialization)
            materialization.setSelection([preview])
            materialization.display(index: 0) { materialized = $0.previewItemURL }
            try await waitUntil("Quick Look 用に元の項目を展開できること") { materialized != nil }
            let panelItem = try XCTUnwrap(controller.previewPanel(panel, previewItemAt: 0) as? ArchivePreviewItem)
            XCTAssertEqual(panelItem.previewItemURL, materialized)
            XCTAssertEqual(try String(contentsOf: XCTUnwrap(panelItem.previewItemURL), encoding: .utf8), "first2")
            let destination = directory.url.appendingPathComponent("out", isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            controller.startExtraction(items, session: session, destination: destination, showProgress: false, entryCount: 2)
            try await waitUntil("展開が完了すること") { controller.extractionTask == nil }
            XCTAssertNil(controller.failureAlert)
            XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("a.txt"), encoding: .utf8), "first")
            XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("b.txt"), encoding: .utf8), "first2")
            try await session.reloadAfterMutation()
            XCTAssertFalse(items[0].belongs(to: session), "移動前の URL と古い世代の選択は通さない")
        }
    }
}
