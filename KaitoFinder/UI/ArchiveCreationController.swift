import AppKit
import GyoshukuKit
import KaitoKit
import Synchronization

/// 三つの入口で保存先の選択・進捗・完成した文書の open を共有する。
final class ArchiveCreationController {
    var splitSaveHooks = ArchiveSplitSaveHooks()
    var volumeRecoveryIndex = RecoverableWorkIndex.shared
    var volumeMetadataStore = ArchiveVolumeMetadataStore.shared
    var splitHazardConsent: ((ArchiveSplitHazardLocation) async throws -> Bool)?
    private let store: ArchivePreferencesStore
    private(set) var savePanel: ArchiveSavePanel?
    private(set) var progressSheet: ExtractionProgressSheet?
    private(set) var createdEncryption = ArchiveEncryptionSettings()
    private(set) var createdSplitNotice: String?
    // パネルの確定だけを置き換え、実際の作成・進捗・文書切り替えを検証する。
    var destinationHandler: ((ArchiveSavePanel, NSWindow?) async throws -> URL?)?

    init(store: ArchivePreferencesStore = .shared) { self.store = store }

    /// 設定へ、作成ごとの指定を重ねる。作成計画と保存パネルが同じ結果を使う。暗号化は含めない。
    static func writerOptions(preferences: ArchivePreferences, format: GyoshukuKit.ArchiveFormat,
                              level: ArchiveSavePanelController.Level? = nil, method: ArchiveSavePanelController.Method? = nil,
                              sevenZipSolid: Bool? = nil, sevenZipFilter: ArchivePreferences.SevenZipFilter? = nil,
                              singleStreamFormat: SingleStreamFormat? = nil) -> WriterOptions {
        var options = preferences.writerOptions(for: format)
        if let method { options = method.applying(to: options, format: format) }
        if format == .sevenZip {
            if let sevenZipSolid { options.sevenZipSolid = sevenZipSolid ? .on(blockSize: nil, filesPerBlock: nil) : .off }
            if let sevenZipFilter { options.sevenZipFilter = sevenZipFilter.writerMode }
        }
        if singleStreamFormat != nil { options.preserveOwnerIDs = false }
        return level?.applying(to: options, format: format) ?? options
    }

    // 保存パネルの確定時に設定を読む。表示中に変更されても古い値を使わない。
    func creationPlan(sources: [URL], destination: URL, format: GyoshukuKit.ArchiveFormat,
                      existing: ArchiveCreationPlan.Existing? = nil,
                      level: ArchiveSavePanelController.Level? = nil,
                      encryption: ArchiveEncryptionSettings = .init(),
                      method: ArchiveSavePanelController.Method? = nil, sevenZipSolid: Bool? = nil,
                      sevenZipFilter: ArchivePreferences.SevenZipFilter? = nil, singleStreamFormat: SingleStreamFormat? = nil) -> ArchiveCreationPlan {
        let preferences = store.preferences
        let options = Self.writerOptions(preferences: preferences, format: format, level: level, method: method, sevenZipSolid: sevenZipSolid,
                                         sevenZipFilter: sevenZipFilter, singleStreamFormat: singleStreamFormat)
        return ArchiveCreationPlan(sources: sources, destination: destination, format: format,
                                   options: encryption.applying(to: options, format: format), existing: existing,
                                   importOptions: preferences.importOptions, singleStreamFormat: singleStreamFormat)
    }

    func createAndOpen(sources: [URL], existing: ArchiveCreationPlan.Existing? = nil,
                       on parent: NSWindow? = nil, progress: Progress = Progress()) async throws {
        guard let result = try await create(sources: sources, existing: existing, on: parent, progress: progress) else { return }
        // rename 後の取消しで成功を隠さない。文書の open 失敗は作成失敗と分けて提示する。
        NSDocumentController.shared.openDocument(withContentsOf: result, display: true) { _, _, error in
            if let error { NSApp.presentError(error) }
        }
    }

    func create(sources: [URL], existing: ArchiveCreationPlan.Existing? = nil,
                on parent: NSWindow? = nil, progress: Progress = Progress(),
                willPublish: (@Sendable () throws -> Void)? = nil) async throws -> URL? {
        createdEncryption = .init()
        createdSplitNotice = nil
        let encryption = existing?.encryption ?? ArchiveEncryptionSettings(
            password: existing?.entries.contains(where: \.isEncrypted) == true ? existing?.password : nil,
            zipEncryption: ArchiveEncryptionSettings.zipMethod(in: existing?.entries ?? []))
        let save = ArchiveSavePanel(sources: sources, existingURL: existing?.url, store: store, encryption: encryption, sourceLayout: existing?.volumeLayout)
        if let existing {
            var estimate = existing.identity?.volumes.reduce(UInt64(0)) { $0 + $1.size } ?? save.estimatedSplitLength
            for addition in existing.pending?.additions ?? [] {
                let next = estimate.addingReportingOverflow(addition.sourceStamp.size)
                let padded = next.partialValue.addingReportingOverflow(VolumePlan.perEntryOverheadEstimate)
                guard !next.overflow, !padded.overflow else { throw VolumePublishError.invalidPlan }
                estimate = padded.partialValue
            }
            save.estimatedSplitLength = max(1, estimate)
        }
        savePanel = save
        defer { savePanel = nil; save.passwordFields.clear() }
        let destination: URL?
        if let destinationHandler { destination = try await destinationHandler(save, parent) }
        else { destination = try await save.destination(on: parent) }
        guard let destination else { return nil }
        try save.panel(save.panel, validate: destination)
        let outputDestination = save.baseDestination(destination)
        savePanel = nil
        try ArchiveImportPlan.checkCancellation(progress)
        var plan = creationPlan(sources: sources, destination: outputDestination,
                                format: save.controller.format, existing: existing, level: save.controller.level,
                                encryption: save.encryptionSettings, method: save.controller.method,
                                sevenZipSolid: save.controller.sevenZipSolid, sevenZipFilter: save.controller.sevenZipFilter, singleStreamFormat: save.controller.singleStreamFormat)
        plan.splitSchedule = try save.splitControls?.schedule()
        if plan.splitSchedule != nil {
            let info = try await Self.volumeInfo(outputDestination, operations: splitSaveHooks.operations)
            if let location = ArchiveSplitHazardLocation(parent: try VolumePublishFS.canonicalParent(of: outputDestination), info: info) {
                let consent: Bool
                if let splitHazardConsent { consent = try await splitHazardConsent(location) }
                else { consent = try await ArchiveSplitSaveSheet.consent(on: parent) }
                guard consent else { throw CancellationError() }
                plan.allowHazardousVolume = true
            }
        }
        let sheet = ExtractionProgressSheet(progress: progress, title: ArchiveProgressOperation.creatingArchive.title(),
                                            detail: destination.lastPathComponent)
        progressSheet = sheet
        defer { sheet.finish(); progressSheet = nil }
        if let parent { sheet.begin(on: parent) }
        else { sheet.beginStandalone() }
        let warning = Mutex<String?>(nil)
        var hooks = splitSaveHooks
        let observer = hooks.didPublish
        hooks.didPublish = { result in
            warning.withLock { $0 = result.warning }
            observer(result)
        }
        let publication = existing?.publication ?? ArchiveSavePublication()
        defer { if existing?.publication == nil { publication.finish() } }
        let task = Task {
            try await ArchiveSavePublication.current.withValue(publication) {
                try await Self.create(plan: plan, progress: progress, willPublish: willPublish,
                    index: volumeRecoveryIndex, metadata: volumeMetadataStore, hooks: hooks)
            }
        }
        let cancellation = publication.watchCancellation(progress: progress) { task.cancel() }
        defer { cancellation.invalidate() }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            publication.cancelBeforePublication(progress: progress) { task.cancel() }
        }
        createdSplitNotice = warning.withLock { $0 }
        createdEncryption = save.encryptionSettings
        save.passwordFields.clear()
        return result
    }

    static func existingArchive(from session: ArchiveSession, progress: Progress) async throws -> ArchiveCreationPlan.Existing {
        let password = try await session.preparedPassword(progress: progress)
        let snapshot = await session.snapshot()
        try ArchiveImportPlan.checkCancellation(progress)
        return .init(url: session.sourceURL, password: password, entries: snapshot.entries,
                     identity: await session.sourceIdentity, volumeLayout: session.volumeLayout,
                     encryption: await session.encryptionSettings(), quarantine: await session.quarantine)
    }

    @concurrent private static func create(plan: ArchiveCreationPlan, progress: Progress,
                                         willPublish: (@Sendable () throws -> Void)?, index: RecoverableWorkIndex,
                                         metadata: ArchiveVolumeMetadataStore, hooks: ArchiveSplitSaveHooks) async throws -> URL {
        try ArchiveCreationTransaction.run(plan: plan, progress: progress, willPublish: willPublish,
            volumeIndex: index, metadataStore: metadata, splitHooks: hooks)
    }

    @concurrent private static func volumeInfo(_ destination: URL, operations: VolumePublishOperations) async throws -> VolumePublishFS.VolumeInfo {
        try operations.volumeInfo(VolumePublishDirectory(VolumePublishFS.canonicalParent(of: destination)))
    }

    static func presentFailure(_ error: any Error) {
        // ExtractionFailure / WriterError の具体的な理由も AppKit のエラーパネルへ渡す。
        NSApp.presentError(ArchiveUserError.creation(String(localized: "アーカイブを作成できませんでした"),
            failureReason: ArchiveAlertText.informativeText(ArchiveErrorText.describe(error))))
    }
}

nonisolated struct ArchiveConversionNotice {
    let messageText: String
    let informativeText: String

    init(formatName: String, entries: [ArchiveEntry], bundle: Bundle = .main) {
        messageText = String(localized: "この\(formatName)アーカイブは変更できません", bundle: bundle)
        var detail = String(localized: "中身と追加する項目で新しいアーカイブを作れます。元のアーカイブは変わりません。", bundle: bundle)
        if entries.contains(where: \.isEncrypted) {
            detail += "\n\n" + String(localized: "新しいアーカイブの暗号化設定は、保存時に変更できます。", bundle: bundle)
        }
        informativeText = detail
    }

    @MainActor static func makeAlert(formatName: String, entries: [ArchiveEntry], bundle: Bundle = .main) -> NSAlert {
        let notice = ArchiveConversionNotice(formatName: formatName, entries: entries, bundle: bundle)
        let alert = NSAlert()
        alert.messageText = notice.messageText
        alert.informativeText = notice.informativeText
        alert.addButton(withTitle: String(localized: "新規アーカイブを作成…", bundle: bundle))
        alert.addButton(withTitle: String(localized: "キャンセル", bundle: bundle))
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        return alert
    }

    static func formatName(for session: ArchiveSession) -> String {
        switch session.capabilities.refusal {
        case .format(let name): return name
        case .gatekeeper(.sfxPrefix, _): return String(localized: "SFX ZIP")
        default:
            switch session.format {
            case .tar: return String(localized: "tar")
            case .sevenZip: return String(localized: "7z")
            default: return session.format.displayName
            }
        }
    }
}
