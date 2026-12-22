import AppKit
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 別名で保存した後の一覧と、文書を開いた直後の最初の一覧を、ArchiveDocument がどの順で何回組み立てるかを確かめる。
/// DeferredSaveFixture と ScenarioGate を使い、段階は ArchiveStageDiagnostics・ArchiveReservationDiagnostics で数える。
nonisolated final class SaveAsSingleDisplayTests: XCTestCase {
    /// 始まった段階を順に記録する。背景の準備も呼び出し元の TaskLocal を引き継ぐので、同じ記録に入る。
    private final class StageLog: Sendable {
        private let recorded = Mutex<[ArchiveStageDiagnostics.Stage]>([])
        var stages: [ArchiveStageDiagnostics.Stage] { recorded.withLock { $0 } }
        func count(_ stage: ArchiveStageDiagnostics.Stage) -> Int { stages.count { $0 == stage } }
        func record(_ event: ArchiveStageDiagnostics.Event) {
            if case .began(_, let stage) = event { recorded.withLock { $0.append(stage) } }
        }
    }

    @MainActor private func controller(_ document: ArchiveDocument) throws -> ArchiveWindowController {
        try XCTUnwrap(document.windowControllers.first as? ArchiveWindowController)
    }

    @MainActor private func openWindow(_ fixture: DeferredSaveFixture) async throws -> ArchiveWindowController {
        fixture.document.makeWindowControllers()
        await fixture.document.waitForDeferredPreparationForTesting()
        return try controller(fixture.document)
    }

    @MainActor private func creator(_ fixture: DeferredSaveFixture, destination: URL,
                                    whileChoosing: @escaping @MainActor () throws -> Void = {}) -> ArchiveCreationController {
        let creator = ArchiveCreationController(store: fixture.store)
        creator.destinationHandler = { _, _ in try whileChoosing(); return destination }
        return creator
    }

    private func modificationDate(_ url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    // MARK: - 別名で保存した後の状態

    @MainActor func testSaveAsShowsSavedListAndLeavesNothingPending() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        let controller = try await openWindow(fixture)
        defer { document.close() }
        _ = try await document.append(urls: [fixture.file("added.txt")], to: "folder", progress: Progress())
        _ = try await document.rename(fixture.node("b.txt"), to: "renamed.txt", progress: Progress())
        _ = try await document.remove([fixture.node("a.txt")], progress: Progress())
        let stage = try XCTUnwrap(document.pendingEditor?.staging?.directory)
        let oldSession = try XCTUnwrap(document.session), manager = try XCTUnwrap(document.undoManager as? ArchiveUndoManager)
        let destination = fixture.directory.url.appendingPathComponent("saved.zip")
        try await document.savePendingAs(using: creator(fixture, destination: destination) {
            XCTAssertTrue(document.isDeferredSaveRunning)
            XCTAssertTrue(manager.isSuspended)
            XCTAssertTrue(document.isDocumentEdited)
        }, on: nil, progress: Progress())

        // savePendingAs が戻った時点で、一覧・変更数・日時・取り消しの履歴は保存した書庫のものになっている。
        let session = try XCTUnwrap(document.session)
        XCTAssertFalse(session === oldSession)
        XCTAssertEqual(session.sourceURL, destination)
        XCTAssertEqual(document.fileURL, destination)
        XCTAssertEqual(controller.displayedPaths, ["folder", "renamed.txt"])
        XCTAssertFalse(document.isDocumentEdited)
        XCTAssertEqual(document.fileModificationDate, try modificationDate(destination))
        XCTAssertFalse(manager.canUndo)
        XCTAssertFalse(manager.canRedo)
        XCTAssertFalse(manager.isSuspended)
        XCTAssertTrue(document.pendingChanges.isEmpty)
        XCTAssertNil(document.pendingEditor?.staging)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        XCTAssertFalse(document.isDeferredSaveRunning)
        XCTAssertNil(document.splitSaveNotice)
        XCTAssertEqual(try Data(contentsOf: fixture.archive), fixture.original)
        XCTAssertEqual(try DeferredSaveFixture.contents(destination), [
            "renamed.txt": Data("B".utf8), "folder/child.txt": Data("child".utf8), "folder/added.txt": Data("new".utf8)
        ])

        await document.waitForDeferredPreparationForTesting()
        let snapshot = await session.snapshot()
        XCTAssertEqual(document.pendingEditor?.baseGeneration, snapshot.generation)
        XCTAssertEqual(document.pendingEditor?.baseSession, ObjectIdentifier(session))
        XCTAssertEqual(document.pendingEditor?.base, snapshot.entries)
        XCTAssertEqual(session.pendingReadSnapshot?.generation, snapshot.generation)
        XCTAssertNil(controller.listLoadingTokenForTesting)
        XCTAssertFalse(controller.isListLoadingVisible)

        // 次の予約・取り消し・保存は、切り替えた書庫に対して動く。
        _ = try await document.createFolder(in: "", baseName: "later", progress: Progress())
        XCTAssertEqual(controller.displayedPaths, ["folder", "renamed.txt", "later"])
        XCTAssertTrue(manager.canUndo)
        manager.undo()
        await document.undoTask?.value
        XCTAssertNil(document.undoFailure)
        XCTAssertEqual(controller.displayedPaths, ["folder", "renamed.txt"])
        manager.redo()
        await document.undoTask?.value
        try await fixture.save()
        XCTAssertTrue(try DeferredSaveFixture.inventory(destination).keys.contains("later/"))
        XCTAssertFalse(document.isDocumentEdited)
    }

    @MainActor func testChangeCountedDuringSaveAsKeepsDocumentEdited() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        _ = try await document.createFolder(in: "", baseName: "saved", progress: Progress())
        let destination = fixture.directory.url.appendingPathComponent("saved.zip")
        // 保存を始めた後の変更数は、token に含まれないので保存済みにならない。
        try await document.savePendingAs(using: creator(fixture, destination: destination) { document.updateChangeCount(.changeDone) },
                                         on: nil, progress: Progress())
        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertTrue(document.pendingChanges.isEmpty)
        XCTAssertEqual(document.fileModificationDate, try modificationDate(destination))
    }

    @MainActor func testSaveAsAppliesCurrentSearchToSavedList() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        let controller = try await openWindow(fixture)
        defer { document.close() }
        _ = try await document.rename(fixture.node("b.txt"), to: "renamed.txt", progress: Progress())
        controller.setFilterQuery("renamed")
        await controller.filterTaskForTesting?.value
        XCTAssertEqual(controller.displayedPaths, ["renamed.txt"])
        let filters = ArchiveTestCounter(), destination = fixture.directory.url.appendingPathComponent("saved.zip")
        try await ArchiveTestCounters.mainThreadFilters.withValue(filters) {
            try await document.savePendingAs(using: creator(fixture, destination: destination), on: nil, progress: Progress())
        }
        XCTAssertEqual(controller.displayedPaths, ["renamed.txt"])
        XCTAssertEqual(controller.preparedFilterMissesForTesting, 0)
        XCTAssertEqual(filters.value, 0)
        controller.setFilterQuery("")
        await controller.filterTaskForTesting?.value
        XCTAssertEqual(controller.displayedPaths, ["a.txt", "folder", "renamed.txt"])
    }

    @MainActor func testImmediateSaveAsBuildsAndDisplaysListOnce() async throws {
        let fixture = try DeferredSaveFixture(behavior: .immediate), document = fixture.document
        let controller = try await openWindow(fixture)
        defer { document.close() }
        let log = StageLog(), destination = fixture.directory.url.appendingPathComponent("saved.zip")
        try await ArchiveStageDiagnostics.observer.withValue({ log.record($0) }) {
            try await controller.saveArchiveAs(using: creator(fixture, destination: destination))
        }
        XCTAssertEqual(log.count(.treeBuild), 1, "\(log.stages)")
        XCTAssertEqual(log.count(.display), 1, "\(log.stages)")
        XCTAssertEqual(log.count(.editingInstall), 0, "\(log.stages)")
        XCTAssertEqual(document.fileURL, destination)
        XCTAssertEqual(document.fileModificationDate, try modificationDate(destination))
        XCTAssertEqual(controller.displayedPaths, ["a.txt", "b.txt", "folder"])
        XCTAssertNil(controller.listLoadingTokenForTesting)
    }

    // MARK: - 開いた直後の最初の一覧

    @MainActor func testFirstDeferredDisplayEndsLoadingBeforePreparation() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate(), log = StageLog()
        defer { gate.release(); document.close() }
        ArchiveStageDiagnostics.observer.withValue({ log.record($0) }) {
            ArchiveReservationDiagnostics.observer.withValue({ event, _ in
                if event == .updaterPreparation { gate.pauseOnce() }
            }) { document.makeWindowControllers() }
        }
        try await scenarioWait { gate.isEntered }
        let controller = try controller(document)
        // 公開後の表示と違い、最初の表示は準備を待たずに読み込み中を終える。
        XCTAssertEqual(controller.displayedPaths, ["a.txt", "b.txt", "folder"])
        XCTAssertNil(controller.listLoadingTokenForTesting)
        gate.release()
        await document.waitForDeferredPreparationForTesting()
        XCTAssertEqual(log.count(.display), 1, "\(log.stages)")
        XCTAssertEqual(log.count(.editingInstall), 1, "\(log.stages)")
        // 検索していない最初の表示は、準備の結果にフィルタを持たせない。
        XCTAssertEqual(document.pendingEditor?.prepared?.filters.count, 0)
        XCTAssertTrue(try controller.displayedNode("a.txt").parent === document.pendingEditor?.prepared?.tree, "表示した木を準備にも使う")
    }

    @MainActor func testFirstDisplayUsesSearchTypedWhileLoadingInBothModes() async throws {
        for mode in [ArchivePreferences.SaveBehavior.immediate, .onSave] {
            let fixture = try DeferredSaveFixture(behavior: mode), document = fixture.document
            defer { document.close() }
            let filters = ArchiveTestCounter()
            ArchiveTestCounters.mainThreadFilters.withValue(filters) { document.makeWindowControllers() }
            let controller = try controller(document), before = filters.value
            controller.setFilterQuery("b.txt")
            await document.waitForDeferredPreparationForTesting()
            await controller.filterTaskForTesting?.value
            XCTAssertEqual(controller.displayedPaths, ["b.txt"], "\(mode)")
            XCTAssertEqual(controller.preparedFilterMissesForTesting, 0, "\(mode)")
            XCTAssertEqual(filters.value, before, "\(mode)")
        }
    }

    @MainActor func testFirstDisplayStopsWhenCancelledOrSupersededInBothModes() async throws {
        for mode in [ArchivePreferences.SaveBehavior.immediate, .onSave] {
            for cancels in [true, false] {
                let label = "\(mode), cancels: \(cancels)"
                let fixture = try DeferredSaveFixture(behavior: mode), document = fixture.document, gate = ScenarioGate()
                let events = Mutex<[ArchiveReservationDiagnostics.Event]>([])
                defer { gate.release(); document.close() }
                ArchiveReservationDiagnostics.observer.withValue({ event, main in
                    events.withLock { $0.append(event) }
                    if event == .tree && !main { gate.pauseOnce() }
                }) { document.makeWindowControllers() }
                let controller = try controller(document)
                try await scenarioWait { gate.isEntered }
                if cancels { document.cancelForTermination() }
                // 後から始まった読み込みが表示を受け持つので、前の読み込みは表示も編集の準備もしない。
                let token = controller.beginListLoading()
                gate.release()
                await document.waitForDeferredPreparationForTesting()
                XCTAssertEqual(controller.outlineView.numberOfRows, 0, label)
                XCTAssertTrue(controller.isCurrentListLoading(token), label)
                XCTAssertFalse(events.withLock { $0.contains(.treeDisplayed) || $0.contains(.updaterPreparation) }, label)
                XCTAssertNil(document.pendingEditor?.baseGeneration, label)
                controller.finishListLoading(token)
            }
        }
    }

    @MainActor func testFirstDisplayShowsReservationsMadeBeforeWindow() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        _ = try await document.createFolder(in: "", baseName: "reserved", progress: Progress())
        let controller = try await openWindow(fixture)
        XCTAssertEqual(controller.displayedPaths, ["a.txt", "b.txt", "folder", "reserved"])
        XCTAssertNil(controller.listLoadingTokenForTesting)
        XCTAssertTrue(document.isDocumentEdited)
        XCTAssertEqual(document.pendingChanges.createdFolders.map(\.path), ["reserved/"])
    }

    @MainActor func testReservationMadeWhileFirstTreeBuildsIsDisplayed() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate()
        defer { gate.release(); document.close() }
        ArchiveReservationDiagnostics.observer.withValue({ event, main in
            if event == .tree && !main { gate.pauseOnce() }
        }) { document.makeWindowControllers() }
        let controller = try controller(document)
        try await scenarioWait { gate.isEntered }
        // 通常の予約は読み込みを待つ。editor を直接変え、組み立て中に revision が進んだときの扱いを固定する。
        var changes = ArchivePendingChanges()
        changes.createdFolders = [.init(id: UUID(), path: "direct/")]
        document.pendingEditor?.replace(changes)
        gate.release()
        await document.waitForDeferredPreparationForTesting()
        XCTAssertEqual(controller.displayedPaths, ["a.txt", "b.txt", "direct", "folder"])
        XCTAssertNil(controller.listLoadingTokenForTesting)
    }
}
