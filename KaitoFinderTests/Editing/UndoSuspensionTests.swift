import AppKit
import Darwin
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// ArchiveDocument が、どの作業の間 ArchiveUndoManager を止めて、いつ戻すかを確かめる。
/// 即時モード・保存前モード・分割書庫のそれぞれで、作業の途中を ScenarioGate で止めて観測する。
nonisolated final class UndoSuspensionTests: XCTestCase {
    @MainActor private func manager(_ document: ArchiveDocument) throws -> ArchiveUndoManager {
        try XCTUnwrap(document.undoManager as? ArchiveUndoManager)
    }

    /// clone の成否と停止を差し替えられる、即時モードの文書。
    @MainActor private func immediateDocument(_ fixture: DeferredSaveFixture, stack: ArchiveUndoStack) throws -> ArchiveDocument {
        let document = ArchiveDocument(undoStack: stack, preferencesStore: fixture.store)
        try document.read(from: fixture.archive, ofType: "public.data")
        document.fileURL = fixture.archive
        document.fileType = "public.data"
        closeDocumentAfterTest(document, controller: nil, retaining: fixture)
        return document
    }

    // MARK: - 即時モード

    @MainActor func testImmediateMutationSuspendsUndoUntilItEnds() async throws {
        for fails in [false, true] {
            let fixture = try DeferredSaveFixture(behavior: .immediate), document = fixture.document, gate = ScenarioGate()
            defer { gate.release(); document.close() }
            let manager = try manager(document)
            XCTAssertFalse(manager.isSuspended)
            let edit = Task {
                try await document.createFolder(in: "", baseName: "new", progress: Progress(), willPublish: {
                    gate.pauseOnce()
                    if fails { throw CocoaError(.fileWriteUnknown) }
                })
            }
            try await scenarioWait { gate.isEntered }
            XCTAssertTrue(manager.isSuspended)
            XCTAssertFalse(manager.canUndo)
            gate.release()
            let result = await edit.result
            XCTAssertEqual((try? result.get()) == nil, fails)
            XCTAssertFalse(manager.isSuspended)
            XCTAssertEqual(manager.canUndo, !fails)
        }
    }

    @MainActor func testArchiveRestorationSuspendsUndoUntilItEnds() async throws {
        for fails in [false, true] {
            let fixture = try DeferredSaveFixture(behavior: .immediate), gate = ScenarioGate(), restoring = Mutex(false)
            defer { gate.release() }
            let document = try immediateDocument(fixture, stack: ArchiveUndoStack { source, destination in
                if restoring.withLock({ $0 }) {
                    gate.pauseOnce()
                    if fails { return EIO }
                }
                return ArchiveUndoStack.cloneFile(from: source, to: destination)
            })
            let manager = try manager(document)
            _ = try await document.createFolder(in: "", baseName: "new", progress: Progress())
            XCTAssertTrue(manager.canUndo)
            restoring.withLock { $0 = true }
            manager.undo()
            // undo() から戻った時点で止まっていて、二つ目の取り消しは履歴を進めない。
            XCTAssertTrue(manager.isSuspended)
            try await scenarioWait { gate.isEntered }
            XCTAssertTrue(manager.isSuspended)
            XCTAssertFalse(manager.canUndo)
            XCTAssertFalse(manager.canRedo)
            gate.release()
            await document.undoTask?.value
            XCTAssertEqual(document.undoFailure != nil, fails)
            XCTAssertFalse(manager.isSuspended)
            XCTAssertEqual(manager.canUndo, fails)
            XCTAssertEqual(manager.canRedo, !fails)
        }
    }

    @MainActor func testBackingFileSwitchSuspendsUndoUntilItEnds() async throws {
        for mode in [ArchivePreferences.SaveBehavior.immediate, .onSave] {
            let fixture = try DeferredSaveFixture(behavior: mode), document = fixture.document, gate = ScenarioGate()
            defer { gate.release(); document.close() }
            let manager = try manager(document), destination = fixture.directory.url.appendingPathComponent("other.zip")
            try FileManager.default.copyItem(at: fixture.archive, to: destination)
            do {
                try await document.switchBackingFile(to: fixture.directory.url.appendingPathComponent("missing.zip"))
                XCTFail("A missing archive cannot become the backing file")
            } catch { }
            XCTAssertFalse(manager.isSuspended, "\(mode)")
            let change = Task {
                try await ArchiveReservationDiagnostics.observer.withValue({ event, main in
                    if event == .tree && !main { gate.pauseOnce() }
                }) { try await document.switchBackingFile(to: destination) }
            }
            try await scenarioWait { gate.isEntered }
            XCTAssertTrue(manager.isSuspended, "\(mode)")
            gate.release()
            try await change.value
            XCTAssertFalse(manager.isSuspended, "\(mode)")
            XCTAssertEqual(document.fileURL, destination)
        }
    }

    // MARK: - 保存前モード

    @MainActor func testReservationSuspendsUndoUntilItEnds() async throws {
        for cancels in [false, true] {
            let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate(), progress = Progress()
            defer { gate.release(); document.close() }
            let manager = try manager(document)
            let edit = Task {
                try await ArchiveReservationDiagnostics.observer.withValue({ event, _ in
                    if event == .projection { gate.pauseOnce() }
                }) { try await document.createFolder(in: "", baseName: "new", progress: progress) }
            }
            try await scenarioWait { gate.isEntered }
            XCTAssertTrue(manager.isSuspended)
            if cancels { progress.cancel() }
            gate.release()
            let result = await edit.result
            XCTAssertEqual((try? result.get()) == nil, cancels)
            XCTAssertFalse(manager.isSuspended)
            XCTAssertEqual(manager.canUndo, !cancels)
        }
    }

    @MainActor func testPendingUndoRefreshNeverSuspendsUndo() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate()
        defer { gate.release(); document.close() }
        let manager = try manager(document)
        for name in ["first", "second"] { _ = try await document.createFolder(in: "", baseName: name, progress: Progress()) }
        ArchiveReservationDiagnostics.observer.withValue({ event, _ in
            if event == .projection { gate.pauseOnce() }
        }) { manager.undo() }
        try await scenarioWait { gate.isEntered }
        // 予約値はもう戻っている。undoTask は一覧を作り直しているだけなので、続けて取り消せる。
        XCTAssertNotNil(document.undoTask)
        XCTAssertFalse(manager.isSuspended)
        XCTAssertEqual(document.pendingChanges.createdFolders.map(\.path), ["first/"])
        XCTAssertTrue(manager.canUndo)
        manager.undo()
        XCTAssertTrue(document.pendingChanges.isEmpty)
        XCTAssertFalse(manager.isSuspended)
        gate.release()
        await document.undoTask?.value
        XCTAssertNil(document.undoFailure)
        XCTAssertFalse(manager.isSuspended)
        XCTAssertTrue(manager.canRedo)
    }

    @MainActor func testRevertEndingDuringPendingUndoRefreshResumesUndo() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate()
        defer { gate.release(); document.close() }
        let manager = try manager(document)
        _ = try await document.createFolder(in: "", baseName: "first", progress: Progress())
        ArchiveReservationDiagnostics.observer.withValue({ event, _ in
            if event == .projection { gate.pauseOnce() }
        }) { manager.undo() }
        try await scenarioWait { gate.isEntered }
        let refresh = try XCTUnwrap(document.undoTask)
        try await document.revertPending()
        // 戻し込みが先に終わっても、残っている表示の更新を理由に止めたままにしない。
        XCTAssertNotNil(document.undoTask)
        XCTAssertFalse(manager.isSuspended)
        gate.release()
        await refresh.value
        XCTAssertFalse(manager.isSuspended)
        XCTAssertNil(document.undoFailure)
    }

    @MainActor func testDeferredSaveSuspendsUndoUntilItEnds() async throws {
        for fails in [false, true] {
            let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate()
            defer { gate.release(); document.close() }
            let manager = try manager(document)
            _ = try await document.createFolder(in: "", baseName: "new", progress: Progress())
            document.deferredWillPublish = {
                gate.pauseOnce()
                if fails { throw CocoaError(.fileWriteUnknown) }
            }
            let completed = expectation(description: "save completed")
            document.save(to: fixture.archive, ofType: "public.data", for: .saveOperation) { error in
                XCTAssertEqual(error != nil, fails)
                XCTAssertFalse(manager.isSuspended, "completion より先に戻す")
                completed.fulfill()
            }
            XCTAssertTrue(manager.isSuspended, "save(to:) から戻った時点で止まっている")
            try await scenarioWait { gate.isEntered }
            XCTAssertTrue(manager.isSuspended)
            gate.release()
            await fulfillment(of: [completed], timeout: 10)
            XCTAssertFalse(document.isDeferredSaveRunning)
            XCTAssertFalse(manager.isSuspended)
            // 失敗した保存は予約と履歴を残し、成功した保存は両方を捨てる。
            XCTAssertEqual(manager.canUndo, fails)
        }
    }

    @MainActor func testStandardRevertSuspendsUndoUntilItEnds() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        let manager = try manager(document)
        _ = try await document.createFolder(in: "", baseName: "new", progress: Progress())
        XCTAssertTrue(manager.canUndo)
        try document.revert(toContentsOf: fixture.archive, ofType: "public.data")
        XCTAssertTrue(document.isDeferredSaveRunning)
        XCTAssertTrue(manager.isSuspended)
        try await scenarioWait { !document.isDeferredSaveRunning }
        XCTAssertFalse(manager.isSuspended)
        XCTAssertFalse(manager.canUndo)
    }

    @MainActor func testCancelledSaveAsResumesUndoWithHistory() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document
        defer { document.close() }
        let manager = try manager(document)
        _ = try await document.createFolder(in: "", baseName: "new", progress: Progress())
        let creator = ArchiveCreationController(store: fixture.store)
        creator.destinationHandler = { _, _ in XCTAssertTrue(manager.isSuspended); return nil }
        try await document.savePendingAs(using: creator, on: nil, progress: Progress())
        XCTAssertFalse(manager.isSuspended)
        XCTAssertTrue(manager.canUndo)
    }

    @MainActor func testSaveAsKeepsUndoSuspendedAfterInnerSwitchEnds() async throws {
        let fixture = try DeferredSaveFixture(), document = fixture.document, gate = ScenarioGate()
        defer { gate.release(); document.close() }
        let manager = try manager(document), destination = fixture.directory.url.appendingPathComponent("saved.zip")
        _ = try await document.createFolder(in: "", baseName: "new", progress: Progress())
        let creator = ArchiveCreationController(store: fixture.store)
        creator.destinationHandler = { _, _ in destination }
        let save = Task {
            try await ArchiveReservationDiagnostics.observer.withValue({ event, main in
                if event == .tree && !main { gate.pauseOnce() }
            }) { try await document.savePendingAs(using: creator, on: nil, progress: Progress()) }
        }
        try await scenarioWait { gate.isEntered }
        // 一覧は切り替えの後で一度だけ組み立てるので、ここでは内側の切り替えが終わり、外側の別名保存が続いている。
        XCTAssertEqual(document.fileURL, destination)
        XCTAssertTrue(document.pendingChanges.isEmpty)
        XCTAssertTrue(document.isDeferredSaveRunning)
        XCTAssertTrue(manager.isSuspended)
        gate.release()
        try await save.value
        XCTAssertFalse(document.isDeferredSaveRunning)
        XCTAssertFalse(manager.isSuspended)
    }

    // MARK: - 終了・close・分割書庫

    @MainActor func testCloseAndTerminationLeaveUndoSuspended() async throws {
        for mode in [ArchivePreferences.SaveBehavior.immediate, .onSave] {
            for closes in [true, false] {
                let fixture = try DeferredSaveFixture(behavior: mode), document = fixture.document
                defer { document.close() }
                let manager = try manager(document)
                _ = try await document.createFolder(in: "", baseName: "new", progress: Progress())
                if closes { document.close() } else { await document.prepareForTermination() }
                XCTAssertTrue(manager.isSuspended, "\(mode), closes: \(closes)")
                XCTAssertFalse(manager.canUndo)
            }
        }
    }

    @MainActor private func heldSplitDocument() async throws -> DeferredSplitSaveFixture {
        let fixture = try DeferredSplitSaveFixture(), document = fixture.document
        closeDocumentAfterTest(document, controller: nil, retaining: fixture)
        document.splitSaveHooks.operations.coordinate = { _, _, queue, acquired in queue.addOperation { acquired(nil) } }
        _ = try await document.createFolder(in: "", baseName: "pending", progress: Progress())
        XCTAssertTrue(try manager(document).canUndo)
        document.splitSaveHooks.fault = { if $0 == .s7 { throw SimulatedCrash() } }
        do { try await fixture.save(); XCTFail("The interrupted publication must be held") } catch { }
        XCTAssertTrue(try XCTUnwrap(document.session).requiresSplitRecovery)
        return fixture
    }

    @MainActor func testHeldSplitSaveKeepsUndoSuspended() async throws {
        let document = try await heldSplitDocument().document, manager = try manager(document)
        XCTAssertFalse(document.isDeferredSaveRunning)
        XCTAssertTrue(manager.isSuspended)
        XCTAssertFalse(manager.canUndo)
        XCTAssertEqual(document.pendingChanges.createdFolders.map(\.path), ["pending/"])
    }

    @MainActor func testRefusedReservationKeepsHeldSplitDocumentSuspended() async throws {
        let document = try await heldSplitDocument().document, manager = try manager(document)
        do {
            _ = try await document.createFolder(in: "", baseName: "refused", progress: Progress())
            XCTFail("A held archive cannot take reservations")
        } catch { }
        XCTAssertTrue(manager.isSuspended)
        XCTAssertFalse(manager.canUndo)
        // 復旧待ちの書庫では予約値を戻せない。取り消しを受け付けると、履歴だけが先に消える。
        manager.undo()
        XCTAssertEqual(document.pendingChanges.createdFolders.map(\.path), ["pending/"])
        manager.isSuspended = false
        XCTAssertTrue(manager.canUndo)
    }

    @MainActor func testFailedBackingFileSwitchKeepsHeldSplitDocumentSuspended() async throws {
        let fixture = try await heldSplitDocument(), document = fixture.document, manager = try manager(document)
        do {
            try await document.switchBackingFile(to: fixture.root.appendingPathComponent("missing.zip"))
            XCTFail("A missing archive cannot become the backing file")
        } catch { }
        XCTAssertTrue(try XCTUnwrap(document.session).requiresSplitRecovery)
        XCTAssertTrue(manager.isSuspended)
        XCTAssertFalse(manager.canUndo)
    }

    // MARK: - 状態の組み合わせ

    func testAnySingleReasonSuspendsUndo() {
        let reasons: [(String, WritableKeyPath<ArchiveUndoSuspension, Bool>)] = [
            ("closed", \.isClosed), ("deferred save", \.isSavingDeferred), ("reservation", \.isReserving), ("mutation", \.isMutating),
            ("archive restoration", \.isRestoringArchive), ("backing file switch", \.isSwitchingBackingFile),
            ("split recovery", \.requiresSplitRecovery)
        ]
        for combination in 0..<(1 << reasons.count) {
            var state = ArchiveUndoSuspension(), names: [String] = []
            for (bit, (name, reason)) in reasons.enumerated() where combination & (1 << bit) != 0 {
                state[keyPath: reason] = true
                names.append(name)
            }
            XCTAssertEqual(state.isSuspended, !names.isEmpty, "\(names)")
        }
    }
}
