import AppKit
import GyoshukuKit

private func joinedSentences(_ first: String, _ second: String) -> String {
    let separator = first.hasSuffix("。") || first.hasSuffix("！") || first.hasSuffix("？") ? "" : " "
    return first + separator + second
}

/// 一度だけ読み出した設定から、各コントロールの表示を決める。
struct PreferencesDisplay {
    let preferences: ArchivePreferences
    let hardware: ArchiveHardware
    let bundle: Bundle

    var compressionThreadChoices: [Int] {
        Array(0...min(ArchivePreferences.compressionThreadRange.upperBound,
                      max(1, hardware.processors, preferences.compressionThreads)))
    }
    var compressionThreadIndex: Int { compressionThreadChoices.firstIndex(of: preferences.compressionThreads)! }
    var compressionThreadTitles: [String] {
        compressionThreadChoices.map {
            $0 == 0 ? String(format: String(localized: "自動（%lld）", bundle: bundle),
                             hardware.automaticCompressionThreads(powerPolicy: preferences.powerPolicy.writerPolicy)) : String($0)
        }
    }
    var memoryNote: (text: String, warns: Bool) {
        let threads = preferences.compressionThreads == 0
            ? hardware.automaticCompressionThreads(powerPolicy: preferences.powerPolicy.writerPolicy) : preferences.compressionThreads
        let warns = ArchiveHardware.estimatedLZMA2Memory(threads: threads) > hardware.memory / 4
        return (memoryNote(threads: threads, warns: warns), warns)
    }
    var maximumMemoryNote: String {
        memoryNote(threads: compressionThreadChoices.last!, warns: true)
    }

    private func memoryNote(threads: Int, warns: Bool) -> String {
        let memory = ByteCountFormatter.string(fromByteCount: Int64(ArchiveHardware.estimatedLZMA2Memory(threads: threads)),
                                               countStyle: .memory)
        let estimate = String(format: String(localized: "7z・tar.xz の圧縮では、最大で約 %@ のメモリを使います。", bundle: bundle), memory)
        return warns ? joinedSentences(estimate, String(localized: "物理メモリに対して大きいため、ほかの処理が遅くなることがあります。", bundle: bundle)) : estimate
    }

    var powerPolicyIndex: Int { PreferencesViewModel.powerPolicies.firstIndex(of: preferences.powerPolicy)! }
    var powerPolicyTitles: [String] { PreferencesViewModel.powerPolicies.map { $0.title(bundle: bundle) } }

    var dictionaryLimitChoices: [Int] { hardware.dictionaryLimitChoices }
    var dictionaryLimitTitles: [String] { dictionaryLimitChoices.map { "\($0) GiB" } }
    var dictionaryLimitIndex: Int {
        dictionaryLimitChoices.firstIndex(of: hardware.dictionaryLimitGiB(for: preferences.dictionaryLimitGiB)) ?? 0
    }
    var dictionaryLimitNote: String {
        joinedSentences(
            String(localized: "物理メモリが 32 GiB以上のMacでは 8 GiBを選べます。8 GiBでは大きなRAR5アーカイブを扱えますが、展開とパスワード確認は直列になります。", bundle: bundle),
            String(localized: "次に開くアーカイブから有効になります。", bundle: bundle))
    }

    var defaultFormatIndex: Int { ArchivePreferences.formats.firstIndex(of: preferences.defaultFormat)! }
    var saveBehaviorIndex: Int { PreferencesViewModel.saveBehaviors.firstIndex(of: preferences.saveBehavior)! }
    var openingBehaviorIndex: Int { PreferencesViewModel.openingBehaviors.firstIndex(of: preferences.openingBehavior)! }
    var folderOpeningIndex: Int { PreferencesViewModel.folderOpenings.firstIndex(of: preferences.folderOpening)! }
    var additionPositionIndex: Int { PreferencesViewModel.additionPositions.firstIndex(of: preferences.additionPosition)! }
    var tarCarriedOwnerIDsIndex: Int { PreferencesViewModel.tarCarriedOwnerPolicies.firstIndex(of: preferences.tarCarriedOwnerIDs)! }
    var zipMethodIndex: Int { PreferencesViewModel.zipMethods.firstIndex(of: preferences.zipMethod)! }
    var extractionDestinationIndex: Int { PreferencesViewModel.extractionDestinations.firstIndex(of: preferences.extractionDestination)! }
    var afterExpansionIndex: Int { preferences.trashesArchiveAfterExtraction ? 1 : 0 }
    var folderPolicyIndex: Int { PreferencesViewModel.folderPolicies.firstIndex(of: preferences.folderPolicy)! }
    // 無圧縮を選んでいる間は、選べないスライダーに既定の方式のレベルを示す。
    var zipLevels: ClosedRange<Int> { compressionChoice(for: .zip).capability.codec.levels }
    var zipLevel: Int { compressionChoice(for: .zip).capability.savedLevel(in: preferences) }
    var zipLevelLabel: String { String(zipLevel) }
    var showsZipCompatibilityNote: Bool {
        let choice = compressionChoice(for: .zip)
        return choice.capability.limitsZIPReaders && choice.level != .none
    }
    var tarGzipLevelLabel: String { String(preferences.tarGzipLevel) }
    var tarBzip2LevelLabel: String { String(preferences.tarBzip2Level) }

    var initialCompressionTabIndex: Int {
        let tab = PreferencesViewModel.CompressionTab(for: preferences.defaultFormat)
        return PreferencesViewModel.CompressionTab.allCases.firstIndex(of: tab)!
    }

    func compressionDefaultsAreCurrent(for tab: PreferencesViewModel.CompressionTab) -> Bool {
        var value = preferences
        PreferencesViewModel.applyCompressionDefaults(to: &value, for: tab)
        return value == preferences
    }

    /// 選んでいる方式とレベル。レベルを選べる形式にだけ使う。
    func compressionChoice(for format: GyoshukuKit.ArchiveFormat) -> (capability: CompressionCapability, level: CompressionCapability.Level) {
        let saved = CompressionCapability.saved(for: format, in: preferences)
        return (saved.capability!, saved.level)
    }

    func methodIndex(for format: GyoshukuKit.ArchiveFormat) -> Int {
        let method = compressionChoice(for: format).capability.method
        return CompressionCapability.methods(for: format).firstIndex { $0 == method } ?? 0
    }

    func levelIndex(for format: GyoshukuKit.ArchiveFormat) -> Int {
        let choice = compressionChoice(for: format)
        return choice.capability.levels.firstIndex(of: choice.level) ?? 0
    }

    func levelTitles(for format: GyoshukuKit.ArchiveFormat) -> [String] {
        let capability = compressionChoice(for: format).capability
        return capability.levels.map { $0.title(bundle: bundle, startsAtZero: capability.startsAtZero, zstd: capability.usesZstd) }
    }
}

/// 画面を出さずに、各コントロールの選択と即時保存を検証できる。
@dynamicMemberLookup final class PreferencesViewModel {
    /// 圧縮ペインの内部タブ。並びと識別子は、この case の順と rawValue で決まる。
    enum CompressionTab: String, CaseIterable {
        case zip, sevenZip, tar, lha

        /// `format` の設定があるタブ。専用のタブがない形式は tar にまとめる。
        init(for format: GyoshukuKit.ArchiveFormat) {
            switch format {
            case .zip: self = .zip
            case .sevenZip: self = .sevenZip
            case .lha: self = .lha
            default: self = .tar
            }
        }

        /// 形式名は、すべての言語で同じ表記を使う。
        var title: String {
            switch self {
            case .zip: "ZIP"
            case .sevenZip: "7z"
            case .tar: "tar"
            case .lha: "LHA"
            }
        }
    }

    static let zipMethods = CompressionCapability.zipMethods
    static let extractionDestinations: [ArchivePreferences.ExtractionDestination] = [.sameFolder, .ask]
    static let folderPolicies: [ArchivePreferences.FolderPolicy] = [.always, .whenMultipleTopLevelItems, .never]
    static let saveBehaviors = ArchivePreferences.SaveBehavior.allCases
    static let additionPositions = ArchivePreferences.AdditionPosition.allCases
    static let tarCarriedOwnerPolicies = ArchivePreferences.CarriedOwnerIDPolicy.allCases
    static let openingBehaviors = ArchivePreferences.OpeningBehavior.allCases
    static let folderOpenings = ArchivePreferences.FolderOpening.allCases
    static let powerPolicies = ArchivePreferences.PowerPolicy.allCases
    let store: ArchivePreferencesStore
    let hardware: ArchiveHardware
    private let bundle: Bundle

    init(store: ArchivePreferencesStore = .shared, hardware: ArchiveHardware = .current, bundle: Bundle = .main) {
        self.store = store
        self.hardware = hardware
        self.bundle = bundle
    }

    var preferences: ArchivePreferences { store.preferences }
    /// 読むたびに設定を読み出す。続けて使う値は、一つの display から取る。
    var display: PreferencesDisplay { .init(preferences: preferences, hardware: hardware, bundle: bundle) }
    subscript<Value>(dynamicMember path: KeyPath<PreferencesDisplay, Value>) -> Value { display[keyPath: path] }

    func selectCompressionThreads(at index: Int) {
        let choices = display.compressionThreadChoices
        guard choices.indices.contains(index) else { return }
        store.preferences.compressionThreads = choices[index]
    }

    func selectPowerPolicy(at index: Int) {
        guard Self.powerPolicies.indices.contains(index) else { return }
        store.preferences.powerPolicy = Self.powerPolicies[index]
    }

    func selectDictionaryLimit(at index: Int) {
        guard hardware.dictionaryLimitChoices.indices.contains(index) else { return }
        store.preferences.dictionaryLimitGiB = hardware.dictionaryLimitChoices[index]
    }

    func changePrefersSpeed(to enabled: Bool) { store.preferences.prefersSpeed = enabled }

    /// 方式とレベルをポップアップで選び、一組で保存する形式。ZIP・gzip・bzip2 はスライダーでレベルだけを保存する。
    static let additionalFormats: [GyoshukuKit.ArchiveFormat] = [.tarXZ, .tarZstd, .tarLzip, .tarLZMA, .sevenZip, .lha]

    func selectMethod(at index: Int, for format: GyoshukuKit.ArchiveFormat) {
        guard Self.additionalFormats.contains(format), CompressionCapability.methods(for: format).indices.contains(index) else { return }
        var value = store.preferences
        let saved = CompressionCapability.saved(for: format, in: value), capability = CompressionCapability.choices(for: format)[index]
        // 選択中の方式を選び直しても、保存したレベルを変えない。
        let level = capability.startingLevel(remembered: capability.method == saved.capability?.method ? saved.level : nil,
                                             previous: saved.level, in: value)
        capability.save(level, to: &value)
        store.preferences = value
    }

    func selectLevel(at index: Int, for format: GyoshukuKit.ArchiveFormat) {
        var value = store.preferences
        guard Self.additionalFormats.contains(format), let capability = CompressionCapability.saved(for: format, in: value).capability,
              capability.levels.indices.contains(index) else { return }
        capability.save(capability.levels[index], to: &value)
        store.preferences = value
    }

    // 一つの形式だけをコピーし、通知も一度の保存にまとめる。
    func resetCompressionDefaults(for tab: CompressionTab) {
        var value = preferences
        Self.applyCompressionDefaults(to: &value, for: tab)
        store.preferences = value
    }

    func compressionDefaultsAreCurrent(for tab: CompressionTab) -> Bool { display.compressionDefaultsAreCurrent(for: tab) }

    fileprivate static func applyCompressionDefaults(to value: inout ArchivePreferences, for tab: CompressionTab) {
        let defaults = ArchivePreferences()
        switch tab {
        case .zip:
            value.zipMethod = defaults.zipMethod
            value.zipLevel = defaults.zipLevel
            value.zipLZMALevel = defaults.zipLZMALevel
            value.zipZstdLevel = defaults.zipZstdLevel
            value.zipPPMdLevel = defaults.zipPPMdLevel
            value.zipSkipsCompressedTypes = defaults.zipSkipsCompressedTypes
        case .sevenZip:
            value.sevenZipMethod = defaults.sevenZipMethod
            value.sevenZipLevel = defaults.sevenZipLevel
            value.sevenZipPPMdLevel = defaults.sevenZipPPMdLevel
            value.sevenZipSolid = defaults.sevenZipSolid
            value.sevenZipFilter = defaults.sevenZipFilter
        case .tar:
            value.tarGzipLevel = defaults.tarGzipLevel
            value.tarBzip2Level = defaults.tarBzip2Level
            value.tarXZLevel = defaults.tarXZLevel
            value.tarZstdLevel = defaults.tarZstdLevel
            value.tarLzipLevel = defaults.tarLzipLevel
            value.tarLZMALevel = defaults.tarLZMALevel
            value.tarPreservesOwnerIDs = defaults.tarPreservesOwnerIDs
            value.tarCarriedOwnerIDs = defaults.tarCarriedOwnerIDs
        case .lha:
            value.lhaMethod = defaults.lhaMethod
            value.lhaLevel = defaults.lhaLevel
        }
    }

    func changeSevenZipSolid(to enabled: Bool) { store.preferences.sevenZipSolid = enabled }
    func selectSevenZipFilter(at index: Int) {
        let filters = ArchivePreferences.SevenZipFilter.allCases
        guard filters.indices.contains(index) else { return }
        store.preferences.sevenZipFilter = filters[index]
    }

    func selectDefaultFormat(at index: Int) {
        guard ArchivePreferences.formats.indices.contains(index) else { return }
        store.preferences.defaultFormat = ArchivePreferences.formats[index]
    }

    func selectSaveBehavior(at index: Int) {
        guard Self.saveBehaviors.indices.contains(index) else { return }
        store.preferences.saveBehavior = Self.saveBehaviors[index]
    }

    func selectOpeningBehavior(at index: Int) {
        guard Self.openingBehaviors.indices.contains(index) else { return }
        store.preferences.openingBehavior = Self.openingBehaviors[index]
    }

    func selectFolderOpening(at index: Int) {
        guard Self.folderOpenings.indices.contains(index) else { return }
        store.preferences.folderOpening = Self.folderOpenings[index]
    }

    func selectZipMethod(at index: Int) {
        guard Self.zipMethods.indices.contains(index) else { return }
        store.preferences.zipMethod = Self.zipMethods[index]
    }

    func changeAdditionPosition(to value: ArchivePreferences.AdditionPosition) { store.preferences.additionPosition = value }
    func changeTarCarriedOwnerIDs(to value: ArchivePreferences.CarriedOwnerIDPolicy) { store.preferences.tarCarriedOwnerIDs = value }

    func changeZipLevel(to level: Int) { changeLevel(to: level, for: .zip) }
    func changeZipSkipsCompressedTypes(to enabled: Bool) { store.preferences.zipSkipsCompressedTypes = enabled }
    func changeTarGzipLevel(to level: Int) { changeLevel(to: level, for: .tarGzip) }
    func changeTarBzip2Level(to level: Int) { changeLevel(to: level, for: .tarBzip2) }
    // スライダーの値は、選んでいる方式の範囲に収めて保存する。
    private func changeLevel(to level: Int, for format: GyoshukuKit.ArchiveFormat) {
        var value = store.preferences
        guard let capability = CompressionCapability.saved(for: format, in: value).capability else { return }
        value[keyPath: capability.field.path] = capability.normalized(level)
        store.preferences = value
    }

    func changeTarPreservesOwnerIDs(to enabled: Bool) { store.preferences.tarPreservesOwnerIDs = enabled }
    func changeKeepsFoldersOnTop(to enabled: Bool) { store.preferences.keepsFoldersOnTop = enabled }
    func changeShowsHiddenFiles(to enabled: Bool) { store.preferences.showsHiddenFiles = enabled }
    func changeShowsWelcomeWindowAtLaunch(to enabled: Bool) { store.preferences.showsWelcomeWindowAtLaunch = enabled }
    func changeRenamesOnClick(to enabled: Bool) { store.preferences.renamesOnClick = enabled }
    func changeExcludesDSStore(to enabled: Bool) { store.preferences.excludesDSStore = enabled }
    func changeExcludesHiddenFiles(to enabled: Bool) { store.preferences.excludesHiddenFiles = enabled }

    func selectExtractionDestination(at index: Int) {
        guard Self.extractionDestinations.indices.contains(index) else { return }
        store.preferences.extractionDestination = Self.extractionDestinations[index]
    }

    func selectFolderPolicy(at index: Int) {
        guard Self.folderPolicies.indices.contains(index) else { return }
        store.preferences.folderPolicy = Self.folderPolicies[index]
    }

    func selectAfterExpansion(at index: Int) {
        guard (0...1).contains(index) else { return }
        store.preferences.trashesArchiveAfterExtraction = index == 1
    }

    func changeRevealsExtractedItemsInFinder(to enabled: Bool) { store.preferences.revealsExtractedItemsInFinder = enabled }
}

/// 設定ウインドウの寸法。
private enum PreferencesLayout {
    /// ペインの内容と四辺の間隔。
    static let paneInset: CGFloat = 24
    /// ペインの寸法のうち、両側の間隔の合計。
    static let panePadding = 2 * paneInset
    /// スクロールするペインの高さの上限。
    static let maximumPaneHeight: CGFloat = 698
    /// 内容がこの高さを超えるペインでは、共通幅の計測に legacy のスクロールバーの幅を含める。
    static let scrollerReservationHeight: CGFloat = 650
    /// 画面を取得できないときに仮定する、表示領域の高さ。
    static let fallbackVisibleHeight: CGFloat = 838
    /// ウインドウを取得できないときに仮定する、タイトルバーの高さ。
    static let fallbackTitlebarHeight: CGFloat = 38
    /// 画面の高さに合わせて縮めるときに、上下に残す余白の合計。
    static let screenMargin: CGFloat = 40
}

private final class PreferencesScrollDocumentView: NSView {
    override var isFlipped: Bool { true }
}

// legacyのスクロールバー分を外側の右余白で吸収し、本文の幅を変えない。
private final class PreferencesScrollView: NSScrollView {
    var documentTrailingConstraint: NSLayoutConstraint?

    override func tile() {
        super.tile()
        let width = hasVerticalScroller && scrollerStyle == .legacy
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        documentTrailingConstraint?.constant = -PreferencesLayout.paneInset + width
    }
}

/// 設定の切り替えでは上辺と幅を保ち、内容に必要な高さだけを変える。
final class PreferencesTabViewController: NSTabViewController {
    private static let resizeDuration: CFTimeInterval = 0.22
    var animationsEnabled = true
    var drivesResizeWithTimer = true
    var targetContentSizes: [NSSize] = []
    var prepareSelectedPane: (() -> Void)?
    private(set) var targetWindowFrame: NSRect?
    private var resizeGeneration = 0
    private var resizeTimer: Timer?
    private var resizeStartFrame: NSRect?
    private var resizeStartTime: CFTimeInterval = 0
    private var pendingShrinkCommit: (generation: Int, apply: () -> Void)?
    private var fadingPanes: [NSView] = []

    var isResizing: Bool { resizeTimer != nil }

    var targetContentSize: NSSize? {
        targetContentSizes.indices.contains(selectedTabViewItemIndex)
            ? targetContentSizes[selectedTabViewItemIndex] : nil
    }

    var animatesSelection: Bool {
        animationsEnabled && view.window?.isVisible == true
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    override func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        finishPendingResize()
        if let window = view.window {
            // AppKitの501の制約が、切り替え前のウインドウ寸法と一致するようにする。
            let content = window.contentRect(forFrameRect: window.frame).size
            if Self.isValidSize(content) {
                tabViewItem?.viewController?.preferredContentSize = content
                preferredContentSize = content
            }
        }
        super.tabView(tabView, willSelect: tabViewItem)
    }

    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        prepareSelectedPane?()
        resizeToSelectedPane(fading: tabViewItem?.viewController?.view)
    }

    override func viewWillDisappear() {
        // closeだけでなくorderOutやビューの取り外しでも、タイマーを残さない。
        completePendingResize()
        super.viewWillDisappear()
    }

    // 非表示になる前なら、本文・ウインドウ・フェードを最後の選択へ確定できる。
    func completePendingResize(in window: NSWindow? = nil) {
        if resizeStartFrame != nil {
            _ = applyResizeProgress(1, generation: resizeGeneration, in: window)
        }
        finishPendingResize()
    }

    // 次の選択より先に、前の縮小で保留した本文寸法を確定する。
    func finishPendingResize() {
        resizeTimer?.invalidate()
        resizeTimer = nil
        resizeStartFrame = nil
        resizeStartTime = 0
        let pending = pendingShrinkCommit
        pendingShrinkCommit = nil
        if let pending, pending.generation == resizeGeneration {
            pending.apply()
        }
        finishPendingFades()
    }

    /// `index` のペインを表示している間の縮小は、伸縮が終わるまで保留する。ほかの変更はすぐに反映する。
    func applyLayout(shrinking: Bool, whenSelected index: Int, _ apply: @escaping () -> Void) {
        if shrinking && animatesSelection && selectedTabViewItemIndex == index {
            pendingShrinkCommit = (resizeGeneration + 1, apply)
        } else {
            apply()
        }
    }

    // 切り替えの開始時に、外部・内部のペインのフェードをすべて完了させる。
    func finishPendingFades() {
        for pane in fadingPanes {
            pane.layer?.removeAllAnimations()
            pane.alphaValue = 1
        }
        fadingPanes.removeAll()
    }

    // 目標は別に保管し、preferredContentSizeには各フレームの現在寸法だけを渡す。
    func resizeToSelectedPane(fading incoming: NSView? = nil) {
        resizeTimer?.invalidate()
        resizeTimer = nil
        finishPendingFades()
        guard let size = targetContentSize, Self.isValidSize(size), let window = view.window,
              Self.isValidFrame(window.frame),
              Self.isValidSize(window.contentRect(forFrameRect: window.frame).size) else {
            finishPendingResize()
            return
        }
        let sizeWithTitlebar = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        var frame = NSRect(x: window.frame.minX, y: window.frame.maxY - sizeWithTitlebar.height,
                           width: window.frame.width, height: sizeWithTitlebar.height)
        if let visible = window.screen?.visibleFrame, frame.height <= visible.height {
            // 画面下端で広げたときは、従来どおり画面内へ戻す。
            frame.origin.y = min(visible.maxY - frame.height, max(visible.minY, frame.minY))
        }
        guard Self.isValidFrame(frame) else { finishPendingResize(); return }
        resizeGeneration += 1
        let generation = resizeGeneration
        targetWindowFrame = frame
        resizeStartFrame = window.frame
        guard animatesSelection else {
            applyResizeProgress(1)
            return
        }
        if let incoming {
            incoming.wantsLayer = true
            incoming.alphaValue = 0
            fadingPanes.append(incoming)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.resizeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                incoming.animator().alphaValue = 1
            }
        }
        guard drivesResizeWithTimer else { return }
        resizeStartTime = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let continues = MainActor.assumeIsolated {
                guard self.resizeGeneration == generation else {
                    // 古い世代のタイマーだけを止め、新しい選択の状態は触らない。
                    return false
                }
                let elapsed = max(0, CACurrentMediaTime() - self.resizeStartTime)
                let completed = elapsed >= Self.resizeDuration
                let fraction = min(1, elapsed / Self.resizeDuration)
                let progress: CGFloat = completed ? 1 : CGFloat(fraction * fraction * (3 - 2 * fraction))
                let applied = self.applyResizeProgress(progress, generation: generation)
                // windowが外れた場合も、期限を過ぎた場合も必ず終了する。
                if !applied || completed {
                    if self.resizeGeneration == generation { self.finishPendingResize() }
                    return false
                }
                return true
            }
            if !continues { timer.invalidate() }
        }
        resizeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @discardableResult func applyResizeProgress(_ progress: CGFloat) -> Bool {
        let applied = applyResizeProgress(progress, generation: resizeGeneration)
        if !applied { finishPendingResize() }
        return applied
    }

    private func applyResizeProgress(_ progress: CGFloat, generation: Int, in window: NSWindow? = nil) -> Bool {
        guard generation == resizeGeneration, let start = resizeStartFrame,
              let target = targetWindowFrame, let window = window ?? view.window,
              tabViewItems.indices.contains(selectedTabViewItemIndex), progress.isFinite,
              Self.isValidFrame(start), Self.isValidFrame(target) else { return false }
        let p = min(1, max(0, progress))
        let height = (start.height + (target.height - start.height) * p).rounded()
        // 上辺のクランプが必要な場合だけ、補正量を各フレームに分配する。
        let top = start.maxY + (target.maxY - start.maxY) * p
        let frame = p == 1 ? target : NSRect(x: start.minX, y: top - height, width: target.width, height: height)
        let content = window.contentRect(forFrameRect: frame).size
        guard Self.isValidFrame(frame), Self.isValidSize(content) else { return false }
        tabViewItems[selectedTabViewItemIndex].viewController?.preferredContentSize = content
        preferredContentSize = content
        if p == 1 {
            finishPendingResize()
        }
        window.setFrame(frame, display: false)
        window.layoutIfNeeded()
        window.displayIfNeeded()
        return true
    }

    private static func isValidSize(_ size: NSSize) -> Bool {
        size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
    }

    private static func isValidFrame(_ frame: NSRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite && isValidSize(frame.size)
    }
}

final class PreferencesWindowController: NSWindowController, NSTabViewDelegate {
    nonisolated static let frameAutosaveName = "Preferences"

    /// ツールバーで切り替えるペイン。シンボル名を識別子にも使う。
    private enum Pane: String {
        case general = "gearshape", compression = "archivebox", extraction = "tray.and.arrow.down"
        case performance = "speedometer", updates = "arrow.triangle.2.circlepath"

        var symbol: String { rawValue }
        var identifier: String { "preferences." + rawValue }
        var sectionsIdentifier: String { "preferences.sections." + rawValue }

        func title(bundle: Bundle) -> String {
            switch self {
            case .general: String(localized: "一般", bundle: bundle)
            case .compression: String(localized: "圧縮", bundle: bundle)
            case .extraction: String(localized: "展開", bundle: bundle)
            case .performance: String(localized: "パフォーマンス", bundle: bundle)
            case .updates: String(localized: "アップデート", bundle: bundle)
            }
        }
    }

    let viewModel: PreferencesViewModel
    private let bundle: Bundle
    private let softwareUpdater: any SoftwareUpdating
    let tabController = PreferencesTabViewController()
    let defaultFormatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let saveBehaviorPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let openingBehaviorPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let folderOpeningPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let additionPositionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let tarCarriedOwnerIDsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let compressionThreadsPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let powerPolicyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let dictionaryLimitPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let prefersSpeedCheckbox: NSButton
    let prefersSpeedNote: NSTextField
    let compressionMemoryNote = NSTextField(wrappingLabelWithString: "")
    // 最初のitem追加時もcontentRectが負にならない寸法を渡す。
    let compressionTabView = NSTabView(frame: NSRect(x: 0, y: 0, width: 600, height: 240))
    private(set) var compressionResetButtons: [PreferencesViewModel.CompressionTab: NSButton] = [:]
    /// `tabController` での圧縮ペインの番号。ペインを加えるまでは nil。
    private var compressionPaneIndex: Int?
    private var showsCompressionPane: Bool { tabController.selectedTabViewItemIndex == compressionPaneIndex }
    private var compressionPaneHeights: [CGFloat] = []
    private var compressionTabHeight: NSLayoutConstraint?
    private var compressionBorderHeight: CGFloat = 0
    private var compressionStack: NSStackView?
    private var compressionScroll: NSScrollView?
    private var compressionDocumentHeight: NSLayoutConstraint?
    let sevenZipMethodPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let sevenZipLevelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let lhaMethodPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let lhaLevelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let tarXZLevelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let tarZstdLevelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let tarLzipLevelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let tarLZMALevelPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let zipMethodDescription = NSTextField(wrappingLabelWithString: "")
    let sevenZipMethodDescription = NSTextField(wrappingLabelWithString: "")
    let lhaMethodDescription = NSTextField(wrappingLabelWithString: "")
    let sevenZipSolidCheckbox: NSButton
    let sevenZipFilterPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let sevenZipSolidNote = NSTextField(wrappingLabelWithString: "")
    private let zipCompatibilityNote = NSTextField(wrappingLabelWithString: "")
    let zipMethodPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let zipLevelSlider = NSSlider(value: 6, minValue: 1, maxValue: 9, target: nil, action: nil)
    let zipLevelLabel = NSTextField(labelWithString: "")
    let zipSkipsCompressedTypesCheckbox: NSButton
    let tarGzipLevelSlider = NSSlider(value: 6, minValue: 1, maxValue: 9, target: nil, action: nil)
    let tarGzipLevelLabel = NSTextField(labelWithString: "")
    let tarBzip2LevelSlider = NSSlider(value: 9, minValue: 1, maxValue: 9, target: nil, action: nil)
    let tarBzip2LevelLabel = NSTextField(labelWithString: "")
    let tarPreservesOwnerIDsCheckbox: NSButton
    let extractionDestinationPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let folderPolicyPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let afterExpansionPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let revealsExtractedItemsInFinderCheckbox: NSButton
    let keepsFoldersOnTopCheckbox: NSButton
    let showsHiddenFilesCheckbox: NSButton
    let showsWelcomeWindowAtLaunchCheckbox: NSButton
    let renamesOnClickCheckbox: NSButton
    let excludesDSStoreCheckbox: NSButton
    let excludesHiddenFilesCheckbox: NSButton
    let automaticallyChecksForUpdatesCheckbox: NSButton
    let automaticallyDownloadsUpdatesCheckbox: NSButton
    let checkForUpdatesButton: NSButton
    let lastUpdateCheckLabel = NSTextField(labelWithString: "")
    let updateAvailabilityLabel: NSTextField

    init(store: ArchivePreferencesStore = .shared, bundle: Bundle = .main,
         softwareUpdater: any SoftwareUpdating = SoftwareUpdateController.shared, hardware: ArchiveHardware = .current) {
        self.bundle = bundle
        prefersSpeedCheckbox = NSButton(
            checkboxWithTitle: String(localized: "速さを優先する（サイズが増える場合あり）", bundle: bundle), target: nil, action: nil)
        prefersSpeedNote = NSTextField(wrappingLabelWithString:
            String(localized: "コア数の多いMacで、対応する圧縮方式の処理を速めます。", bundle: bundle))
        sevenZipSolidCheckbox = NSButton(checkboxWithTitle: String(localized: "ソリッド圧縮", bundle: bundle), target: nil, action: nil)
        self.softwareUpdater = softwareUpdater
        automaticallyChecksForUpdatesCheckbox = NSButton(
            checkboxWithTitle: String(localized: "アップデートを自動的に確認", bundle: bundle), target: nil, action: nil)
        automaticallyDownloadsUpdatesCheckbox = NSButton(
            checkboxWithTitle: String(localized: "アップデートを自動的にダウンロードしてインストール", bundle: bundle), target: nil, action: nil)
        checkForUpdatesButton = NSButton(title: String(localized: "アップデートを確認…", bundle: bundle), target: nil, action: nil)
        updateAvailabilityLabel = NSTextField(wrappingLabelWithString:
            String(localized: "ダウンロードしたアップデートは、KaitoFinderの終了時にインストールされます。", bundle: bundle))
        showsWelcomeWindowAtLaunchCheckbox = NSButton(
            checkboxWithTitle: String(localized: "起動時にようこそウインドウを表示", bundle: bundle), target: nil, action: nil)
        keepsFoldersOnTopCheckbox = NSButton(
            checkboxWithTitle: String(localized: "フォルダを常に先頭に表示", bundle: bundle), target: nil, action: nil)
        showsHiddenFilesCheckbox = NSButton(
            checkboxWithTitle: String(localized: "隠しファイルを表示", bundle: bundle), target: nil, action: nil)
        renamesOnClickCheckbox = NSButton(
            checkboxWithTitle: String(localized: "選択した名前をクリックして名称変更（Finderと同じ）", bundle: bundle), target: nil, action: nil)
        excludesDSStoreCheckbox = NSButton(
            checkboxWithTitle: String(localized: ".DS_Store を含めない", bundle: bundle), target: nil, action: nil)
        excludesHiddenFilesCheckbox = NSButton(
            checkboxWithTitle: String(localized: "隠しファイル（名前が . で始まる）を含めない", bundle: bundle), target: nil, action: nil)
        zipSkipsCompressedTypesCheckbox = NSButton(
            checkboxWithTitle: String(localized: "圧縮済みのファイル（zip・jpg・mp4など）は無圧縮で格納", bundle: bundle), target: nil, action: nil)
        tarPreservesOwnerIDsCheckbox = NSButton(
            checkboxWithTitle: String(localized: "追加するファイルの所有者ID（uid / gid）を保存", bundle: bundle), target: nil, action: nil)
        revealsExtractedItemsInFinderCheckbox = NSButton(
            checkboxWithTitle: String(localized: "展開した項目をFinderに表示", bundle: bundle), target: nil, action: nil)
        viewModel = PreferencesViewModel(store: store, hardware: hardware, bundle: bundle)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 240),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init(window: window)
        window.title = String(localized: "設定", bundle: bundle)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.autorecalculatesKeyViewLoop = true
        window.toolbarStyle = .preference
        window.center()
        window.setFrameAutosaveName(Self.frameAutosaveName)
        tabController.tabStyle = .toolbar
        tabController.transitionOptions = []
        tabController.canPropagateSelectedChildViewControllerTitle = false
        configureControls()
        compressionMemoryNote.stringValue = viewModel.maximumMemoryNote
        compressionMemoryNote.preferredMaxLayoutWidth = 360
        compressionMemoryNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        compressionMemoryNote.textColor = .secondaryLabelColor
        // 警告を含む最長の注記の高さを先に確保し、選択でタブの高さが変わらないようにする。
        let memoryNoteSize = compressionMemoryNote.sizeThatFits(NSSize(width: 360, height: CGFloat.greatestFiniteMagnitude))
        compressionMemoryNote.heightAnchor.constraint(greaterThanOrEqualToConstant: ceil(memoryNoteSize.height)).isActive = true
        let saveNote = NSTextField(wrappingLabelWithString: String(localized: "次に開くアーカイブから有効になります。", bundle: bundle))
        saveNote.preferredMaxLayoutWidth = 360
        saveNote.textColor = .secondaryLabelColor
        saveNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        let additionNote = NSTextField(wrappingLabelWithString: String(localized: "ZIPでは常に末尾に追加します。", bundle: bundle))
        additionNote.preferredMaxLayoutWidth = 360
        additionNote.textColor = .secondaryLabelColor
        additionNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        addTab(.general, sections: [
            group(rows: [
                row(String(localized: "新規アーカイブのデフォルトフォーマット:", bundle: bundle), control: defaultFormatPopup),
                row(String(localized: "アーカイブを開くとき:", bundle: bundle), control: openingBehaviorPopup),
                row(String(localized: "変更の書き込み:", bundle: bundle), control: saveBehaviorPopup),
                row("", control: saveNote),
                row(String(localized: "追加した項目の位置:", bundle: bundle), control: additionPositionPopup),
                row("", control: additionNote)
            ]),
            group(rows: [
                checkboxRow(showsHiddenFilesCheckbox),
                checkboxRow(keepsFoldersOnTopCheckbox),
                checkboxRow(showsWelcomeWindowAtLaunchCheckbox),
                checkboxRow(renamesOnClickCheckbox),
                row(String(localized: "フォルダを開くとき:", bundle: bundle), control: folderOpeningPopup)
            ], spanningRows: [0, 1, 2, 3])
        ])
        sevenZipSolidNote.stringValue = String(localized: "ソリッドブロック内の項目を削除すると、そのブロックを再圧縮します", bundle: bundle)
        sevenZipSolidNote.preferredMaxLayoutWidth = 520
        sevenZipSolidNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        sevenZipSolidNote.textColor = .secondaryLabelColor
        zipCompatibilityNote.stringValue = String(localized: "このZIPはmacOSのアーカイブユーティリティやunzipでは開けません", bundle: bundle)
        zipCompatibilityNote.textColor = .secondaryLabelColor
        zipCompatibilityNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        zipCompatibilityNote.preferredMaxLayoutWidth = 520
        prefersSpeedNote.preferredMaxLayoutWidth = 520
        prefersSpeedNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        prefersSpeedNote.textColor = .secondaryLabelColor
        reserveDescription(zipMethodDescription, texts: PreferencesViewModel.zipMethods.map { CompressionOptionHelp.zip($0, bundle: bundle) })
        reserveDescription(sevenZipMethodDescription, texts: CompressionCapability.methods(for: .sevenZip).map {
            CompressionOptionHelp.sevenZip($0, bundle: bundle)
        })
        reserveDescription(lhaMethodDescription, texts: CompressionCapability.methods(for: .lha).map {
            CompressionOptionHelp.lha($0, bundle: bundle)
        })
        let compressionTabs = configureCompressionTabs(panes: PreferencesViewModel.CompressionTab.allCases.map { ($0, compressionSections(for: $0)) })
        addScrollingTab(.compression, sections: [
            group(rows: [checkboxRow(excludesDSStoreCheckbox), checkboxRow(excludesHiddenFilesCheckbox)], spanningRows: [0, 1]),
            compressionTabs
        ])
        addTab(.extraction, sections: [
            group(rows: [
                row(String(localized: "展開したファイルの保存場所:", bundle: bundle), control: extractionDestinationPopup),
                row(String(localized: "フォルダを作成:", bundle: bundle), control: folderPolicyPopup)
            ]),
            group(rows: [
                row(String(localized: "展開後:", bundle: bundle), control: afterExpansionPopup),
                checkboxRow(revealsExtractedItemsInFinderCheckbox)
            ], spanningRows: [1])
        ])
        let powerNote = secondaryNote(String(localized: "圧縮と展開の両方で、自動の並列数に使います。", bundle: bundle), width: 360)
        let dictionaryNote = secondaryNote(viewModel.dictionaryLimitNote, width: 360)
        addTab(.performance, sections: [
            group(rows: [
                row(String(localized: "圧縮の並列数:", bundle: bundle), control: compressionThreadsPopup),
                row("", control: compressionMemoryNote),
                row(String(localized: "展開の辞書上限:", bundle: bundle), control: dictionaryLimitPopup),
                row("", control: dictionaryNote),
                row(String(localized: "電力の使用方針:", bundle: bundle), control: powerPolicyPopup),
                row("", control: powerNote),
                checkboxRow(prefersSpeedCheckbox),
                [prefersSpeedNote, NSGridCell.emptyContentView]
            ], spanningRows: [6, 7])
        ])
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let versionLabel = NSTextField(labelWithString: "KaitoFinder \(version) (\(build))")
        versionLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        updateAvailabilityLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        updateAvailabilityLabel.textColor = .secondaryLabelColor
        updateAvailabilityLabel.preferredMaxLayoutWidth = 520
        // 状態や日時の変化でウインドウを揺らさない。文言は既存の設定幅で折り返す。
        lastUpdateCheckLabel.textColor = .secondaryLabelColor
        lastUpdateCheckLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        lastUpdateCheckLabel.lineBreakMode = .byTruncatingTail
        lastUpdateCheckLabel.widthAnchor.constraint(equalToConstant: 520).isActive = true
        let updateActions = NSStackView(views: [checkForUpdatesButton, lastUpdateCheckLabel])
        updateActions.orientation = .vertical
        updateActions.alignment = .leading
        updateActions.spacing = 10
        updateActions.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        addTab(.updates, sections: [
            versionLabel,
            group(rows: [checkboxRow(automaticallyChecksForUpdatesCheckbox),
                         checkboxRow(automaticallyDownloadsUpdatesCheckbox)], spanningRows: [0, 1]),
            updateAvailabilityLabel,
            updateActions
        ])
        additionPositionPopup.setAccessibilityLabel(String(localized: "追加した項目の位置", bundle: bundle))
        tarCarriedOwnerIDsPopup.setAccessibilityLabel(String(localized: "変更しない項目の所有者ID", bundle: bundle))
        // 長い翻訳も省略しない共通の幅を選び、高さはタブの内容に合わせる。
        let width = tabController.targetContentSizes.reduce(CGFloat(600)) { max($0, $1.width) }
        for (index, item) in tabController.tabViewItems.enumerated() {
            guard let pane = item.viewController else { continue }
            var size = tabController.targetContentSizes[index]
            size.width = width
            // スクロールバーの表示方式が変わっても、ペインからウインドウの幅を広げない。
            pane.view.widthAnchor.constraint(equalToConstant: width).isActive = true
            pane.view.setFrameSize(size)
            // 共通幅と制約を反映した後の必要高も使い、初期計測より高い内容を切り取らない。
            pane.view.layoutSubtreeIfNeeded()
            size.height = max(size.height, ceil(pane.view.fittingSize.height))
            tabController.targetContentSizes[index] = size
            pane.preferredContentSize = size
            pane.view.setFrameSize(size)
        }
        let contentSize = tabController.targetContentSizes[0]
        tabController.preferredContentSize = contentSize
        tabController.view.setFrameSize(contentSize)
        window.contentViewController = tabController
        window.setContentSize(contentSize)
        window.toolbar?.displayMode = .iconAndLabel
        window.toolbar?.allowsUserCustomization = false
        NotificationCenter.default.addObserver(self, selector: #selector(preferencesDidChange(_:)),
                                               name: ArchivePreferencesStore.didChange, object: store)
        // 自動値の表示も、現在の電力・温度状態で更新する。
        NotificationCenter.default.addObserver(self, selector: #selector(hardwareDidChange(_:)),
                                               name: .NSProcessInfoPowerStateDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(hardwareDidChange(_:)),
                                               name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(softwareUpdatesDidChange(_:)),
                                               name: SoftwareUpdateController.didChange, object: softwareUpdater)
        tabController.prepareSelectedPane = { [weak self] in
            guard let self, self.showsCompressionPane else { return }
            self.updateCompressionPaneSize()
        }
        refreshControls()
    }

    required init?(coder: NSCoder) { nil }

    override func close() {
        tabController.completePendingResize(in: window)
        super.close()
    }

    override func showWindow(_ sender: Any?) {
        refreshControls()
        tabController.finishPendingResize()
        if showsCompressionPane { updateCompressionPaneSize() }
        tabController.resizeToSelectedPane()
        super.showWindow(sender)
    }

    private func configureControls() {
        folderOpeningPopup.addItems(withTitles: [String(localized: "フォルダに移動", bundle: bundle),
                                                 String(localized: "その場で展開", bundle: bundle)])
        compressionThreadsPopup.addItems(withTitles: viewModel.compressionThreadTitles)
        powerPolicyPopup.addItems(withTitles: viewModel.powerPolicyTitles)
        dictionaryLimitPopup.addItems(withTitles: viewModel.dictionaryLimitTitles)
        defaultFormatPopup.addItems(withTitles: ArchivePreferences.formats.map { ArchiveSavePanelController.title(for: $0, bundle: bundle) })
        saveBehaviorPopup.addItems(withTitles: [String(localized: "すぐに書き込む", bundle: bundle),
                                               String(localized: "保存時にまとめて書き込む", bundle: bundle)])
        openingBehaviorPopup.addItems(withTitles: [String(localized: "macOSの設定に従う", bundle: bundle),
                                                  String(localized: "新しいタブ", bundle: bundle),
                                                  String(localized: "新しいウインドウ", bundle: bundle)])
        additionPositionPopup.addItems(withTitles: [String(localized: "末尾", bundle: bundle),
            String(localized: "先頭（編集のたびに全体を書き直す）", bundle: bundle)])
        tarCarriedOwnerIDsPopup.addItems(withTitles: [String(localized: "そのまま保つ", bundle: bundle),
            String(localized: "0に戻す（編集のたびに全体を書き直す）", bundle: bundle)])
        zipMethodPopup.addItems(withTitles: [String(localized: "Deflate", bundle: bundle), String(localized: "無圧縮", bundle: bundle), "BZip2", "LZMA", "XZ", String(localized: "Zstandard", bundle: bundle), String(localized: "PPMd", bundle: bundle)])
        let defaults = ArchivePreferences()
        if let index = PreferencesViewModel.zipMethods.firstIndex(of: defaults.zipMethod) {
            markStandardItem(in: zipMethodPopup, at: index)
        }
        sevenZipFilterPopup.addItems(withTitles: ArchivePreferences.SevenZipFilter.allCases.map { $0.title(bundle: bundle) })
        if let index = ArchivePreferences.SevenZipFilter.allCases.firstIndex(of: defaults.sevenZipFilter) {
            markStandardItem(in: sevenZipFilterPopup, at: index)
        }
        sevenZipFilterPopup.setAccessibilityLabel(String(localized: "フィルタ", bundle: bundle))
        // 最長のレベル名も初期計測に含め、方式の変更で幅を変えない。
        let display = viewModel.display
        for (popup, format) in compressionLevelPopups {
            popup.addItems(withTitles: display.levelTitles(for: format))
            popup.toolTip = CompressionOptionHelp.level(bundle: bundle)
        }
        for (popup, format) in compressionMethodPopups {
            let methods = CompressionCapability.methods(for: format)
            popup.addItems(withTitles: methods.map { $0.title(bundle: bundle) })
            if let method = CompressionCapability.saved(for: format, in: defaults).capability?.method, let index = methods.firstIndex(of: method) {
                markStandardItem(in: popup, at: index)
            }
        }
        zipLevelSlider.toolTip = CompressionOptionHelp.level(bundle: bundle)
        zipSkipsCompressedTypesCheckbox.toolTip = CompressionOptionHelp.skipsCompressedTypes(bundle: bundle)
        sevenZipSolidCheckbox.toolTip = CompressionOptionHelp.solid(bundle: bundle)
        compressionThreadsPopup.toolTip = CompressionOptionHelp.threads(bundle: bundle)
        powerPolicyPopup.toolTip = CompressionOptionHelp.power(bundle: bundle)
        dictionaryLimitPopup.toolTip = viewModel.dictionaryLimitNote
        prefersSpeedCheckbox.toolTip = CompressionOptionHelp.speed(bundle: bundle)
        extractionDestinationPopup.addItems(withTitles: [String(localized: "アーカイブと同じディレクトリ内", bundle: bundle), String(localized: "場所を選択…", bundle: bundle)])
        afterExpansionPopup.addItems(withTitles: [String(localized: "アーカイブをそのままにする", bundle: bundle),
                                                 String(localized: "アーカイブをゴミ箱に入れる", bundle: bundle)])
        folderPolicyPopup.addItems(withTitles: [String(localized: "常に", bundle: bundle), String(localized: "複数の項目があるとき", bundle: bundle),
                                              String(localized: "作らない", bundle: bundle)])
        let actions: [(NSControl, Selector)] = [
            (showsWelcomeWindowAtLaunchCheckbox, #selector(changeShowsWelcomeWindowAtLaunch(_:))),
            (showsHiddenFilesCheckbox, #selector(changeShowsHiddenFiles(_:))),
            (keepsFoldersOnTopCheckbox, #selector(changeKeepsFoldersOnTop(_:))),
            (renamesOnClickCheckbox, #selector(changeRenamesOnClick(_:))),
            (excludesDSStoreCheckbox, #selector(changeExcludesDSStore(_:))),
            (excludesHiddenFilesCheckbox, #selector(changeExcludesHiddenFiles(_:))),
            (defaultFormatPopup, #selector(changeDefaultFormat(_:))),
            (saveBehaviorPopup, #selector(changeSaveBehavior(_:))),
            (openingBehaviorPopup, #selector(changeOpeningBehavior(_:))),
            (folderOpeningPopup, #selector(changeFolderOpening(_:))),
            (additionPositionPopup, #selector(changeAdditionPosition(_:))),
            (tarCarriedOwnerIDsPopup, #selector(changeTarCarriedOwnerIDs(_:))),
            (compressionThreadsPopup, #selector(changeCompressionThreads(_:))),
            (powerPolicyPopup, #selector(changePowerPolicy(_:))),
            (dictionaryLimitPopup, #selector(changeDictionaryLimit(_:))),
            (prefersSpeedCheckbox, #selector(changePrefersSpeed(_:))),
            (sevenZipSolidCheckbox, #selector(changeSevenZipSolid(_:))),
            (sevenZipFilterPopup, #selector(changeSevenZipFilter(_:))),
            (zipMethodPopup, #selector(changeZipMethod(_:))),
            (zipLevelSlider, #selector(changeZipLevel(_:))),
            (zipSkipsCompressedTypesCheckbox, #selector(changeZipSkipsCompressedTypes(_:))),
            (tarGzipLevelSlider, #selector(changeTarGzipLevel(_:))),
            (tarBzip2LevelSlider, #selector(changeTarBzip2Level(_:))),
            (tarPreservesOwnerIDsCheckbox, #selector(changeTarPreservesOwnerIDs(_:))),
            (extractionDestinationPopup, #selector(changeExtractionDestination(_:))),
            (folderPolicyPopup, #selector(changeFolderPolicy(_:))),
            (afterExpansionPopup, #selector(changeAfterExpansion(_:))),
            (revealsExtractedItemsInFinderCheckbox, #selector(changeRevealsExtractedItemsInFinder(_:))),
            (automaticallyChecksForUpdatesCheckbox, #selector(changeAutomaticallyChecksForUpdates(_:))),
            (automaticallyDownloadsUpdatesCheckbox, #selector(changeAutomaticallyDownloadsUpdates(_:))),
            (checkForUpdatesButton, #selector(checkForUpdates(_:)))
        ]
        for (control, action) in actions { control.target = self; control.action = action }
        for (popup, _) in compressionMethodPopups { popup.target = self; popup.action = #selector(changeCompressionMethod(_:)) }
        for (popup, _) in compressionLevelPopups { popup.target = self; popup.action = #selector(changeCompressionLevel(_:)) }
        zipLevelSlider.setAccessibilityLabel(String(localized: "圧縮レベル", bundle: bundle))
        tarGzipLevelSlider.setAccessibilityLabel(String(localized: "gzipレベル", bundle: bundle))
        tarBzip2LevelSlider.setAccessibilityLabel(String(localized: "bzip2レベル", bundle: bundle))
    }

    private func secondaryNote(_ text: String, width: CGFloat = 520) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.preferredMaxLayoutWidth = width
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        return label
    }

    private func reserveDescription(_ label: NSTextField, texts: [String]) {
        label.preferredMaxLayoutWidth = 520
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        label.identifier = NSUserInterfaceItemIdentifier("preferences.compression.methodDescription")
        let height = texts.reduce(CGFloat(0)) { height, text in
            label.stringValue = text
            return max(height, label.sizeThatFits(NSSize(width: 520, height: CGFloat.greatestFiniteMagnitude)).height)
        }
        label.stringValue = texts.first ?? ""
        label.widthAnchor.constraint(greaterThanOrEqualToConstant: 520).isActive = true
        label.heightAnchor.constraint(equalToConstant: ceil(height)).isActive = true
    }

    private func tarLevelRow(_ title: String, control: NSView, format: GyoshukuKit.ArchiveFormat) -> [NSView] {
        let help = CompressionOptionHelp.tar(format, bundle: bundle)
        let views = row(title, control: control)
        views[0].toolTip = help
        let levelHelp = joinedSentences(help, CompressionOptionHelp.level(bundle: bundle))
        control.toolTip = levelHelp
        for child in control.subviews { child.toolTip = levelHelp }
        return views
    }

    private func markStandardItem(in popup: NSPopUpButton, at index: Int) {
        guard let item = popup.item(at: index) else { return }
        item.title = String(format: String(localized: "%@（デフォルト）", bundle: bundle), item.title)
    }

    private func compressionSections(for tab: PreferencesViewModel.CompressionTab) -> [NSView] {
        switch tab {
        case .zip:
            [group(rows: [
                row(String(localized: "圧縮方式:", bundle: bundle), control: zipMethodPopup),
                [zipMethodDescription, NSGridCell.emptyContentView],
                row(String(localized: "圧縮レベル:", bundle: bundle), control: levelControl(zipLevelSlider, label: zipLevelLabel)),
                checkboxRow(zipSkipsCompressedTypesCheckbox)
            ], spanningRows: [1, 3]), zipCompatibilityNote]
        case .sevenZip:
            [group(rows: [
                row(String(localized: "圧縮方式:", bundle: bundle), control: sevenZipMethodPopup),
                [sevenZipMethodDescription, NSGridCell.emptyContentView],
                row(String(localized: "圧縮レベル:", bundle: bundle), control: sevenZipLevelPopup),
                checkboxRow(sevenZipSolidCheckbox),
                row(String(localized: "フィルタ:", bundle: bundle), control: sevenZipFilterPopup),
                [sevenZipSolidNote, NSGridCell.emptyContentView]
            ], spanningRows: [1, 3, 5])]
        case .tar:
            [group(rows: [
                tarLevelRow(String(localized: "gzipレベル:", bundle: bundle), control: levelControl(tarGzipLevelSlider, label: tarGzipLevelLabel), format: .tarGzip),
                tarLevelRow(String(localized: "bzip2レベル:", bundle: bundle), control: levelControl(tarBzip2LevelSlider, label: tarBzip2LevelLabel), format: .tarBzip2),
                tarLevelRow(String(localized: "xzレベル:", bundle: bundle), control: tarXZLevelPopup, format: .tarXZ),
                tarLevelRow(String(localized: "zstdレベル:", bundle: bundle), control: tarZstdLevelPopup, format: .tarZstd),
                tarLevelRow(String(localized: "lzipレベル:", bundle: bundle), control: tarLzipLevelPopup, format: .tarLzip),
                tarLevelRow(String(localized: "lzmaレベル:", bundle: bundle), control: tarLZMALevelPopup, format: .tarLZMA),
                checkboxRow(tarPreservesOwnerIDsCheckbox),
                row(String(localized: "変更しない項目の所有者ID:", bundle: bundle), control: tarCarriedOwnerIDsPopup)
            ], spanningRows: [6]),
             secondaryNote(String(localized: "単体のファイル（.gz・.bz2・.xz・.zst・.lz・.lzma）にも同じレベルを使います。tar・tar.lz4・tar.br・tar.lzfse・tar.Zには設定がありません。", bundle: bundle))]
        case .lha:
            [group(rows: [
                row(String(localized: "圧縮方式:", bundle: bundle), control: lhaMethodPopup),
                [lhaMethodDescription, NSGridCell.emptyContentView],
                row(String(localized: "圧縮レベル:", bundle: bundle), control: lhaLevelPopup)
            ], spanningRows: [1])]
        }
    }

    private func configureCompressionTabs(panes: [(PreferencesViewModel.CompressionTab, [NSView])]) -> NSView {
        compressionTabView.tabViewType = .topTabsBezelBorder
        compressionTabView.identifier = NSUserInterfaceItemIdentifier("preferences.compression.formats")
        var maximum = NSSize.zero
        // 非選択タブは階層から外れるため、追加する前に各ペインの必要寸法を測る。
        for (tab, sections) in panes {
            let button = NSButton(title: String(localized: "デフォルトに戻す", bundle: bundle),
                                  target: self, action: #selector(resetCompressionDefaults(_:)))
            button.bezelStyle = .rounded
            button.identifier = NSUserInterfaceItemIdentifier("preferences.compression.reset." + tab.rawValue)
            button.toolTip = String(format: String(localized: "%@の設定をデフォルトに戻します。", bundle: bundle), tab.title)
            button.setAccessibilityLabel(String(format: String(localized: "%@の設定をデフォルトに戻す", bundle: bundle), tab.title))
            compressionResetButtons[tab] = button
            let actions = NSStackView(views: [NSView(), button])
            actions.spacing = 0
            actions.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
            let pane = PreferencesScrollDocumentView()
            let stack = NSStackView(views: sections + [actions])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.detachesHiddenViews = false
            stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
            stack.spacing = 14
            for section in sections + [actions] { section.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -4).isActive = true }
            let required = stack.fittingSize
            let size = NSSize(width: ceil(required.width) + 32, height: ceil(required.height) + 32)
            maximum.width = max(maximum.width, size.width)
            maximum.height = max(maximum.height, size.height)
            compressionPaneHeights.append(size.height)
            pane.setFrameSize(size)
            stack.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: pane.leadingAnchor, constant: 16),
                stack.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -16),
                stack.topAnchor.constraint(equalTo: pane.topAnchor, constant: 16)
            ])
            let item = NSTabViewItem(identifier: "preferences.compression." + tab.rawValue)
            item.label = tab.title
            item.view = pane
            compressionTabView.setFrameSize(NSSize(width: maximum.width + 32, height: maximum.height + 64))
            compressionTabView.addTabViewItem(item)
        }
        let border = NSSize(width: compressionTabView.frame.width - compressionTabView.contentRect.width,
                            height: compressionTabView.frame.height - compressionTabView.contentRect.height)
        compressionBorderHeight = border.height
        // NSTabViewの整列矩形の外に描かれる標準ベゼルもコンテナ内に収める。
        let insets = compressionTabView.alignmentRectInsets
        let container = PreferencesScrollDocumentView()
        compressionTabView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(compressionTabView)
        let height = container.heightAnchor.constraint(equalToConstant: compressionPaneHeights[viewModel.initialCompressionTabIndex] + border.height)
        compressionTabHeight = height
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: maximum.width + border.width),
            height,
            compressionTabView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: insets.left),
            compressionTabView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -insets.right),
            compressionTabView.topAnchor.constraint(equalTo: container.topAnchor, constant: insets.top),
            compressionTabView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -insets.bottom)
        ])
        compressionTabView.selectTabViewItem(at: viewModel.initialCompressionTabIndex)
        compressionTabView.delegate = self
        return container
    }

    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        // 非表示の内部タブ変更では、表示中の別ペインの伸縮を止めない。
        if showsCompressionPane { tabController.finishPendingResize() }
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard let item = tabViewItem, let index = tabView.tabViewItems.firstIndex(of: item),
              compressionPaneHeights.indices.contains(index) else { return }
        updateCompressionPaneSize()
        guard showsCompressionPane else { return }
        tabController.resizeToSelectedPane(fading: item.view?.subviews.first)
    }

    private func updateCompressionPaneSize() {
        guard let stack = compressionStack, let scroll = compressionScroll,
              let tabHeight = compressionTabHeight, let documentHeight = compressionDocumentHeight,
              let item = compressionTabView.selectedTabViewItem,
              let index = compressionTabView.tabViewItems.firstIndex(of: item),
              let paneIndex = compressionPaneIndex, tabController.targetContentSizes.indices.contains(paneIndex) else { return }
        stack.layoutSubtreeIfNeeded()
        let innerHeight = compressionPaneHeights[index] + compressionBorderHeight
        let height = ceil(stack.fittingSize.height) + PreferencesLayout.panePadding + innerHeight - tabHeight.constant
        let window = self.window
        let visibleHeight = (window?.screen ?? NSScreen.main)?.visibleFrame.height ?? PreferencesLayout.fallbackVisibleHeight
        let titlebar = window?.frameRect(forContentRect: .zero).height ?? PreferencesLayout.fallbackTitlebarHeight
        let available = max(1, visibleHeight - titlebar - PreferencesLayout.screenMargin)
        let scrolls = height > PreferencesLayout.maximumPaneHeight || height > available
        tabController.targetContentSizes[paneIndex].height = scrolls ? min(height, PreferencesLayout.maximumPaneHeight, available) : height
        // スクロール位置は最初のフレームより先に戻し、不要な二度目のtileを避ける。
        if scroll.contentView.bounds.origin != .zero {
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        tabController.applyLayout(shrinking: innerHeight < tabHeight.constant || height < documentHeight.constant, whenSelected: paneIndex) {
            tabHeight.constant = innerHeight
            documentHeight.constant = height
            scroll.hasVerticalScroller = scrolls
            scroll.tile()
        }
    }

    @objc private func resetCompressionDefaults(_ sender: NSButton) {
        guard let tab = compressionResetButtons.first(where: { $0.value === sender })?.key else { return }
        viewModel.resetCompressionDefaults(for: tab)
    }

    private func levelControl(_ slider: NSSlider, label: NSTextField) -> NSView {
        slider.toolTip = CompressionOptionHelp.level(bundle: bundle)
        slider.numberOfTickMarks = 9
        slider.allowsTickMarkValuesOnly = true
        slider.isContinuous = true
        slider.widthAnchor.constraint(equalToConstant: 220).isActive = true
        label.widthAnchor.constraint(equalToConstant: 24).isActive = true
        label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        label.textColor = .secondaryLabelColor
        label.alignment = .right
        let stack = NSStackView(views: [slider, label])
        // ラベルの整列矩形からはみ出す左右2ポイントを確保する。
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        stack.spacing = 12
        stack.alignment = .centerY
        return stack
    }

    private func row(_ title: String, control: NSView) -> [NSView] {
        ArchiveFormRow.make(title, control: control)
    }

    private func checkboxRow(_ button: NSButton) -> [NSView] {
        ArchiveFormRow.checkbox(button, width: 520)
    }

    private func group(title: String? = nil, rows: [[NSView]], spanningRows: [Int] = []) -> NSView {
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 14
        grid.columnSpacing = 20
        grid.yPlacement = .center
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 0).leadingPadding = 2
        grid.column(at: 1).xPlacement = .trailing
        grid.column(at: 1).trailingPadding = 2
        for row in spanningRows {
            grid.mergeCells(inHorizontalRange: NSRange(location: 0, length: 2), verticalRange: NSRange(location: row, length: 1))
            grid.cell(atColumnIndex: 0, rowIndex: row).xPlacement = .leading
            if rows[row][0] is NSTextField {
                grid.cell(atColumnIndex: 0, rowIndex: row).xPlacement = .fill
            }
        }
        let required = grid.fittingSize
        let box = NSBox()
        box.boxType = .custom
        box.titlePosition = .noTitle
        box.borderWidth = 0.5
        box.cornerRadius = 8
        box.borderColor = .separatorColor
        box.fillColor = .controlBackgroundColor
        box.contentViewMargins = .zero
        let content = box.contentView!
        grid.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            // NSBox の contentView は枠線の内側にある。
            box.widthAnchor.constraint(greaterThanOrEqualToConstant: ceil(required.width) + 32 + box.borderWidth * 2),
            box.heightAnchor.constraint(equalToConstant: ceil(required.height) + 28 + box.borderWidth * 2),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14)
        ])
        guard let title else { return box }
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let header = NSStackView(views: [heading])
        header.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        let section = NSStackView(views: [header, box])
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 8
        box.widthAnchor.constraint(equalTo: section.widthAnchor).isActive = true
        return section
    }

    private func addTab(_ pane: Pane, sections: [NSView]) {
        let stack = sectionStack(for: pane, sections: sections)
        let controller = makePaneController(pane, size: paneSize(for: stack.fittingSize))
        stack.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor, constant: PreferencesLayout.paneInset),
            stack.topAnchor.constraint(equalTo: controller.view.topAnchor, constant: PreferencesLayout.paneInset),
            stack.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor, constant: -PreferencesLayout.paneInset)
        ])
        insertPane(pane, controller: controller)
    }

    /// 内部タブで高さが変わる圧縮ペイン。画面に収まらない高さではスクロールする。
    private func addScrollingTab(_ pane: Pane, sections: [NSView]) {
        let stack = sectionStack(for: pane, sections: sections)
        let required = stack.fittingSize
        let maximumHeight = required.height + (compressionPaneHeights.max() ?? 0)
            - (compressionPaneHeights.indices.contains(viewModel.initialCompressionTabIndex) ? compressionPaneHeights[viewModel.initialCompressionTabIndex] : 0)
        // 長い内容では従来どおりlegacyの幅を確保し、共通幅の計測を保つ。
        let scrollerWidth = maximumHeight > PreferencesLayout.scrollerReservationHeight
            ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        let size = paneSize(for: required, scrollerWidth: scrollerWidth)
        let controller = makePaneController(pane, size: size)
        stack.translatesAutoresizingMaskIntoConstraints = false
        compressionStack = stack
        let scroll = PreferencesScrollView(frame: NSRect(origin: .zero, size: size))
        compressionScroll = scroll
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let document = PreferencesScrollDocumentView(frame: NSRect(origin: .zero, size: size))
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        controller.view.addSubview(scroll)
        // document の最小幅を scroll の必須幅へ伝播させず、表示領域の幅に追従させる。
        let documentWidth = document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)
        documentWidth.priority = .defaultHigh
        let documentHeight = document.heightAnchor.constraint(equalToConstant: size.height)
        compressionDocumentHeight = documentHeight
        let trailing = stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -PreferencesLayout.paneInset)
        scroll.documentTrailingConstraint = trailing
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: controller.view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: controller.view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: controller.view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: controller.view.bottomAnchor),
            documentWidth,
            documentHeight,
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: PreferencesLayout.paneInset),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: PreferencesLayout.paneInset),
            trailing
        ])
        // ペインを加える前に高さを確定するため、これから入る番号を先に決める。
        compressionPaneIndex = tabController.tabViewItems.count
        updateCompressionPaneSize()
        insertPane(pane, controller: controller)
    }

    private func sectionStack(for pane: Pane, sections: [NSView]) -> NSStackView {
        let stack = NSStackView(views: sections)
        stack.identifier = NSUserInterfaceItemIdentifier(pane.sectionsIdentifier)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        stack.spacing = 20
        for section in sections {
            section.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -4).isActive = true
        }
        return stack
    }

    private func paneSize(for required: NSSize, scrollerWidth: CGFloat = 0) -> NSSize {
        NSSize(width: max(600, ceil(required.width) + PreferencesLayout.panePadding + scrollerWidth),
               height: ceil(required.height) + PreferencesLayout.panePadding)
    }

    private func makePaneController(_ pane: Pane, size: NSSize) -> NSViewController {
        let controller = NSViewController()
        controller.title = pane.title(bundle: bundle)
        controller.view = PreferencesScrollDocumentView()
        tabController.targetContentSizes.append(size)
        controller.view.setFrameSize(size)
        return controller
    }

    private func insertPane(_ pane: Pane, controller: NSViewController) {
        controller.preferredContentSize = tabController.targetContentSizes.last!
        let title = pane.title(bundle: bundle)
        let item = NSTabViewItem(viewController: controller)
        item.identifier = pane.identifier
        item.label = title
        item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: title)
        tabController.addTabViewItem(item)
    }

    @objc private func preferencesDidChange(_ notification: Notification) { refreshControls() }
    @objc nonisolated private func hardwareDidChange(_ notification: Notification) {
        // 電力通知は background queue から届くため、表示更新を main actor へ送る。
        Task { @MainActor [weak self] in self?.refreshControls() }
    }
    @objc private func softwareUpdatesDidChange(_ notification: Notification) { refreshUpdateControls() }

    @objc private func changeAutomaticallyChecksForUpdates(_ sender: NSButton) {
        softwareUpdater.automaticallyChecksForUpdates = sender.state == .on
        refreshUpdateControls()
    }

    @objc private func changeAutomaticallyDownloadsUpdates(_ sender: NSButton) {
        softwareUpdater.automaticallyDownloadsUpdates = sender.state == .on
        refreshUpdateControls()
    }

    @objc private func checkForUpdates(_ sender: NSButton) { softwareUpdater.checkForUpdates() }

    private func refreshUpdateControls() {
        automaticallyChecksForUpdatesCheckbox.state = softwareUpdater.automaticallyChecksForUpdates ? .on : .off
        automaticallyChecksForUpdatesCheckbox.isEnabled = softwareUpdater.isAvailable
        automaticallyDownloadsUpdatesCheckbox.state = softwareUpdater.automaticallyDownloadsUpdates ? .on : .off
        automaticallyDownloadsUpdatesCheckbox.isEnabled = softwareUpdater.isAvailable
            && softwareUpdater.automaticallyChecksForUpdates && softwareUpdater.allowsAutomaticUpdates
        checkForUpdatesButton.isEnabled = softwareUpdater.canCheckForUpdates
        let lastCheck = softwareUpdater.lastUpdateCheckDate.map {
            DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short)
        } ?? String(localized: "未確認", bundle: bundle)
        lastUpdateCheckLabel.stringValue = String(format: String(localized: "最終確認: %@", bundle: bundle), lastCheck)
        lastUpdateCheckLabel.toolTip = lastUpdateCheckLabel.stringValue
        updateAvailabilityLabel.stringValue = softwareUpdater.isAvailable
            ? String(localized: "ダウンロードしたアップデートは、KaitoFinderの終了時にインストールされます。", bundle: bundle)
            : String(localized: "このビルドでは自動更新を利用できません。", bundle: bundle)
    }

    private func refreshControls() {
        refreshUpdateControls()
        let display = viewModel.display, preferences = display.preferences
        for (tab, button) in compressionResetButtons {
            button.isEnabled = !display.compressionDefaultsAreCurrent(for: tab)
        }
        showsWelcomeWindowAtLaunchCheckbox.state = preferences.showsWelcomeWindowAtLaunch ? .on : .off
        keepsFoldersOnTopCheckbox.state = preferences.keepsFoldersOnTop ? .on : .off
        showsHiddenFilesCheckbox.state = preferences.showsHiddenFiles ? .on : .off
        renamesOnClickCheckbox.state = preferences.renamesOnClick ? .on : .off
        excludesDSStoreCheckbox.state = preferences.excludesDSStore ? .on : .off
        excludesHiddenFilesCheckbox.state = preferences.excludesHiddenFiles ? .on : .off
        defaultFormatPopup.selectItem(at: display.defaultFormatIndex)
        saveBehaviorPopup.selectItem(at: display.saveBehaviorIndex)
        openingBehaviorPopup.selectItem(at: display.openingBehaviorIndex)
        folderOpeningPopup.selectItem(at: display.folderOpeningIndex)
        additionPositionPopup.selectItem(at: display.additionPositionIndex)
        tarCarriedOwnerIDsPopup.selectItem(at: display.tarCarriedOwnerIDsIndex)
        let threadTitles = display.compressionThreadTitles
        if compressionThreadsPopup.itemTitles != threadTitles {
            compressionThreadsPopup.removeAllItems()
            compressionThreadsPopup.addItems(withTitles: threadTitles)
        }
        compressionThreadsPopup.selectItem(at: display.compressionThreadIndex)
        powerPolicyPopup.selectItem(at: display.powerPolicyIndex)
        dictionaryLimitPopup.selectItem(at: display.dictionaryLimitIndex)
        prefersSpeedCheckbox.state = preferences.prefersSpeed ? .on : .off
        let memoryNote = display.memoryNote
        compressionMemoryNote.stringValue = memoryNote.text
        compressionMemoryNote.textColor = memoryNote.warns ? .systemOrange : .secondaryLabelColor
        zipMethodPopup.selectItem(at: display.zipMethodIndex)
        let zipLevels = display.zipLevels
        zipLevelSlider.minValue = Double(zipLevels.lowerBound)
        zipLevelSlider.maxValue = Double(zipLevels.upperBound)
        zipLevelSlider.numberOfTickMarks = zipLevels.count
        zipLevelSlider.integerValue = display.zipLevel
        zipLevelLabel.stringValue = display.zipLevelLabel
        zipLevelSlider.isEnabled = preferences.zipMethod != .stored
        zipLevelLabel.textColor = zipLevelSlider.isEnabled ? .secondaryLabelColor : .disabledControlTextColor
        zipCompatibilityNote.isHidden = !display.showsZipCompatibilityNote
        refreshCompressionFormats(display)
        zipSkipsCompressedTypesCheckbox.state = preferences.zipSkipsCompressedTypes ? .on : .off
        tarGzipLevelSlider.integerValue = preferences.tarGzipLevel
        tarGzipLevelLabel.stringValue = display.tarGzipLevelLabel
        tarBzip2LevelSlider.integerValue = preferences.tarBzip2Level
        tarBzip2LevelLabel.stringValue = display.tarBzip2LevelLabel
        tarPreservesOwnerIDsCheckbox.state = preferences.tarPreservesOwnerIDs ? .on : .off
        extractionDestinationPopup.selectItem(at: display.extractionDestinationIndex)
        folderPolicyPopup.selectItem(at: display.folderPolicyIndex)
        afterExpansionPopup.selectItem(at: display.afterExpansionIndex)
        revealsExtractedItemsInFinderCheckbox.state = preferences.revealsExtractedItemsInFinder ? .on : .off
    }

    // 方式とレベルのポップアップが、どの形式を変更するか。
    private var compressionMethodPopups: [(NSPopUpButton, GyoshukuKit.ArchiveFormat)] {
        [(sevenZipMethodPopup, .sevenZip), (lhaMethodPopup, .lha)]
    }
    private var compressionLevelPopups: [(NSPopUpButton, GyoshukuKit.ArchiveFormat)] {
        [(sevenZipLevelPopup, .sevenZip), (lhaLevelPopup, .lha), (tarXZLevelPopup, .tarXZ),
         (tarZstdLevelPopup, .tarZstd), (tarLzipLevelPopup, .tarLzip), (tarLZMALevelPopup, .tarLZMA)]
    }

    private func refreshCompressionFormats(_ display: PreferencesDisplay) {
        for (popup, format) in compressionLevelPopups {
            let titles = display.levelTitles(for: format)
            if popup.itemTitles != titles {
                popup.removeAllItems()
                popup.addItems(withTitles: titles)
            }
            popup.selectItem(at: display.levelIndex(for: format))
        }
        for (popup, format) in compressionMethodPopups { popup.selectItem(at: display.methodIndex(for: format)) }
        sevenZipSolidCheckbox.state = display.preferences.sevenZipSolid ? .on : .off
        sevenZipFilterPopup.selectItem(at: ArchivePreferences.SevenZipFilter.allCases.firstIndex(of: display.preferences.sevenZipFilter)!)
        sevenZipSolidNote.isHidden = !display.preferences.sevenZipSolid
        updateMethodHelp(zipMethodPopup, texts: PreferencesViewModel.zipMethods.map { CompressionOptionHelp.zip($0, bundle: bundle) },
                         description: zipMethodDescription)
        updateMethodHelp(sevenZipMethodPopup, texts: CompressionCapability.methods(for: .sevenZip).map { CompressionOptionHelp.sevenZip($0, bundle: bundle) },
                         description: sevenZipMethodDescription)
        updateMethodHelp(lhaMethodPopup, texts: CompressionCapability.methods(for: .lha).map { CompressionOptionHelp.lha($0, bundle: bundle) },
                         description: lhaMethodDescription)
        updateMethodHelp(sevenZipFilterPopup, texts: ArchivePreferences.SevenZipFilter.allCases.map {
            CompressionOptionHelp.filter($0, bundle: bundle)
        })
    }

    private func updateMethodHelp(_ popup: NSPopUpButton, texts: [String], description: NSTextField? = nil) {
        for (item, text) in zip(popup.itemArray, texts) { item.toolTip = text }
        popup.toolTip = popup.selectedItem?.toolTip
        description?.stringValue = popup.toolTip ?? ""
    }

    @objc private func changeSevenZipSolid(_ sender: NSButton) { viewModel.changeSevenZipSolid(to: sender.state == .on) }
    @objc private func changeSevenZipFilter(_ sender: NSPopUpButton) { viewModel.selectSevenZipFilter(at: sender.indexOfSelectedItem) }
    @objc private func changeCompressionMethod(_ sender: NSPopUpButton) {
        guard let format = compressionMethodPopups.first(where: { $0.0 === sender })?.1 else { return }
        viewModel.selectMethod(at: sender.indexOfSelectedItem, for: format)
    }
    @objc private func changeCompressionLevel(_ sender: NSPopUpButton) {
        guard let format = compressionLevelPopups.first(where: { $0.0 === sender })?.1 else { return }
        viewModel.selectLevel(at: sender.indexOfSelectedItem, for: format)
    }

    @objc private func changeDefaultFormat(_ sender: NSPopUpButton) { viewModel.selectDefaultFormat(at: sender.indexOfSelectedItem) }
    @objc private func changeSaveBehavior(_ sender: NSPopUpButton) { viewModel.selectSaveBehavior(at: sender.indexOfSelectedItem) }
    @objc private func changeOpeningBehavior(_ sender: NSPopUpButton) { viewModel.selectOpeningBehavior(at: sender.indexOfSelectedItem) }
    @objc private func changeFolderOpening(_ sender: NSPopUpButton) { viewModel.selectFolderOpening(at: sender.indexOfSelectedItem) }
    @objc private func changeKeepsFoldersOnTop(_ sender: NSButton) { viewModel.changeKeepsFoldersOnTop(to: sender.state == .on) }
    @objc private func changeShowsHiddenFiles(_ sender: NSButton) { viewModel.changeShowsHiddenFiles(to: sender.state == .on) }
    @objc private func changeRenamesOnClick(_ sender: NSButton) { viewModel.changeRenamesOnClick(to: sender.state == .on) }
    @objc private func changeShowsWelcomeWindowAtLaunch(_ sender: NSButton) {
        viewModel.changeShowsWelcomeWindowAtLaunch(to: sender.state == .on)
    }
    @objc private func changeExcludesDSStore(_ sender: NSButton) { viewModel.changeExcludesDSStore(to: sender.state == .on) }
    @objc private func changeExcludesHiddenFiles(_ sender: NSButton) { viewModel.changeExcludesHiddenFiles(to: sender.state == .on) }
    @objc private func changeAdditionPosition(_ sender: NSPopUpButton) {
        guard PreferencesViewModel.additionPositions.indices.contains(sender.indexOfSelectedItem) else { return }
        viewModel.changeAdditionPosition(to: PreferencesViewModel.additionPositions[sender.indexOfSelectedItem])
    }
    @objc private func changeTarCarriedOwnerIDs(_ sender: NSPopUpButton) {
        guard PreferencesViewModel.tarCarriedOwnerPolicies.indices.contains(sender.indexOfSelectedItem) else { return }
        viewModel.changeTarCarriedOwnerIDs(to: PreferencesViewModel.tarCarriedOwnerPolicies[sender.indexOfSelectedItem])
    }
    @objc private func changeZipMethod(_ sender: NSPopUpButton) { viewModel.selectZipMethod(at: sender.indexOfSelectedItem) }
    @objc private func changeCompressionThreads(_ sender: NSPopUpButton) {
        viewModel.selectCompressionThreads(at: sender.indexOfSelectedItem)
    }
    @objc private func changePowerPolicy(_ sender: NSPopUpButton) {
        viewModel.selectPowerPolicy(at: sender.indexOfSelectedItem)
    }
    @objc private func changeDictionaryLimit(_ sender: NSPopUpButton) {
        viewModel.selectDictionaryLimit(at: sender.indexOfSelectedItem)
    }
    @objc private func changePrefersSpeed(_ sender: NSButton) { viewModel.changePrefersSpeed(to: sender.state == .on) }
    @objc private func changeZipLevel(_ sender: NSSlider) { viewModel.changeZipLevel(to: sender.integerValue) }
    @objc private func changeZipSkipsCompressedTypes(_ sender: NSButton) { viewModel.changeZipSkipsCompressedTypes(to: sender.state == .on) }
    @objc private func changeTarGzipLevel(_ sender: NSSlider) { viewModel.changeTarGzipLevel(to: sender.integerValue) }
    @objc private func changeTarBzip2Level(_ sender: NSSlider) { viewModel.changeTarBzip2Level(to: sender.integerValue) }
    @objc private func changeTarPreservesOwnerIDs(_ sender: NSButton) { viewModel.changeTarPreservesOwnerIDs(to: sender.state == .on) }
    @objc private func changeExtractionDestination(_ sender: NSPopUpButton) { viewModel.selectExtractionDestination(at: sender.indexOfSelectedItem) }
    @objc private func changeFolderPolicy(_ sender: NSPopUpButton) { viewModel.selectFolderPolicy(at: sender.indexOfSelectedItem) }
    @objc private func changeAfterExpansion(_ sender: NSPopUpButton) { viewModel.selectAfterExpansion(at: sender.indexOfSelectedItem) }
    @objc private func changeRevealsExtractedItemsInFinder(_ sender: NSButton) { viewModel.changeRevealsExtractedItemsInFinder(to: sender.state == .on) }
}
