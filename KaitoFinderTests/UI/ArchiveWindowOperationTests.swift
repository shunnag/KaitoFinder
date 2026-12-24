import AppKit
import GyoshukuKit
import KaitoKit
import ObjectiveC
import Synchronization
import XCTest
@testable import KaitoFinder

/// 操作の間に起きたことを、その瞬間の controller の状態と一緒に、起きた順に残す。
/// シートを閉じる・警告を出す・名前の編集を始める AppKit の入口を差し替え、記録してから本来の動作を続ける。
/// アプリ全体のエラーは記録だけして、モーダルを出さない。
@MainActor private final class OperationRecorder {
    /// controller が公開している、操作の状態を表す印。
    nonisolated enum Flag: String, Hashable, Comparable, CustomStringConvertible {
        /// extractionTask がある。
        case task
        /// operationInFlight が真で、ほかの操作を始められない。
        case busy
        case editSheet, extractionSheet, creator, passwordEditor
        static func < (lhs: Flag, rhs: Flag) -> Bool { lhs.rawValue < rhs.rawValue }
        var description: String { rawValue }
    }
    nonisolated enum Step: Equatable { case closedSheet, alert(String), applicationError(String), renaming }
    nonisolated struct Event: Equatable, CustomStringConvertible {
        let step: Step
        let state: Set<Flag>
        init(_ step: Step, _ state: Set<Flag>) { self.step = step; self.state = state }
        var description: String { "\(step) \(state.sorted())" }
    }

    private struct Replacement { let method: Method, original: IMP, block: IMP }
    private var replacements: [Replacement] = []
    private let controller: ArchiveWindowController
    /// 開いている進捗シート。閉じた後の重ねての finish() は出来事に数えない。
    private var openSheet: NSWindow?
    private(set) var events: [Event] = []
    /// この窓へ出した警告。
    private(set) var alerts: [NSAlert] = []

    init(_ controller: ArchiveWindowController) throws {
        self.controller = controller
        try recordClosedSheets()
        try recordAlerts()
        try recordRenaming()
        try recordApplicationErrors()
    }

    private func recordClosedSheets() throws {
        typealias OrderOut = @convention(c) (NSWindow, Selector, AnyObject?) -> Void
        let selector = #selector(NSWindow.orderOut(_:)), method = try XCTUnwrap(class_getInstanceMethod(NSPanel.self, selector))
        let orderOut = unsafeBitCast(method_getImplementation(method), to: OrderOut.self)
        let block: @convention(block) (NSWindow, AnyObject?) -> Void = { [weak self] window, sender in
            orderOut(window, selector, sender)
            MainActor.assumeIsolated {
                guard let self, self.openSheet === window else { return }
                self.openSheet = nil
                self.record(.closedSheet)
            }
        }
        replace(method, with: imp_implementationWithBlock(block))
    }

    private func recordAlerts() throws {
        typealias Completion = @convention(block) (Int) -> Void
        typealias Begin = @convention(c) (NSAlert, Selector, NSWindow, Completion?) -> Void
        let selector = #selector(NSAlert.beginSheetModal(for:completionHandler:))
        let method = try XCTUnwrap(class_getInstanceMethod(NSAlert.self, selector))
        let begin = unsafeBitCast(method_getImplementation(method), to: Begin.self)
        let block: @convention(block) (NSAlert, NSWindow, Completion?) -> Void = { [weak self] alert, window, completion in
            MainActor.assumeIsolated {
                guard let self, window === self.controller.window else { return }
                self.alerts.append(alert)
                self.record(.alert(alert.messageText))
            }
            begin(alert, selector, window, completion)
        }
        replace(method, with: imp_implementationWithBlock(block))
    }

    private func recordRenaming() throws {
        typealias Edit = @convention(c) (NSTableView, Selector, Int, Int, NSEvent?, Bool) -> Void
        let selector = #selector(NSTableView.editColumn(_:row:with:select:))
        let method = try XCTUnwrap(class_getInstanceMethod(ArchiveOutlineView.self, selector))
        let edit = unsafeBitCast(method_getImplementation(method), to: Edit.self)
        let block: @convention(block) (NSTableView, Int, Int, NSEvent?, Bool) -> Void = { [weak self] view, column, row, event, select in
            MainActor.assumeIsolated {
                guard let self, view === self.controller.outlineView else { return }
                self.record(.renaming)
            }
            edit(view, selector, column, row, event, select)
        }
        replace(method, with: imp_implementationWithBlock(block))
    }

    private func recordApplicationErrors() throws {
        let method = try XCTUnwrap(class_getInstanceMethod(type(of: NSApplication.shared), #selector(NSApplication.presentError(_:))))
        let block: @convention(block) (NSApplication, NSError) -> Bool = { [weak self] _, error in
            MainActor.assumeIsolated { self?.record(.applicationError(error.localizedFailureReason ?? error.localizedDescription)) }
            return false
        }
        replace(method, with: imp_implementationWithBlock(block))
    }

    private func replace(_ method: Method, with block: IMP) {
        replacements.append(Replacement(method: method, original: method_setImplementation(method, block), block: block))
    }

    /// 差し替えた入口を戻し、この窓に残ったシートを閉じる。
    func restore() {
        for replacement in replacements.reversed() {
            method_setImplementation(replacement.method, replacement.original)
            imp_removeBlock(replacement.block)
        }
        replacements.removeAll()
        for sheet in controller.window?.sheets ?? [] {
            controller.window?.endSheet(sheet, returnCode: .cancel)
            sheet.orderOut(nil)
        }
    }

    var state: Set<Flag> {
        var state: Set<Flag> = []
        if controller.extractionTask != nil { state.insert(.task) }
        if controller.operationInFlight { state.insert(.busy) }
        if controller.editProgressSheet != nil { state.insert(.editSheet) }
        if controller.extractionSheet != nil { state.insert(.extractionSheet) }
        if controller.creationController != nil { state.insert(.creator) }
        if controller.passwordEditor != nil { state.insert(.passwordEditor) }
        return state
    }

    private func record(_ step: Step) { events.append(Event(step, state)) }

    /// 操作を始める準備で起きたことを捨てる。
    func removeAll() { events.removeAll(); alerts.removeAll() }

    /// 出ている `sheet` を、閉じるまで見張る。
    func watch(_ sheet: ExtractionProgressSheet) { openSheet = sheet.window }
}

/// ArchiveWindowController が一度に一つだけ動かす操作の、終わり方の順序を固定する。
/// 新規フォルダ・削除・名称変更・移動・追加・別名で保存・変換・取り出し・パスワードの設定を、成功・失敗・取消し・公開後の読み直しの失敗で
/// 終わらせ、進捗シートを閉じる・警告を出す・操作中でなくなる・続きの処理の順序を OperationRecorder で観測する。
/// 書庫は ScenarioFixture で作り、ArchiveImportTransaction の willCommitUpdaterForTesting・didPublishForTesting で止めたり失敗させたりする。
nonisolated final class ArchiveWindowOperationTests: XCTestCase {
    private typealias Event = OperationRecorder.Event

    // MARK: - 編集の五つの操作

    private enum Edit: CaseIterable { case newFolder, delete, rename, move, add }
    private enum Ending { case success, failure, reloadFailure, cancellation, failureAfterCancellation }

    private static let failure = ExtractionFailure.refused("テストの失敗")
    private static let editing: Set<OperationRecorder.Flag> = [.task, .busy, .editSheet]
    private static var creationFailureReason: String { ArchiveAlertText.informativeText(ArchiveErrorText.describe(failure)) }

    /// 公開した原本を壊し、読み直しだけを失敗させる。
    private static func damage(_ url: URL) { XCTAssertNoThrow(try Data("invalid archive".utf8).write(to: url)) }

    /// `fixture` の書庫を開き、名前を編集できる状態の controller と、その出来事の記録を返す。
    @MainActor private func open(_ fixture: ScenarioFixture, url: URL? = nil, store: ArchivePreferencesStore? = nil) async throws
        -> (ArchiveDocument, ArchiveWindowController, OperationRecorder) {
        _ = NSApplication.shared
        let defaults = try ArchivePreferencesTestDefaults()
        let (document, controller) = try await scenarioDocument(fixture, url: url,
            preferencesStore: store ?? ArchivePreferencesStore(defaults: defaults.defaults))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        controller.window?.makeFirstResponder(controller.outlineView)
        let recorder = try OperationRecorder(controller)
        addTeardownBlock { @MainActor in
            controller.outlineView.cancelRenaming()
            recorder.restore()
            withExtendedLifetime(defaults) {}
        }
        return (document, controller, recorder)
    }

    @MainActor private func start(_ edit: Edit, in controller: ArchiveWindowController, adding url: URL) throws {
        let view = controller.outlineView
        switch edit {
        case .newFolder: controller.newFolder(nil)
        case .delete:
            try controller.select(paths: ["a.txt"])
            controller.deleteEntries(nil)
            XCTAssertNil(controller.deletionConfirmation)
        case .rename:
            try controller.select(paths: ["a.txt"])
            XCTAssertTrue(view.handleEntryKey("\r", modifiers: []))
            let field = try XCTUnwrap(view.renameField), editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            editor.string = "renamed.txt"
            XCTAssertTrue(view.control(field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        case .move:
            let info = TestDraggingInfo(window: controller.window, operationMask: [.move, .copy])
            info.draggingSource = view
            controller.setDraggedNodesForTesting([try controller.displayedNode("a.txt")])
            defer { controller.setDraggedNodesForTesting([]); info.pasteboard.releaseGlobally() }
            XCTAssertTrue(controller.outlineView(view, acceptDrop: info, item: try controller.displayedNode("folder"),
                                                 childIndex: NSOutlineViewDropOnItemIndex))
        case .add: controller.startImport(urls: [url], incoming: nil, folder: "")
        }
    }

    /// 進捗シートの題名と項目名。
    private func labels(_ edit: Edit) -> (operation: ArchiveProgressOperation, detail: String) {
        switch edit {
        case .newFolder: (.creatingFolder, "")
        case .delete: (.deleting, "a.txt")
        case .rename: (.renaming, "a.txt")
        case .move: (.moving, "a.txt")
        case .add: (.adding, "added.txt")
        }
    }

    private func expectedNames(_ edit: Edit) -> Set<String> {
        switch edit {
        case .newFolder: ["a.txt", "b.txt", "folder/c.txt", String(localized: "名称未設定フォルダ") + "/"]
        case .delete: ["b.txt", "folder/c.txt"]
        case .rename: ["renamed.txt", "b.txt", "folder/c.txt"]
        case .move: ["folder/a.txt", "b.txt", "folder/c.txt"]
        case .add: ["a.txt", "b.txt", "folder/c.txt", "added.txt"]
        }
    }

    /// 失敗の警告。published なら、公開した後の読み直しだけが失敗したときのもの。
    @MainActor private func alert(_ edit: Edit, reason: String, published: Bool = false) -> NSAlert {
        edit == .add ? ArchiveWindowController.makeImportFailureAlert(reason, added: published)
            : ArchiveWindowController.makeEditFailureAlert(reason, published: published)
    }

    /// 五つの編集を `ending` で終わらせ、起きたことの順序と、終わった後の状態を確かめる。
    @MainActor private func assertEdits(_ ending: Ending) async throws {
        for edit in Edit.allCases {
            let label = "\(edit) \(ending)"
            let fixture = try ScenarioFixture.withEntries(["a.txt", "b.txt", "folder/c.txt"]), added = try fixture.file("added.txt")
            let (_, controller, recorder) = try await open(fixture)
            let before = try ScenarioFixture.digest(fixture.archive), gate = ScenarioGate()
            defer { gate.release() }
            let fails = ending == .failure || ending == .failureAfterCancellation, damages = ending == .reloadFailure, failure = Self.failure
            XCTAssertEqual(recorder.state, [], label)
            try ArchiveImportTransaction.didPublishForTesting.withValue({ url in
                if damages { Self.damage(url) }
            }) {
                try ArchiveImportTransaction.willCommitUpdaterForTesting.withValue({
                    gate.pauseOnce()
                    if fails { throw failure }
                }) { try start(edit, in: controller, adding: added) }
            }
            recorder.removeAll()

            // 始めた関数が戻った時点で、進捗シートも Task も用意できている。
            let task = try XCTUnwrap(controller.extractionTask, label), sheet = try XCTUnwrap(controller.editProgressSheet, label)
            recorder.watch(sheet)
            XCTAssertEqual(recorder.state, Self.editing, label)
            XCTAssertTrue(ExtractionProgressSheet.hasPendingSheet(on: controller.window), label)
            XCTAssertTrue(controller.hasWorkInFlight, label)
            let (operation, detail) = labels(edit)
            XCTAssertEqual(sheet.titleLabel.stringValue, operation.title(), label)
            XCTAssertEqual(sheet.detail, detail, label)

            try await scenarioWait { gate.isEntered }
            XCTAssertEqual(recorder.events, [], label)
            if ending == .cancellation || ending == .failureAfterCancellation {
                sheet.cancelExtraction(nil)
                // Progress の取消しハンドラは非同期に呼ばれる場合がある。
                try await scenarioWait { task.isCancelled }
            }
            gate.release()
            await task.value

            var expected = [Event(.closedSheet, Self.editing)], alert: NSAlert?
            switch ending {
            case .success:
                // 新しいフォルダの名前の編集は、操作が終わった後に始まる。
                if edit == .newFolder { expected.append(Event(.renaming, [])) }
            case .failure: alert = self.alert(edit, reason: ArchiveErrorText.describe(Self.failure))
            case .reloadFailure: alert = self.alert(edit, reason: ArchiveSession.reloadFailureMessage, published: true)
            case .cancellation: break
            // 取り消した後の失敗は、追加だけが知らせる。
            case .failureAfterCancellation:
                if edit == .add { alert = self.alert(edit, reason: ArchiveErrorText.describe(Self.failure)) }
            }
            // 警告は進捗シートを閉じた後、操作が終わる前に出す。
            if let alert { expected.append(Event(.alert(alert.messageText), Self.editing)) }
            XCTAssertEqual(recorder.events, expected, label)
            XCTAssertEqual(recorder.alerts.map(\.informativeText), [alert].compactMap { $0?.informativeText }, label)
            XCTAssertNil(controller.failureAlert, "取り出し以外の失敗は failureAlert に残さない: \(label)")
            XCTAssertEqual(recorder.state, [], label)
            XCTAssertFalse(controller.hasWorkInFlight, label)
            XCTAssertFalse(ExtractionProgressSheet.hasPendingSheet(on: controller.window), label)
            XCTAssertEqual(controller.outlineView.isRenaming, edit == .newFolder && ending == .success, label)
            switch ending {
            case .success: XCTAssertEqual(try names(fixture), expectedNames(edit), label)
            case .reloadFailure: break
            default: XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before, label)
            }
        }
    }

    @MainActor func testEditsCloseTheSheetAndFinishBeforeTheNewFolderIsRenamed() async throws { try await assertEdits(.success) }
    @MainActor func testEditFailuresAlertAfterTheSheetClosesAndBeforeTheOperationEnds() async throws { try await assertEdits(.failure) }
    @MainActor func testReloadFailuresAfterPublishingAlertInTheSameOrder() async throws { try await assertEdits(.reloadFailure) }
    @MainActor func testCancelledEditsFinishWithoutAlerts() async throws { try await assertEdits(.cancellation) }
    @MainActor func testOnlyAddingReportsAFailureAfterCancellation() async throws { try await assertEdits(.failureAfterCancellation) }

    /// 衝突の確認の前に進捗シートを閉じ、すべての回答の後に同じシートを出し直す。
    @MainActor func testProgressSheetReturnsAfterConflictsInMoveAndAdd() async throws {
        for edit in [Edit.move, .add] {
            let label = "\(edit)", conflicting = edit == .move ? "folder/a.txt" : "added.txt"
            let fixture = try ScenarioFixture.withEntries(["a.txt", conflicting, "folder/c.txt"]), added = try fixture.file("added.txt")
            let (_, controller, recorder) = try await open(fixture)
            let gate = ScenarioGate()
            defer { gate.release() }
            try ArchiveImportTransaction.willCommitUpdaterForTesting.withValue({ gate.pauseOnce() }) {
                try start(edit, in: controller, adding: added)
            }
            recorder.removeAll()
            let task = try XCTUnwrap(controller.extractionTask, label), sheet = try XCTUnwrap(controller.editProgressSheet, label)
            recorder.watch(sheet)
            try await scenarioWait { controller.conflictPrompt != nil }
            let prompt = try XCTUnwrap(controller.conflictPrompt)
            XCTAssertEqual(prompt.conflict.path, conflicting, label)
            XCTAssertFalse(ExtractionProgressSheet.hasPendingSheet(on: controller.window), label)
            prompt.alert.buttons[0].performClick(nil)
            try await scenarioWait { gate.isEntered }
            try await scenarioWait {
                ExtractionProgressSheet.hasPendingSheet(on: controller.window) || controller.window?.attachedSheet === sheet.window
            }
            recorder.watch(sheet)
            XCTAssertTrue(controller.editProgressSheet === sheet, label)
            gate.release()
            await task.value
            XCTAssertEqual(recorder.events, [Event(.closedSheet, Self.editing), Event(.alert(prompt.alert.messageText), Self.editing),
                                             Event(.closedSheet, Self.editing)], label)
            XCTAssertEqual(recorder.state, [], label)
        }
    }

    // MARK: - パスワード

    private static let settingPassword: Set<OperationRecorder.Flag> = [.task, .busy, .passwordEditor]

    /// 設定のシートが出るまで進め、そこまでの状態を確かめる。
    @MainActor private func startSettingPassword(_ controller: ArchiveWindowController, _ recorder: OperationRecorder) async throws
        -> (Task<Void, Never>, ArchivePasswordEditor) {
        let task = try XCTUnwrap(controller.extractionTask)
        // パスワードを入力し終えるまで、進捗シートは出さない。
        XCTAssertEqual(recorder.state, [.task, .busy])
        try await scenarioWait { controller.passwordEditor?.alert.window.sheetParent != nil }
        let editor = try XCTUnwrap(controller.passwordEditor)
        XCTAssertEqual(recorder.events, [Event(.alert(editor.alert.messageText), Self.settingPassword)])
        return (task, editor)
    }

    @MainActor func testSettingThePasswordShowsTheSheetAfterTheEditorAndReportsInOrder() async throws {
        for ending in [Ending.success, .failure, .reloadFailure, .cancellation, .failureAfterCancellation] {
            let label = "\(ending)"
            let fixture = try ScenarioFixture.withEntries(["a.txt"])
            let (_, controller, recorder) = try await open(fixture)
            let before = try ScenarioFixture.digest(fixture.archive), gate = ScenarioGate()
            defer { gate.release() }
            let fails = ending == .failure || ending == .failureAfterCancellation, damages = ending == .reloadFailure, failure = Self.failure
            ArchiveImportTransaction.didPublishForTesting.withValue({ url in
                if damages { Self.damage(url) }
            }) {
                ArchiveImportTransaction.willCommitUpdaterForTesting.withValue({
                    gate.pauseOnce()
                    if fails { throw failure }
                }) { controller.setArchivePassword(nil) }
            }
            let (task, editor) = try await startSettingPassword(controller, recorder), fields = try XCTUnwrap(editor.fields)
            fields.passwordField.stringValue = "secret"
            fields.verifyField.stringValue = "secret"
            editor.refreshValidation()
            editor.alert.buttons[0].performClick(nil)
            try await scenarioWait { gate.isEntered }
            let sheet = try XCTUnwrap(controller.editProgressSheet, label)
            recorder.watch(sheet)
            XCTAssertEqual(recorder.state, Self.editing, label)
            XCTAssertEqual(sheet.titleLabel.stringValue, String(localized: "アーカイブを書き直し中…"), label)
            XCTAssertTrue(fields.passwordField.stringValue.isEmpty && fields.verifyField.stringValue.isEmpty, label)
            if ending == .cancellation || ending == .failureAfterCancellation {
                sheet.cancelExtraction(nil)
                try await scenarioWait { task.isCancelled }
            }
            gate.release()
            await task.value

            var expected = [Event(.alert(editor.alert.messageText), Self.settingPassword), Event(.closedSheet, Self.editing)]
            if ending == .failure || ending == .reloadFailure {
                let alert = ending == .failure
                    ? ArchiveWindowController.makeEditFailureAlert(ArchiveErrorText.describe(Self.failure))
                    : ArchiveWindowController.makeEditFailureAlert(ArchiveSession.reloadFailureMessage, published: true)
                expected.append(Event(.alert(alert.messageText), Self.editing))
                XCTAssertEqual(recorder.alerts.last?.informativeText, alert.informativeText, label)
            }
            XCTAssertEqual(recorder.events, expected, label)
            XCTAssertNil(controller.failureAlert, label)
            XCTAssertEqual(recorder.state, [], label)
            switch ending {
            case .success: XCTAssertThrowsError(try ScenarioFixture.contents(fixture.archive), label)
            case .reloadFailure: break
            default: XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before, label)
            }
        }
    }

    /// 入力の検査で断るときは、設定のシートの後始末より先に知らせる。
    @MainActor func testRejectedPasswordAlertsBeforeTheEditorIsDiscarded() async throws {
        let (_, controller, recorder) = try await open(ScenarioFixture.withEntries(["a.txt"]))
        controller.setArchivePassword(nil)
        let (task, editor) = try await startSettingPassword(controller, recorder), fields = try XCTUnwrap(editor.fields)
        fields.passwordField.stringValue = "secret"
        fields.verifyField.stringValue = "different"
        editor.alert.window.sheetParent?.endSheet(editor.alert.window, returnCode: .alertFirstButtonReturn)
        await task.value
        let alert = ArchiveWindowController.makeEditFailureAlert(String(localized: "パスワードが一致しません。"))
        XCTAssertEqual(recorder.events, [Event(.alert(editor.alert.messageText), Self.settingPassword),
                                         Event(.alert(alert.messageText), Self.settingPassword)])
        XCTAssertEqual(recorder.alerts.last?.informativeText, alert.informativeText)
        XCTAssertTrue(fields.passwordField.stringValue.isEmpty && fields.verifyField.stringValue.isEmpty)
        XCTAssertEqual(recorder.state, [])
    }

    @MainActor func testCancellingThePasswordEditorFinishesWithoutSheetOrAlert() async throws {
        for byController in [false, true] {
            let fixture = try ScenarioFixture.withEntries(["a.txt"]), before = try ScenarioFixture.digest(fixture.archive)
            let (_, controller, recorder) = try await open(fixture)
            controller.setArchivePassword(nil)
            let (task, editor) = try await startSettingPassword(controller, recorder), fields = try XCTUnwrap(editor.fields)
            fields.passwordField.stringValue = "secret"
            if byController { controller.cancelExtraction() } else { editor.alert.buttons[1].performClick(nil) }
            await task.value
            XCTAssertEqual(recorder.events, [Event(.alert(editor.alert.messageText), Self.settingPassword)], "\(byController)")
            XCTAssertTrue(fields.passwordField.stringValue.isEmpty, "\(byController)")
            XCTAssertEqual(recorder.state, [], "\(byController)")
            XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before, "\(byController)")
        }
    }

    // MARK: - 取り出し

    @MainActor private func extract(_ path: String, from document: ArchiveDocument, _ controller: ArchiveWindowController, to destination: URL,
                                    showProgress: Bool = true, didWrite: (@Sendable (Int) -> Void)? = nil) throws -> Task<Void, Never> {
        let session = try XCTUnwrap(document.session)
        let items = ArchiveEntryPayload.payloads(for: [try controller.displayedNode(path)], session: session, generation: session.generation)
        controller.startExtraction(items, session: session, destination: destination, showProgress: showProgress,
                                   entryCount: 1, didWrite: didWrite)
        return try XCTUnwrap(controller.extractionTask)
    }

    @MainActor func testExtractionClosesItsOwnSheetAndTracksOnlyItsFailureAlert() async throws {
        let extracting: Set<OperationRecorder.Flag> = [.task, .busy, .extractionSheet]
        for ending in [Ending.success, .failure, .cancellation] {
            let label = "\(ending)", fixture = try ScenarioFixture.withEntries(["a.txt"])
            let (document, controller, recorder) = try await open(fixture), gate = ScenarioGate()
            defer { gate.release() }
            // フォルダでない保存先は開けず、取り出しを始める前に失敗する。
            let output = try ending == .failure ? fixture.file("out") : fixture.folder("out"), pauses = ending == .cancellation
            let task = try extract("a.txt", from: document, controller, to: output, didWrite: { _ in if pauses { gate.pauseOnce() } })
            let sheet = try XCTUnwrap(controller.extractionSheet, label)
            recorder.watch(sheet)
            XCTAssertEqual(recorder.state, extracting, label)
            XCTAssertEqual(sheet.titleLabel.stringValue, ArchiveProgressOperation.expandingArchive("archive.zip").title(), label)
            XCTAssertEqual(sheet.detail, "a.txt", label)
            XCTAssertEqual(sheet.progress.totalUnitCount, 1, label)
            if ending == .cancellation {
                try await scenarioWait { gate.isEntered }
                sheet.cancelExtraction(nil)
                try await scenarioWait { task.isCancelled }
                gate.release()
            }
            await task.value
            let title = ArchiveWindowController.makeFailureAlert("").messageText
            XCTAssertEqual(recorder.events, [Event(.closedSheet, extracting)]
                + (ending == .failure ? [Event(.alert(title), extracting)] : []), label)
            XCTAssertTrue(controller.failureAlert === recorder.alerts.last, label)
            XCTAssertEqual(controller.failureAlert != nil, ending == .failure, label)
            XCTAssertEqual(recorder.state, [], label)
            if ending == .success {
                XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("a.txt")), Data("a.txt".utf8), label)
            }
        }
    }

    @MainActor func testExtractionWithoutProgressSheetReportsTheSameWay() async throws {
        for fails in [false, true] {
            let fixture = try ScenarioFixture.withEntries(["a.txt"]), (document, controller, recorder) = try await open(fixture)
            let task = try extract("a.txt", from: document, controller, to: fails ? fixture.file("out") : fixture.folder("out"),
                                   showProgress: false)
            XCTAssertEqual(recorder.state, [.task, .busy], "\(fails)")
            await task.value
            XCTAssertEqual(recorder.events,
                           fails ? [Event(.alert(ArchiveWindowController.makeFailureAlert("").messageText), [.task, .busy])] : [], "\(fails)")
            XCTAssertEqual(recorder.state, [], "\(fails)")
        }
    }

    // MARK: - 別名で保存と変換

    /// 保存先を選ぶ代わりに行うこと。
    private enum Choice: CaseIterable { case destination, failure, cancellation, failureAfterCancellation }

    /// 保存先の選択を `choice` に置き換える。取消しは、操作の Task を直接取り消してから失敗させる。
    @MainActor private func answer(_ creator: ArchiveCreationController, with choice: Choice, destination: URL,
                                   controller: ArchiveWindowController, recorder: OperationRecorder, state: Set<OperationRecorder.Flag>) {
        XCTAssertNil(creator.savePanel)
        creator.destinationHandler = { save, parent in
            XCTAssertTrue(parent === controller.window)
            XCTAssertEqual(recorder.state, state, "\(choice)")
            switch choice {
            case .destination:
                save.formatPopup.selectItem(at: try XCTUnwrap(ArchiveSavePanelController.formats.firstIndex(of: .zip)))
                save.changeFormat(save.formatPopup)
                return destination
            case .failure: throw Self.failure
            case .cancellation: throw CancellationError()
            case .failureAfterCancellation:
                controller.extractionTask?.cancel()
                throw Self.failure
            }
        }
    }

    /// 暗号化した書庫を使い、鍵の問い合わせで止めている間に保存先の選択を差し替える。
    @MainActor private func startSavingAs(store: ArchivePreferencesStore, gate: AsyncGate) async throws
        -> (ScenarioFixture, ArchiveDocument, ArchiveWindowController, OperationRecorder) {
        let fixture = try ScenarioFixture(), source = fixture.root.appendingPathComponent("locked.zip")
        var options = WriterOptions()
        options.password = "known"
        let writer = try ArchiveWriter.create(url: source, options: options)
        try writer.add(data: Data("contents".utf8), as: "secret.txt")
        try writer.finish()
        let (document, controller, recorder) = try await open(fixture, url: source, store: store)
        try XCTUnwrap(document.session).setPasswordPrompt { _ in
            try await gate.wait()
            return "known"
        }
        controller.saveArchiveAs(nil)
        XCTAssertEqual(recorder.state, [.task, .busy])
        XCTAssertNil(controller.editProgressSheet)
        return (fixture, document, controller, recorder)
    }

    @MainActor func testSaveAsReportsFailureBeforeTheOperationEnds() async throws {
        let defaults = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: defaults.defaults)
        for choice in Choice.allCases {
            let label = "\(choice)", gate = AsyncGate()
            let (fixture, document, controller, recorder) = try await startSavingAs(store: store, gate: gate)
            let task = try XCTUnwrap(controller.extractionTask), source = document.fileURL
            try await scenarioWait { controller.creationController != nil }
            let destination = fixture.root.appendingPathComponent("saved.zip")
            answer(try XCTUnwrap(controller.creationController), with: choice, destination: destination, controller: controller,
                   recorder: recorder, state: [.task, .busy, .creator])
            await gate.release()
            await task.value
            // 保存の後始末は、失敗を知らせる前に済んでいる。
            XCTAssertEqual(recorder.events, choice == .failure
                ? [Event(.applicationError(Self.creationFailureReason), [.task, .busy])] : [], label)
            XCTAssertEqual(recorder.state, [], label)
            XCTAssertEqual(document.fileURL?.lastPathComponent, (choice == .destination ? destination : source)?.lastPathComponent, label)
            XCTAssertEqual(FileManager.default.fileExists(atPath: destination.path), choice == .destination, label)
        }
        withExtendedLifetime(defaults) {}
    }

    /// 保存を始める前に取り消しても、保存パネルや警告を出さずに終わる。
    @MainActor func testCancellingSaveAsBeforeItStartsFinishesQuietly() async throws {
        let defaults = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: defaults.defaults)
        for waits in [false, true] {
            let gate = AsyncGate()
            let (fixture, document, controller, recorder) = try await startSavingAs(store: store, gate: gate)
            let task = try XCTUnwrap(controller.extractionTask), source = document.fileURL
            if waits { try await scenarioWait { controller.creationController != nil } }
            controller.cancelExtraction()
            await gate.release()
            await task.value
            XCTAssertEqual(recorder.events, [], "\(waits)")
            XCTAssertEqual(recorder.state, [], "\(waits)")
            XCTAssertEqual(document.fileURL, source, "\(waits)")
            withExtendedLifetime(fixture) {}
        }
        withExtendedLifetime(defaults) {}
    }

    @MainActor func testConversionKeepsItsCreatorUntilTheFailureIsReported() async throws {
        let defaults = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: defaults.defaults)
        let converting: Set<OperationRecorder.Flag> = [.task, .busy, .creator]
        for choice in Choice.allCases {
            let label = "\(choice)", fixture = try ScenarioFixture.withEntries(["old.txt"], readOnly: true)
            let destination = fixture.root.appendingPathComponent("converted.zip"), before = try ScenarioFixture.digest(fixture.archive)
            let (_, controller, recorder) = try await open(fixture, store: store)
            closeCreatedDocumentAfterTest(at: destination)
            controller.startImport(urls: [try fixture.file("added.txt")], incoming: nil, folder: "")
            let confirmation = try XCTUnwrap(controller.conversionConfirmation, label)
            XCTAssertEqual(recorder.state, [.busy], label)
            try await scenarioWait { confirmation.window.sheetParent != nil }
            confirmation.buttons[0].performClick(nil)
            // 確認のボタンから同期的に始まり、進捗シートは作成側が出す。
            let task = try XCTUnwrap(controller.extractionTask, label)
            XCTAssertEqual(recorder.state, converting, label)
            answer(try XCTUnwrap(controller.creationController), with: choice, destination: destination, controller: controller,
                   recorder: recorder, state: converting)
            confirmation.window.orderOut(nil)
            await task.value
            XCTAssertEqual(recorder.events, [Event(.alert(confirmation.messageText), [.busy])] + (choice == .failure
                ? [Event(.applicationError(Self.creationFailureReason), converting)] : []), label)
            XCTAssertEqual(recorder.state, [], label)
            XCTAssertEqual(try ScenarioFixture.digest(fixture.archive), before, label)
            XCTAssertEqual(FileManager.default.fileExists(atPath: destination.path), choice == .destination, label)
            if choice == .destination {
                try await scenarioWait {
                    NSDocumentController.shared.documents.contains { $0.fileURL == destination && !$0.windowControllers.isEmpty }
                }
                XCTAssertEqual(try ScenarioFixture.contents(destination), ["old.txt": Data("old.txt".utf8), "added.txt": Data("added".utf8)])
            }
        }
        withExtendedLifetime(defaults) {}
    }

    /// 変換が `url` に作って開いた文書を、teardown で閉じる。
    @MainActor private func closeCreatedDocumentAfterTest(at url: URL) {
        addTeardownBlock { @MainActor in
            for case let document as ArchiveDocument in NSDocumentController.shared.documents where document.fileURL == url {
                document.close()
                await document.undoCleanup?.value
                await document.materializationCleanup?.value
                await document.sessionCleanup?.value
            }
        }
    }
}
