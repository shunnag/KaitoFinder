import AppKit
import Darwin

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate {
    /// アプリに一つの文書コントローラ。最初に作った instance が NSDocumentController.shared になるため、main() が真っ先に作る。
    static let sharedDocumentController = ArchiveDocumentController()
    private let documentController: ArchiveDocumentController
    private let passwordVault: ArchivePasswordVault
    private var columnsMenu: NSMenu?
    // bundle を注入するのはメニューの文言だけ（WordingAcceptanceTests が言語ごとに検証する）。
    // このファイルのアラートとエラー文は .main のままでよい。
    private var columnsMenuBundle: Bundle = .main
    private let preferencesStore: ArchivePreferencesStore
    private let softwareUpdater: any SoftwareUpdating
    private(set) var preferencesWindowController: PreferencesWindowController?
    private(set) var viewOptionsController: ArchiveViewOptionsController?
    #if DEBUG
    // 非アクティブな test host でも、メニューとパネルに同じ main window を渡す。
    var mainWindowForTesting: (() -> NSWindow?)?
    // Servicesの入力経路をパネルなしで検証するための実行境界。
    var batchExtractionHandler: (([URL]) async -> Void)?
    // 終了の確認と返答を、実際のアラートやプロセス終了なしで検証するための境界。
    var terminationDocuments: (() -> [ArchiveDocument])?
    var quitConfirmation: (() -> Bool)?
    var terminationReply: ((Bool) -> Void)?
    #endif
    private var archiveMenuMainWindow: NSWindow? {
        #if DEBUG
        if let mainWindowForTesting { return mainWindowForTesting() }
        #endif
        return NSApp.mainWindow
    }
    private var mainArchiveController: ArchiveWindowController? {
        archiveMenuMainWindow?.windowController as? ArchiveWindowController
    }
    private(set) var welcomeWindowController: WelcomeWindowController?
    private(set) var forgetPasswordsTask: Task<Void, Never>?
    private(set) var archiveCreationTask: Task<Void, Never>?
    private(set) var creationOpenPanel: NSOpenPanel?
    private(set) var batchExtractionTask: Task<Void, Never>?
    private(set) var batchExtractionOpenPanel: NSOpenPanel?
    private(set) var batchExtractionController: ArchiveBatchExtractionController?
    var terminationPromiseRegistry: FilePromiseRegistry = .shared
    var stagingRegistry: StagingRegistry = .shared
    var cleanupRegistry: DocumentCleanupRegistry = .shared
    var pendingWorkRegistry: PendingWorkRegistry = .shared
    var recoverableWorkIndex: RecoverableWorkIndex = .shared
    var volumePublishCriticalSection: VolumePublishCriticalSection = .shared
    // 起動時とボリュームのマウント時の回収。テストホストでは台帳の注入前に実ユーザーの作業領域を回収しない。
    var recoversPendingWork = !AppEnvironment.isTestHost
    var terminationGracePeriod: Duration = .seconds(10)
    private(set) var terminationTask: Task<Void, Never>?
    private var terminationDeadline: Task<Void, Never>?
    private var terminationReplied = false
    private var terminationAwaitingCriticalSection = false
    private var criticalSectionObserver: UUID?

    override convenience init() { self.init(passwordVault: .shared) }

    init(passwordVault: ArchivePasswordVault = .shared, preferencesStore: ArchivePreferencesStore = .shared,
         softwareUpdater: any SoftwareUpdating = SoftwareUpdateController.shared,
         documentController: ArchiveDocumentController = AppDelegate.sharedDocumentController) {
        self.passwordVault = passwordVault
        self.preferencesStore = preferencesStore
        self.softwareUpdater = softwareUpdater
        self.documentController = documentController
        super.init()
    }

    @objc func showPreferences(_ sender: Any?) {
        if preferencesWindowController == nil {
            preferencesWindowController = PreferencesWindowController(store: preferencesStore, softwareUpdater: softwareUpdater)
        }
        preferencesWindowController?.showWindow(sender)
        preferencesWindowController?.window?.makeKeyAndOrderFront(sender)
    }

    @objc func showWelcome(_ sender: Any?) {
        if welcomeWindowController == nil {
            welcomeWindowController = WelcomeWindowController(store: preferencesStore,
                createAction: { [weak self] in self?.newArchive(nil) },
                canCreate: { [weak self] in self.map { $0.archiveCreationTask == nil && $0.creationOpenPanel == nil } ?? false },
                createDropAction: { [weak self] sources, parent in
                    guard let self, self.creationOpenPanel == nil else { return }
                    self.startArchiveCreation(sources: sources, on: parent)
                })
        }
        welcomeWindowController?.showWindow(sender)
        welcomeWindowController?.window?.makeKeyAndOrderFront(sender)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        if documentController.hasPendingDisplayRequests { return false }
        showWelcome(sender)
        return false
    }

    @objc func showHelp(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://github.com/shunnag/KaitoFinder")!)
    }

    @objc func toggleHiddenFiles(_ sender: Any?) { preferencesStore.preferences.showsHiddenFiles.toggle() }

    @objc func toggleFoldersOnTop(_ sender: Any?) { preferencesStore.preferences.keepsFoldersOnTop.toggle() }

    @objc func toggleViewOptions(_ sender: Any?) {
        guard mainArchiveController?.canChangeViewOptions != false else { return }
        if let controller = viewOptionsController, controller.window?.isVisible == true {
            controller.window?.orderOut(sender)
        } else {
            if viewOptionsController == nil {
                #if DEBUG
                if let mainWindowForTesting {
                    viewOptionsController = ArchiveViewOptionsController(store: preferencesStore, mainWindow: mainWindowForTesting)
                } else {
                    viewOptionsController = ArchiveViewOptionsController(store: preferencesStore)
                }
                #else
                viewOptionsController = ArchiveViewOptionsController(store: preferencesStore)
                #endif
            }
            viewOptionsController?.showWindow(sender)
        }
    }

    @objc func toggleArchiveColumn(_ sender: NSMenuItem) {
        mainArchiveController?.toggleColumn(sender)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === columnsMenu else { return }
        ArchiveColumn.populate(menu, bundle: columnsMenuBundle, table: mainArchiveController?.outlineView,
                               target: self, action: #selector(toggleArchiveColumn(_:)))
    }

    @objc func checkForUpdates(_ sender: Any?) { softwareUpdater.checkForUpdates() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(toggleViewOptions(_:)):
            menuItem.title = viewOptionsController?.window?.isVisible == true
                ? String(localized: "表示オプションを隠す", bundle: columnsMenuBundle)
                : String(localized: "表示オプションを表示", bundle: columnsMenuBundle)
            return mainArchiveController?.canChangeViewOptions != false
        case #selector(checkForUpdates(_:)):
            return softwareUpdater.canCheckForUpdates
        case #selector(newArchive(_:)):
            return archiveCreationTask == nil && creationOpenPanel == nil
        case #selector(extractArchivesFromMenu(_:)):
            return batchExtractionTask == nil && batchExtractionOpenPanel == nil
        case #selector(forgetArchivePasswords(_:)):
            return forgetPasswordsTask == nil
        case #selector(toggleArchiveColumn(_:)):
            guard let controller = mainArchiveController else {
                menuItem.state = .off
                return false
            }
            return controller.validateColumnMenuItem(menuItem)
        case #selector(toggleFoldersOnTop(_:)):
            menuItem.state = preferencesStore.preferences.keepsFoldersOnTop ? .on : .off
        case #selector(toggleHiddenFiles(_:)):
            menuItem.state = preferencesStore.preferences.showsHiddenFiles ? .on : .off
        default: break
        }
        return true
    }

    @objc func forgetArchivePasswords(_ sender: Any?) {
        guard forgetPasswordsTask == nil else { return }
        forgetPasswordsTask = Task {
            defer { forgetPasswordsTask = nil }
            if !(await passwordVault.forgetAll()) {
                let alert = NSAlert()
                alert.messageText = String(localized: "記憶したパスワードを削除できませんでした")
                alert.runModal()
            }
        }
    }

    static func main() {
        // umask の取得中に他の worker がファイルを作らないよう、AppKit 起動前に確定する。
        _ = ExtractionPermissions.processMask
        // 最初の instance が shared になるため、NSApplication やメニューの生成より先に置く。
        let documentController = sharedDocumentController
        precondition(NSDocumentController.shared === documentController)
        let application = NSApplication.shared
        let delegate = AppDelegate(documentController: documentController)
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        withExtendedLifetime((delegate, documentController)) {
            application.run()
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.raiseFileDescriptorLimit()
        startLaunchSweeps()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(volumeDidMount(_:)),
            name: NSWorkspace.didMountNotification, object: nil)
        NSApp.servicesProvider = self
        NSApp.mainMenu = makeMenu()
    }

    nonisolated static func raiseFileDescriptorLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            NSLog("RLIMIT_NOFILE の取得に失敗しました: %d", errno)
            return
        }
        // 分割巻は reader ごとに fd を持つ。既に十分高い上限は下げない。
        let target = min(limit.rlim_max, rlim_t(OPEN_MAX))
        guard limit.rlim_cur < target else { return }
        limit.rlim_cur = target
        if setrlimit(RLIMIT_NOFILE, &limit) != 0 {
            NSLog("RLIMIT_NOFILE の引き上げに失敗しました: %d", errno)
        }
    }

    @discardableResult func startLaunchSweeps() -> Task<Void, Never> {
        let extractionSweep = ExtractionTemporaryDirectory().startLaunchSweep()
        guard recoversPendingWork else { return extractionSweep }
        let pending = pendingWorkRegistry.startLaunchSweep(), index = recoverableWorkIndex, staging = stagingRegistry
        return Task { @MainActor in
            await VolumePublishRecoveryQueue.shared.recover(index: index)
            let recovered = await Task.detached(priority: .utility) {
                do { return try staging.sweep() }
                catch { NSLog("保存前の退避領域を回収できません: %@", String(describing: error)); return [URL]() }
            }.value
            await pending.value
            await extractionSweep.value
            if !recovered.isEmpty {
                let alert = NSAlert()
                alert.messageText = String(localized: "未保存の項目をゴミ箱に移動しました")
                alert.informativeText = String(localized: "前回保存されなかった退避フォルダ\(recovered.count)個をゴミ箱に移動しました。")
                alert.addButton(withTitle: String(localized: "閉じる"))
                alert.addButton(withTitle: String(localized: "Finderで表示"))
                if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting(recovered) }
            }
        }
    }

    @objc private func volumeDidMount(_ notification: Notification) {
        guard recoversPendingWork, let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
        let index = recoverableWorkIndex
        VolumePublishRecoveryQueue.shared.schedule(index: index, mountedVolume: volume)
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let documents = documentsToTerminate
        let promises = terminationPromiseRegistry
        let busy = documents.contains(where: \.hasWorkInFlight) || archiveCreationTask != nil
            || (batchExtractionTask != nil && batchExtractionController?.destinationPanel == nil)
            || promises.hasActiveWrites || volumePublishCriticalSection.count > 0
        if busy, !confirmsQuit() { return .terminateCancel }
        let needsCleanup = busy || documents.contains(where: \.needsTerminationCleanup) || cleanupRegistry.hasPendingCleanup
        if !needsCleanup, volumePublishCriticalSection.closeIfIdle() { return .terminateNow }

        archiveCreationTask?.cancel()
        batchExtractionTask?.cancel()
        promises.cancelActiveWrites()
        for document in documents { document.cancelForTermination() }
        let creation = archiveCreationTask, batch = batchExtractionTask
        terminationReplied = false
        terminationAwaitingCriticalSection = false
        if let criticalSectionObserver { volumePublishCriticalSection.removeObserver(criticalSectionObserver) }
        criticalSectionObserver = volumePublishCriticalSection.observeZero { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.terminationAwaitingCriticalSection else { return }
                self.finishTermination()
            }
        }
        // Task group は取消しに反応しない後始末も暗黙に待つため、独立した Task で上限を設ける。
        terminationTask = Task { @MainActor [weak self] in
            for document in documents { await document.prepareForTermination() }
            await creation?.value
            await batch?.value
            await promises.waitUntilNoActiveWrites()
            await self?.cleanupRegistry.waitUntilEmpty()
            self?.finishTermination()
        }
        terminationDeadline = Task { @MainActor [weak self, grace = terminationGracePeriod] in
            try? await Task.sleep(for: grace)
            self?.finishTermination()
        }
        return .terminateLater
    }

    private func finishTermination() {
        guard !terminationReplied else { return }
        // 10 秒の期限でも、gate を退役させた公開を途中で打ち切らない。
        guard volumePublishCriticalSection.closeIfIdle() else {
            terminationAwaitingCriticalSection = true
            return
        }
        terminationAwaitingCriticalSection = false
        terminationReplied = true
        if let criticalSectionObserver {
            volumePublishCriticalSection.removeObserver(criticalSectionObserver)
            self.criticalSectionObserver = nil
        }
        terminationDeadline?.cancel()
        #if DEBUG
        if let terminationReply { terminationReply(true); return }
        #endif
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    private var documentsToTerminate: [ArchiveDocument] {
        #if DEBUG
        if let terminationDocuments { return terminationDocuments() }
        #endif
        return documentController.documents.compactMap { $0 as? ArchiveDocument }
    }

    private func confirmsQuit() -> Bool {
        #if DEBUG
        if let quitConfirmation { return quitConfirmation() }
        #endif
        return Self.confirmQuit(volumePublications: volumePublishCriticalSection.count)
    }

    /// volumePublications は、途中で打ち切れない分割巻の公開の数。
    @MainActor static func confirmQuit(volumePublications: Int) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "KaitoFinderを終了してもよろしいですか？")
        alert.informativeText = ArchiveAlertText.informativeText(volumePublications > 0
            ? String(localized: "分割アーカイブを書き込み中です。書き込みが完了してから終了します。その他の進行中の操作は取り消されます。")
            : String(localized: "操作が進行中です。終了すると進行中の展開や変更は取り消され、途中まで書き出した項目は削除されます。"))
        alert.addButton(withTitle: String(localized: "終了"))
        alert.addButton(withTitle: String(localized: "キャンセル")).keyEquivalent = "\u{1b}"
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    @objc func newArchive(_ sender: Any?) {
        guard archiveCreationTask == nil, creationOpenPanel == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "選択")
        panel.message = String(localized: "アーカイブにする項目を選んでください")
        creationOpenPanel = panel
        panel.begin { [weak self] response in
            guard let self else { return }
            self.creationOpenPanel = nil
            if response == .OK { self.startArchiveCreation(sources: panel.urls) }
        }
    }

    static func filesToCompress(from pasteboard: NSPasteboard) -> [URL] {
        uniqueFileURLs(from: pasteboard)
    }

    private static func uniqueFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        var seen = Set<String>()
        return urls.filter { url in
            url.isFileURL && seen.insert(url.standardizedFileURL.resolvingSymlinksInPath().path).inserted
        }
    }

    @objc func compressFiles(_ pboard: NSPasteboard, userData: String,
                             error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let sources = Self.filesToCompress(from: pboard)
        guard !sources.isEmpty else {
            error.pointee = String(localized: "アーカイブにする項目を選んでください") as NSString
            return
        }
        guard archiveCreationTask == nil, creationOpenPanel == nil else {
            error.pointee = String(localized: "別の操作が完了するまでお待ちください。") as NSString
            return
        }
        NSApp.activate()
        startArchiveCreation(sources: sources)
    }

    private func startArchiveCreation(sources: [URL], on parent: NSWindow? = nil) {
        guard !sources.isEmpty, archiveCreationTask == nil else { return }
        archiveCreationTask = Task {
            defer { archiveCreationTask = nil }
            do { try await ArchiveCreationController(store: preferencesStore).createAndOpen(sources: sources, on: parent) }
            catch {
                if !(error is CancellationError) { ArchiveCreationController.presentFailure(error) }
            }
        }
    }

    @objc func extractArchivesFromMenu(_ sender: Any?) {
        guard batchExtractionTask == nil, batchExtractionOpenPanel == nil else { return }
        let panel = ArchiveBatchExtractionController.makeArchivePanel()
        batchExtractionOpenPanel = panel
        panel.begin { [weak self] response in
            guard let self else { return }
            self.batchExtractionOpenPanel = nil
            if response == .OK { self.startBatchExtraction(archives: panel.urls) }
        }
    }

    static func archivesToExtract(from pasteboard: NSPasteboard) -> [URL] {
        uniqueFileURLs(from: pasteboard)
    }

    @objc func extractArchives(_ pboard: NSPasteboard, userData: String,
                              error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard batchExtractionTask == nil, batchExtractionOpenPanel == nil else {
            error.pointee = String(localized: "別の操作が完了するまでお待ちください。") as NSString
            return
        }
        let archives = Self.archivesToExtract(from: pboard)
        guard !archives.isEmpty else {
            error.pointee = String(localized: "展開するアーカイブを選んでください。") as NSString
            return
        }
        NSApp.activate()
        startBatchExtraction(archives: archives)
    }

    private func startBatchExtraction(archives: [URL]) {
        guard !archives.isEmpty, batchExtractionTask == nil else { return }
        batchExtractionTask = Task {
            defer { batchExtractionTask = nil; batchExtractionController = nil }
            #if DEBUG
            if let batchExtractionHandler { await batchExtractionHandler(archives); return }
            #endif
            let controller = ArchiveBatchExtractionController(store: preferencesStore, passwordVault: passwordVault)
            batchExtractionController = controller
            await controller.extract(archives: archives)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 実行ファイルへ直接渡したパスも、通常の文書オープン経路へ流す。
        guard !AppEnvironment.isTestHost else { return }
        softwareUpdater.start()
        let hadFiles = openLaunchArguments(Array(CommandLine.arguments.dropFirst())) { NSApp.presentError($0) }
        showWelcomeForLaunch(notification, argumentsHadFiles: hadFiles)
    }

    func showWelcomeForLaunch(_ notification: Notification, argumentsHadFiles: Bool) {
        // 文書の登録は非同期。関連付け起動は AppKit が通知する起動理由で判別する。
        guard notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool == true,
              !argumentsHadFiles, preferencesStore.preferences.showsWelcomeWindowAtLaunch,
              documentController.documents.isEmpty, !documentController.hasPendingDisplayRequests else { return }
        showWelcome(nil)
    }

    func openLaunchArguments(_ arguments: [String], present: (NSError) -> Void) -> Bool {
        var argumentsHadFiles = false
        for (previous, argument) in zip([""] + arguments, arguments) where !argument.hasPrefix("-") {
            // UserDefaults を上書きする起動引数は「-key value」の組で渡され（Xcode も使う）、AppKit はそれを取り除かない。
            // オプションの直後にあり、"/" を含まず実在もしない引数は、その値とみなして黙って読み飛ばす。
            if previous.hasPrefix("-"), !argument.contains("/"), !FileManager.default.fileExists(atPath: argument) { continue }
            let url = URL(fileURLWithPath: argument)
            guard FileManager.default.fileExists(atPath: url.path) else {
                present(NSError(domain: NSCocoaErrorDomain, code: NSFileNoSuchFileError,
                                userInfo: [NSFilePathErrorKey: url.path, NSURLErrorKey: url]))
                continue
            }
            argumentsHadFiles = true
            documentController.openDocument(withContentsOf: url, display: true) { _, _, error in
                if let error { NSApp.presentError(error) }
            }
        }
        return argumentsHadFiles
    }

    func makeMenu(bundle: Bundle = .main) -> NSMenu {
        let menus = MainMenuBuilder(bundle: bundle, delegate: self, documentController: documentController,
                                    preferences: preferencesStore.preferences).build()
        columnsMenu = menus.columns
        columnsMenuBundle = bundle
        menus.columns.delegate = self
        menuNeedsUpdate(menus.columns)
        NSApp.servicesMenu = menus.services
        NSApp.windowsMenu = menus.windows
        NSApp.helpMenu = menus.help
        return menus.menu
    }
}
