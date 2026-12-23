import AppKit
import GyoshukuKit
import KaitoKit
import ObjectiveC
import Synchronization
import XCTest
@testable import KaitoFinder

/// 文書が presentError に渡すエラーを記録し、テスト中のアプリ全体のモーダルを防ぐ。
@MainActor private final class PresentedDocumentErrors {
    private var method: Method?
    private var original: IMP?
    private var replacement: IMP?
    private(set) var errors: [NSError] = []

    init() throws {
        let method = try XCTUnwrap(class_getInstanceMethod(NSDocument.self, #selector(NSDocument.presentError(_:))))
        let record: @convention(block) (NSDocument, NSError) -> Bool = { [weak self] _, error in
            MainActor.assumeIsolated { self?.errors.append(error) }
            return false
        }
        let replacement = imp_implementationWithBlock(record)
        original = method_setImplementation(method, replacement)
        self.method = method
        self.replacement = replacement
    }

    func restore() {
        guard let method, let original, let replacement else { return }
        method_setImplementation(method, original)
        imp_removeBlock(replacement)
        self.method = nil
        self.original = nil
        self.replacement = nil
    }

    isolated deinit { restore() }
}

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

    // MARK: - 一覧を組み立てる回数

    @MainActor func testSaveAsBuildsInstallsAndDisplaysListOnce() async throws {
        for showsWindow in [false, true] {
            let fixture = try DeferredSaveFixture(), document = fixture.document
            defer { document.close() }
            if showsWindow { _ = try await openWindow(fixture) }
            _ = try await document.append(urls: [fixture.file("added.txt")], to: "folder", progress: Progress())
            _ = try await document.rename(fixture.node("b.txt"), to: "renamed.txt", progress: Progress())
            let log = StageLog(), destination = fixture.directory.url.appendingPathComponent("saved.zip")
            try await ArchiveStageDiagnostics.observer.withValue({ log.record($0) }) {
                try await document.savePendingAs(using: creator(fixture, destination: destination), on: nil, progress: Progress())
                await document.waitForDeferredPreparationForTesting()
            }
            let label = "window: \(showsWindow), \(log.stages.map(\.rawValue))"
            XCTAssertEqual(log.count(.treeBuild), 1, label)
            XCTAssertEqual(log.count(.editingInstall), 1, label)
            XCTAssertEqual(log.count(.updaterPreparation), 1, label)
            XCTAssertEqual(log.count(.display), showsWindow ? 1 : 0, label)
        }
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

    #if DEBUG
    @MainActor func testFirstDisplayIgnoresPostPublicationFailureHook() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        var observed = 0
        document.presentedErrorObserverForTesting = { _ in observed += 1 }
        // 差し込む失敗は公開後の編集の準備だけが受け取る。最初の一覧の準備は、そのまま終わりまで進む。
        ArchiveDocument.preparationFailureForTesting.withValue(CocoaError(.fileReadUnknown)) { document.makeWindowControllers() }
        await document.waitForDeferredPreparationForTesting()
        XCTAssertEqual(observed, 0)
        XCTAssertEqual(try controller(document).displayedPaths, ["a.txt", "b.txt", "folder"])
        XCTAssertEqual(document.pendingEditor?.baseGeneration, document.generation)
        XCTAssertNotNil(document.pendingEditor?.prepared)
    }

    @MainActor func testFirstDisplayFailureIsPresentedByDocumentItself() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document, presented = try PresentedDocumentErrors()
        defer { document.close(); presented.restore() }
        var observed = 0
        document.presentedErrorObserverForTesting = { _ in observed += 1 }
        // 書庫に無い項目を指す予約は、編集の準備の検査で失敗する。
        var changes = ArchivePendingChanges()
        changes.removals = [.init(index: 99, expectedName: "missing.txt", baseGeneration: document.generation)]
        document.pendingEditor?.replace(changes)
        document.makeWindowControllers()
        await document.waitForDeferredPreparationForTesting()
        // 公開後の失敗と違い、presentedErrorObserverForTesting を通さず presentError に渡す。
        XCTAssertEqual(presented.errors.map { $0 as? ArchiveEditError }, [.indexMismatch(99)])
        XCTAssertEqual(observed, 0)
        let controller = try controller(document)
        XCTAssertEqual(controller.outlineView.numberOfRows, 0)
        XCTAssertNil(controller.listLoadingTokenForTesting)
        XCTAssertFalse(controller.isListLoadingVisible)
    }
    #endif
}

// MARK: - 性能計測

nonisolated extension SaveAsSingleDisplayTests {
    #if DEBUG
    /// 一回の別名保存の時間を、公開の直前（deferredWillPublish）を起点にして測る。書庫の作成そのものは起点より前にある。
    private nonisolated final class SaveAsProbe: Sendable {
        private nonisolated struct State {
            var published: ContinuousClock.Instant?
            var firstDisplay: Duration?
            var stages: [ArchiveStageDiagnostics.Stage: (calls: Int, duration: Duration)] = [:]
        }
        private let state = Mutex(State())

        func willPublish() { state.withLock { $0.published = .now } }
        func record(_ event: ArchiveStageDiagnostics.Event) {
            guard case .ended(_, let stage, let duration) = event else { return }
            state.withLock {
                let previous = $0.stages[stage] ?? (0, .zero)
                $0.stages[stage] = (previous.calls + 1, previous.duration + duration)
                if stage == .display, $0.firstDisplay == nil { $0.firstDisplay = $0.published?.duration(to: .now) }
            }
        }
        func sincePublication() -> Duration? { state.withLock { $0.published?.duration(to: .now) } }
        var firstDisplay: Duration? { state.withLock { $0.firstDisplay } }
        func stage(_ stage: ArchiveStageDiagnostics.Stage) -> (calls: Int, duration: Duration) { state.withLock { $0.stages[stage] ?? (0, .zero) } }
    }

    private static func line(_ iteration: Int, entries: Int, stage: String, calls: Int = 1, duration: Duration) {
        let ms = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
        ArchiveProbeTrace.line(["PROBE-SAVE-AS", "1", String(iteration), String(entries), stage, String(calls),
                                String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), ms)].joined(separator: "\t"))
    }
    #endif

    /// KAITOFINDER_PERFORMANCE_PROBES=1 のときだけ動く。窓を開いた保存前モードの文書で、ZIP から ZIP への別名保存を繰り返す。
    /// 項目数は KAITOFINDER_PROBE_ENTRIES（既定 100,000）、回数は KAITOFINDER_PROBE_ITERATIONS（既定 5。先頭に暖機の 1 回を足す）。
    /// 出力は `PROBE-SAVE-AS` の行（版、回、項目数、段階、回数、ミリ秒）。`first_display`・`saved`・`ready` は公開の直前からの時間で、
    /// 新しい一覧が最初に出るまで、savePendingAs が戻るまで、編集の準備が終わるまでを表す。
    @MainActor func testSaveAsDurationWhenEnabled() async throws {
        #if DEBUG
        let configuration = try ArchiveProbeConfiguration()
        let iterations = try XCTUnwrap(Int(ProcessInfo.processInfo.environment["KAITOFINDER_PROBE_ITERATIONS"] ?? "5"))
        let source = try await ArchiveProbeFixtures.fixture(.entries, format: .zip, configuration: configuration)
        defer { ArchiveProbeFixtures.removeAll() }
        let documents = NSDocumentController.shared as? ArchiveDocumentController, recordsRecents = documents?.recordsRecentDocuments
        documents?.recordsRecentDocuments = false
        defer { if let recordsRecents { documents?.recordsRecentDocuments = recordsRecents } }
        ArchiveProbeTrace.line("PROBE-SAVE-AS-HEADER\tversion\titeration\tentries\tstage\tcalls\tduration_ms")
        for iteration in 0...max(1, iterations) {
            let directory = try ArchiveTestDirectory(), defaults = try ArchivePreferencesTestDefaults()
            let store = ArchivePreferencesStore(defaults: defaults.defaults)
            store.preferences.saveBehavior = .onSave
            let archive = directory.url.appendingPathComponent("original.zip"), destination = directory.url.appendingPathComponent("saved.zip")
            try FileManager.default.copyItem(at: source.url, to: archive)
            let document = ArchiveDocument(undoStack: ArchiveUndoStack(), preferencesStore: store), probe = SaveAsProbe()
            defer { document.close(); withExtendedLifetime((directory, defaults)) {} }
            try document.read(from: archive, ofType: "public.data")
            document.fileURL = archive
            document.fileType = "public.data"
            document.makeWindowControllers()
            await document.waitForDeferredPreparationForTesting()
            _ = try await document.createFolder(in: "", baseName: "added", progress: Progress())
            document.deferredWillPublish = { probe.willPublish() }
            let creator = ArchiveCreationController(store: store)
            creator.destinationHandler = { _, _ in destination }
            var saved: Duration?, ready: Duration?
            try await ArchiveStageDiagnostics.observer.withValue({ probe.record($0) }) {
                try await document.savePendingAs(using: creator, on: nil, progress: Progress())
                saved = probe.sincePublication()
                await document.waitForDeferredPreparationForTesting()
                ready = probe.sincePublication()
            }
            let count = configuration.entries
            Self.line(iteration, entries: count, stage: "first_display", duration: try XCTUnwrap(probe.firstDisplay))
            Self.line(iteration, entries: count, stage: "saved", duration: try XCTUnwrap(saved))
            Self.line(iteration, entries: count, stage: "ready", duration: try XCTUnwrap(ready))
            for stage in [ArchiveStageDiagnostics.Stage.treeBuild, .display, .updaterPreparation, .editingInstall, .editingPrepare] {
                let measured = probe.stage(stage)
                Self.line(iteration, entries: count, stage: stage.rawValue, calls: measured.calls, duration: measured.duration)
            }
            let snapshot = await document.session?.snapshot()
            XCTAssertEqual(snapshot?.entries.count, count + 1)
            XCTAssertFalse(document.isDocumentEdited)
        }
        #else
        throw XCTSkip("Stage probes require DEBUG")
        #endif
    }
}
