import AppKit
import KaitoKit
import QuickLookUI
import XCTest
@testable import KaitoFinder

nonisolated final class ArchiveDocumentOpeningTests: XCTestCase {
    private func fixtureDirectory() throws -> ArchiveTestDirectory {
        let directory = try ArchiveTestDirectory()
        try FileManager.default.createDirectory(at: directory.url.appendingPathComponent("nested/deeper"),
                                                withIntermediateDirectories: true)
        for name in ["nested/deeper/one.txt", "nested/deeper/two.txt", "note.txt"] {
            try Data(name.utf8).write(to: directory.url.appendingPathComponent(name))
        }
        return directory
    }

    @MainActor func testZIPOpensThroughDocumentController() async throws {
        let directory = try fixtureDirectory(), archive = directory.url.appendingPathComponent("opening.zip")
        try directory.run(ExternalTool.zip, ["-q", "-D", archive.path,
                                           "nested/deeper/one.txt", "nested/deeper/two.txt", "note.txt"])
        try await assertOpensThroughDocumentController(archive, in: directory)
    }

    @MainActor func testTGZOpensThroughDocumentController() async throws {
        let directory = try fixtureDirectory(), archive = directory.url.appendingPathComponent("opening.tgz")
        try directory.run(ExternalTool.bsdtar, ["--no-mac-metadata", "--no-xattrs", "-czf", archive.path,
                                              "nested", "note.txt"])
        try await assertOpensThroughDocumentController(archive, in: directory)
    }

    @MainActor func testRARSFXOpensThroughDocumentController() async throws {
        let fixtures = TestPaths.kaitoKitFixtures.appendingPathComponent("rar13")
        let first = try XCTUnwrap(Data(base64Encoded: Data(contentsOf: fixtures.appendingPathComponent("split.rar.b64")), options: .ignoreUnknownCharacters))
        let continuation = try XCTUnwrap(Data(base64Encoded: Data(contentsOf: fixtures.appendingPathComponent("split.r00.b64")), options: .ignoreUnknownCharacters))
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("opening.exe")
        var stub = Data(repeating: 0, count: 64)
        stub[0] = 0x4d
        stub[1] = 0x5a
        stub[2] = 64
        stub[4] = 1
        stub.replaceSubrange(28..<32, with: Data("RSFX".utf8))
        try (stub + first).write(to: archive)
        try continuation.write(to: directory.url.appendingPathComponent("opening.r00"))
        try requireDocumentTypeLookup(archive)
        try await assertOpensThroughDocumentController(archive, in: directory, expectedTopLevelPaths: ["compressed.txt", "stored.txt"])
    }

    @MainActor func testOrdinaryEXEIsNotClassifiedAsAnArchive() throws {
        let directory = try ArchiveTestDirectory(), executable = directory.url.appendingPathComponent("ordinary.exe")
        try Data([0x4d, 0x5a, 0, 0]).write(to: executable)
        let type = try? NSDocumentController.shared.typeForContents(of: executable)
        XCTAssertNotEqual(type, ArchiveDocumentController.splitVolumeType)
    }

    @MainActor func testInvalidZIPReturnsLocalizedDocumentErrorWithUnderlyingKaitoError() async throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("bad.zip")
        try Data("not an archive".utf8).write(to: archive)
        try requireDocumentTypeLookup(archive)
        let (document, error) = await withCheckedContinuation {
            (continuation: CheckedContinuation<(NSDocument?, (any Error)?), Never>) in
            NSDocumentController.shared.openDocument(withContentsOf: archive, display: false) { document, _, error in
                continuation.resume(returning: (document, error))
            }
        }
        defer { document?.close() }
        XCTAssertNil(document)
        let failure = try XCTUnwrap(error) as NSError
        XCTAssertEqual(failure.domain, "com.shunnag.KaitoFinder.document")
        XCTAssertEqual(failure.code, 1)
        XCTAssertTrue(failure.localizedDescription.contains(
            ArchiveAlertText.informativeText(ArchiveErrorText.describe(KaitoError.unsupportedFormat))))
        XCTAssertFalse(failure.localizedDescription.contains("Unsupported archive format"))
        XCTAssertEqual(failure.localizedFailureReason,
                       ArchiveAlertText.informativeText(ArchiveErrorText.describe(KaitoError.unsupportedFormat)))
        var underlying = failure
        var foundUnsupportedFormat = false
        for _ in 0..<2 {
            guard let next = underlying.userInfo[NSUnderlyingErrorKey] as? NSError else { break }
            if let kaitoError = next as? KaitoError, case .unsupportedFormat = kaitoError {
                foundUnsupportedFormat = true
                break
            }
            underlying = next
        }
        XCTAssertTrue(foundUnsupportedFormat, "Expected KaitoError.unsupportedFormat in the underlying error chain")
    }

    @MainActor func testInvalidZIPReadWrapsFailureBeforeInstallingSession() throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("bad.zip")
        try Data("not an archive".utf8).write(to: archive)
        let document = ArchiveDocument()
        defer { document.close() }
        XCTAssertThrowsError(try document.read(from: archive, ofType: "public.zip-archive")) { error in
            let failure = error as NSError
            XCTAssertEqual(failure.domain, "com.shunnag.KaitoFinder.document")
            XCTAssertEqual(failure.code, 1)
            XCTAssertEqual(failure.localizedDescription, String(localized: "アーカイブを開けませんでした"))
            XCTAssertEqual(failure.localizedFailureReason,
                           ArchiveAlertText.informativeText(ArchiveErrorText.describe(KaitoError.unsupportedFormat)))
            XCTAssertTrue(failure.userInfo[NSUnderlyingErrorKey] is KaitoError)
        }
        XCTAssertNil(document.session)
        XCTAssertFalse(document.isPasswordLocked)
    }

    @MainActor func testHeaderEncryptedReadKeepsLockedDocumentWithoutPresentingPrompt() throws {
        let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent("locked.7z")
        try Data("secret".utf8).write(to: directory.url.appendingPathComponent("secret.txt"))
        try directory.run(ExternalTool.sevenZip, ["a", "-bd", "-y", "-pfixture-password", "-mhe=on", archive.path, "secret.txt"])
        let document = ArchiveDocument()
        defer { document.close() }
        try document.read(from: archive, ofType: "org.7-zip.7-zip-archive")
        XCTAssertTrue(document.isPasswordLocked)
        XCTAssertEqual(document.lockedURL, archive)
        XCTAssertNil(document.session)
        XCTAssertTrue(document.windowControllers.isEmpty)
    }

    @MainActor func testLaunchArgumentsReportMissingPathAndContinueOpeningFixture() async throws {
        let directory = try fixtureDirectory(), archive = directory.url.appendingPathComponent("launch.zip")
        let missing = directory.url.appendingPathComponent("missing.zip")
        try directory.run(ExternalTool.zip, ["-q", "-D", archive.path, "note.txt"])
        try requireDocumentTypeLookup(archive)
        let suite = try ArchivePreferencesTestDefaults()
        let delegate = AppDelegate(preferencesStore: ArchivePreferencesStore(defaults: suite.defaults))
        addTeardownBlock { @MainActor in
            for document in NSDocumentController.shared.documents where document.fileURL == archive {
                document.close()
                if let document = document as? ArchiveDocument {
                    await document.undoCleanup?.value
                    await document.materializationCleanup?.value
                    await document.sessionCleanup?.value
                }
            }
            withExtendedLifetime(directory) {}
        }
        var presented: [NSError] = []
        let hadFiles = delegate.openLaunchArguments([missing.path, archive.path]) { presented.append($0) }
        XCTAssertTrue(hadFiles)
        XCTAssertEqual(presented.count, 1)
        if let error = presented.first {
            XCTAssertEqual(error.domain, NSCocoaErrorDomain)
            XCTAssertEqual(error.code, NSFileNoSuchFileError)
            XCTAssertEqual(error.userInfo[NSFilePathErrorKey] as? String, missing.path)
            XCTAssertEqual(error.userInfo[NSURLErrorKey] as? URL, missing)
        }
        try await waitUntil(timeout: .seconds(5), "渡した書庫の文書とウインドウが開くこと") {
            NSDocumentController.shared.documents.contains {
                $0.fileURL == archive && $0.windowControllers.first?.window != nil
            }
        }
        let document = try XCTUnwrap(NSDocumentController.shared.documents.first { $0.fileURL == archive } as? ArchiveDocument)
        XCTAssertNotNil(document.session)
        XCTAssertNotNil(document.windowControllers.first?.window)
    }

    @MainActor func testAssociatedOpenSuppressesAndClosesWelcomeWithoutChangingDocumentOpening() async throws {
        let directory = try fixtureDirectory(), archive = directory.url.appendingPathComponent("associated.zip")
        try directory.run(ExternalTool.zip, ["-q", "-D", archive.path, "note.txt"])
        try requireDocumentTypeLookup(archive)
        let suite = try ArchivePreferencesTestDefaults()
        let delegate = AppDelegate(preferencesStore: ArchivePreferencesStore(defaults: suite.defaults))
        addTeardownBlock { @MainActor in
            delegate.welcomeWindowController?.close()
            for document in NSDocumentController.shared.documents where document.fileURL == archive {
                document.close()
                if let document = document as? ArchiveDocument {
                    await document.undoCleanup?.value
                    await document.materializationCleanup?.value
                    await document.sessionCleanup?.value
                }
            }
            withExtendedLifetime(directory) {}
        }
        delegate.showWelcome(nil)
        XCTAssertTrue(delegate.welcomeWindowController?.window?.isVisible == true)
        let controller = try XCTUnwrap(NSDocumentController.shared as? ArchiveDocumentController)
        controller.openDocument(withContentsOf: archive, display: true) { _, _, error in XCTAssertNil(error) }
        XCTAssertFalse(delegate.welcomeWindowController?.window?.isVisible == true)
        XCTAssertTrue(controller.hasPendingDisplayRequests)
        XCTAssertFalse(delegate.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        XCTAssertFalse(delegate.welcomeWindowController?.window?.isVisible == true)

        try await waitUntil(timeout: .seconds(5), "渡した書庫の文書とウインドウが開くこと") {
            NSDocumentController.shared.documents.contains {
                $0.fileURL == archive && $0.windowControllers.first?.window != nil
            }
        }
        let document = try XCTUnwrap(NSDocumentController.shared.documents.first { $0.fileURL == archive } as? ArchiveDocument)
        XCTAssertNotNil(document.session)
        XCTAssertNotNil(document.windowControllers.first?.window)
    }

    @MainActor func testMissingLaunchArgumentKeepsWelcomeEligibleAndIgnoresOptions() throws {
        let directory = try ArchiveTestDirectory(), missing = directory.url.appendingPathComponent("missing.zip")
        let suite = try ArchivePreferencesTestDefaults()
        let delegate = AppDelegate(preferencesStore: ArchivePreferencesStore(defaults: suite.defaults))
        var presented: [NSError] = []
        let hadFiles = delegate.openLaunchArguments(["-ignored-option", missing.path]) { presented.append($0) }
        XCTAssertFalse(hadFiles)
        XCTAssertEqual(presented.count, 1)
        XCTAssertEqual(presented.first?.domain, NSCocoaErrorDomain)
        XCTAssertEqual(presented.first?.code, NSFileNoSuchFileError)
        XCTAssertEqual(presented.first?.userInfo[NSFilePathErrorKey] as? String, missing.path)
        XCTAssertEqual(presented.first?.userInfo[NSURLErrorKey] as? URL, missing)
        delegate.showWelcomeForLaunch(Notification(name: NSApplication.didFinishLaunchingNotification,
            userInfo: [NSApplication.launchIsDefaultUserInfoKey: true]), argumentsHadFiles: hadFiles)
        defer { delegate.welcomeWindowController?.close() }
        XCTAssertEqual(delegate.welcomeWindowController?.window?.isVisible, true)
    }

    @MainActor func testLaunchOptionValuesAreIgnoredAndKeepWelcomeEligible() throws {
        let suite = try ArchivePreferencesTestDefaults()
        let delegate = AppDelegate(preferencesStore: ArchivePreferencesStore(defaults: suite.defaults))
        for arguments in [["-NSDocumentRevisionsDebugMode", "YES", "-last"], ["-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"],
                          ["--level", "1"], ["--", "missing-" + UUID().uuidString], ["--"]] {
            var presented: [NSError] = []
            XCTAssertFalse(delegate.openLaunchArguments(arguments) { presented.append($0) }, "\(arguments)")
            XCTAssertEqual(presented, [], "\(arguments)")
        }
        var presented: [NSError] = []
        let hadFiles = delegate.openLaunchArguments(["-ApplePersistenceIgnoreState", "YES"]) { presented.append($0) }
        XCTAssertFalse(hadFiles)
        XCTAssertEqual(presented, [])
        delegate.showWelcomeForLaunch(Notification(name: NSApplication.didFinishLaunchingNotification,
            userInfo: [NSApplication.launchIsDefaultUserInfoKey: true]), argumentsHadFiles: hadFiles)
        defer { delegate.welcomeWindowController?.close() }
        XCTAssertEqual(delegate.welcomeWindowController?.window?.isVisible, true)
    }

    @MainActor func testExistingArchiveNameAfterLaunchOptionIsOpened() async throws {
        let directory = try fixtureDirectory(), archive = directory.url.appendingPathComponent("launch.zip")
        try directory.run(ExternalTool.zip, ["-q", "-D", archive.path, "note.txt"])
        try requireDocumentTypeLookup(archive)
        let suite = try ArchivePreferencesTestDefaults()
        let delegate = AppDelegate(preferencesStore: ArchivePreferencesStore(defaults: suite.defaults))
        // 相対名の URL は作業ディレクトリ（/private/var/…）を基点にするため、シンボリックリンクを解決して比べる。
        let expected = archive.resolvingSymlinksInPath().path
        func openedDocument() -> ArchiveDocument? {
            NSDocumentController.shared.documents.first { $0.fileURL?.resolvingSymlinksInPath().path == expected } as? ArchiveDocument
        }
        addTeardownBlock { @MainActor in
            if let document = openedDocument() {
                document.close()
                await document.undoCleanup?.value
                await document.materializationCleanup?.value
                await document.sessionCleanup?.value
            }
            withExtendedLifetime(directory) {}
        }
        let missing = "missing-" + UUID().uuidString
        var presented: [NSError] = [], hadFiles = false
        do {
            // "/" を含まない名前が実在する場合を作る。引数の解釈は同期なので、作業ディレクトリはすぐに戻す。
            let manager = FileManager.default, previous = manager.currentDirectoryPath
            XCTAssertTrue(manager.changeCurrentDirectoryPath(directory.url.path))
            defer { XCTAssertTrue(manager.changeCurrentDirectoryPath(previous)) }
            hadFiles = delegate.openLaunchArguments(["-foo", archive.lastPathComponent, missing]) { presented.append($0) }
        }
        XCTAssertTrue(hadFiles)
        XCTAssertEqual(presented.map { ($0.userInfo[NSURLErrorKey] as? URL)?.lastPathComponent }, [missing])
        try await waitUntil(timeout: .seconds(5), "渡した書庫の文書とウインドウが開くこと") {
            openedDocument()?.windowControllers.first?.window != nil
        }
        XCTAssertNotNil(openedDocument()?.session)
    }

    @MainActor func testMissingLaunchNameIsReportedUnlessItIsTheFirstOptionValue() throws {
        let suite = try ArchivePreferencesTestDefaults()
        let delegate = AppDelegate(preferencesStore: ArchivePreferencesStore(defaults: suite.defaults))
        let value = "value-" + UUID().uuidString, missing = "missing-" + UUID().uuidString
        for arguments in [[missing], [missing, "-foo", value], ["-foo", value, missing]] {
            var presented: [NSError] = []
            XCTAssertFalse(delegate.openLaunchArguments(arguments) { presented.append($0) }, "\(arguments)")
            XCTAssertEqual(presented.map(\.domain), [NSCocoaErrorDomain], "\(arguments)")
            XCTAssertEqual(presented.map(\.code), [NSFileNoSuchFileError], "\(arguments)")
            XCTAssertEqual(presented.map { $0.userInfo[NSURLErrorKey] as? URL }, [URL(fileURLWithPath: missing)], "\(arguments)")
        }
    }

    private func requireDocumentTypeLookup(_ url: URL) throws {
        do { _ = try url.resourceValues(forKeys: [.contentTypeKey]) }
        catch {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            guard underlying?.domain == NSOSStatusErrorDomain, underlying?.code == -10813 else { throw error }
            throw XCTSkip("LaunchServicesがファイル型を返せません。sandbox外で文書オープンを再検証してください。")
        }
    }

    @MainActor func testQuickLookForSelectedZIPRowSurvivesForegroundAsyncLoading() async throws {
        let directory = try fixtureDirectory(), archive = directory.url.appendingPathComponent("preview.zip")
        // 行 0 が仮想フォルダではなく、プレビュー可能なファイルになる ZIP を開く。
        try directory.run(ExternalTool.zip, ["-q", "-D", archive.path, "note.txt"])
        try await assertQuickLook(archive, in: directory, name: "note.txt", expected: Data("note.txt".utf8))
    }

    @MainActor func testQuickLookForXZAndLegacyZstandardZIPRows() async throws {
        let fixtures = TestPaths.kaitoKitFixtures.appendingPathComponent("zip-modern")
        let expected = Data(String(repeating: "XZ and Zstandard ZIP interoperability 日本語\n", count: 800).utf8)
        for name in ["xz.zip", "xz-aes.zip", "xz-zipcrypto.zip", "zstd20.zip", "zstd-aes20.zip"] {
            let directory = try ArchiveTestDirectory(), archive = directory.url.appendingPathComponent(name)
            let encoded = try Data(contentsOf: fixtures.appendingPathComponent(name + ".b64"))
            try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)).write(to: archive)
            try await assertQuickLook(archive, in: directory, name: "payload.txt", expected: expected,
                                      password: "KaitoFixture")
        }
    }

    @MainActor private func assertQuickLook(_ archive: URL, in directory: ArchiveTestDirectory,
                                            name: String, expected: Data, password: String? = nil) async throws {
        NSApp.activate()
        let controller = try await assertOpensThroughDocumentController(archive, in: directory,
            expectedTopLevelPaths: [name])
        if let password {
            let document = try XCTUnwrap(controller.document as? ArchiveDocument)
            document.session?.setPasswordPrompt(PasswordPrompts.fixed(password))
        }
        let window = try XCTUnwrap(controller.window)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(controller.outlineView)
        try await requireActiveApplication("テスト host が前面になれない環境では QuickLookUI の非同期読み込みを起こせない")
        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        try performMenuItem(menuItem(#selector(NSText.selectAll(_:)), in: mainMenu))
        XCTAssertEqual(controller.outlineView.selectedRow, 0)
        let previewCommand = try menuItem(#selector(ArchiveWindowController.togglePreviewPanel(_:)), in: mainMenu)
        try performMenuItem(previewCommand)

        // 前面時の QuickLookUI の非同期読み込みと、main actor での URL 公開を両方進める。
        let previewDeadline = Date().addingTimeInterval(1.5)
        while Date() < previewDeadline {
            runMainRunLoop(until: min(previewDeadline, Date().addingTimeInterval(0.01)))
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared()?.isVisible == true)
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        XCTAssertTrue(panel.currentController as AnyObject? === controller)
        let previewURL = try XCTUnwrap(controller.previewPanel(panel, previewItemAt: 0)?.previewItemURL)
        XCTAssertEqual(try Data(contentsOf: previewURL), expected)
        try performMenuItem(previewCommand)
        try await waitUntil(pumpingRunLoop: .default, timeout: .seconds(2), "プレビューのパネルが閉じること") { !panel.isVisible }
        XCTAssertFalse(panel.isVisible)
    }

    @MainActor func testDocumentCreationDisablesConcurrentReading() {
        // 並行読み込みでは AppKit が @MainActor の initializer を "NSDocumentController Opening" queue で呼び、
        // 計測した EXC_BREAKPOINT/SIGTRAP になる。
        XCTAssertFalse(ArchiveDocument.canConcurrentlyReadDocuments(ofType: "public.zip-archive"))
    }

    @MainActor private func runMainRunLoop(until date: Date) {
        RunLoop.main.run(until: date)
    }

    @MainActor @discardableResult private func assertOpensThroughDocumentController(
        _ url: URL, in directory: ArchiveTestDirectory, expectedTopLevelPaths: [String] = ["nested", "note.txt"]
    ) async throws -> ArchiveWindowController {
        let (openedDocument, error) = await withCheckedContinuation {
            (continuation: CheckedContinuation<(NSDocument?, (any Error)?), Never>) in
            NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { document, _, error in
                continuation.resume(returning: (document, error))
            }
        }
        XCTAssertNil(error)
        let document = try XCTUnwrap(openedDocument as? ArchiveDocument)
        addTeardownBlock { @MainActor in
            document.close()
            await document.undoCleanup?.value
            await document.materializationCleanup?.value
            await document.sessionCleanup?.value
            XCTAssertFalse(NSDocumentController.shared.documents.contains { $0 === document })
            withExtendedLifetime(directory) {}
        }
        XCTAssertTrue(NSDocumentController.shared.documents.contains { $0 === document })
        XCTAssertEqual(document.fileURL, url)
        XCTAssertNotNil(document.windowControllers.first?.window)
        let controller = try XCTUnwrap(document.windowControllers.first as? ArchiveWindowController)
        let outlineView = controller.outlineView
        func topLevelPaths() -> [String] {
            (0..<outlineView.numberOfRows).compactMap { row in
                guard outlineView.level(forRow: row) == 0 else { return nil }
                return (outlineView.item(atRow: row) as? EntryNode)?.path
            }.sorted()
        }
        try await waitUntil(timeout: .seconds(5), "最上位の項目が揃うこと: \(topLevelPaths()), 期待 \(expectedTopLevelPaths)") {
            topLevelPaths() == expectedTopLevelPaths
        }
        XCTAssertEqual(topLevelPaths(), expectedTopLevelPaths)
        return controller
    }
}
