import Foundation
import XCTest
@testable import KaitoFinder

/// テストバンドルの principal class（project.pbxproj の INFOPLIST_KEY_NSPrincipalClass）。全テストより先に 1 回だけ生成され、
/// 1. PendingWorkRegistry / StagingRegistry をプロセス専用の一時領域へ、ArchivePreferencesStore をプロセス専用の suite へ向ける。
///    suite は各テストの前に空にし、全テストの後に消す。利用者の設定キー（.standard）には触れない。
/// 2. ウインドウの自動アニメーションを無効にする（理由は init のコメントと design.md 11.1）。
/// 3. AppKit が .standard へ書く autosave 値（`autosaveKeys`）を開始時に退避し、各テストの前に消し、全テストの後に戻す。
/// 名前順で最後に動く ZZProcessHealthTests が 2 の登録を検査する。
nonisolated final class TestProcessSetup: NSObject, XCTestObservation {
    static let autosaveKeys = [
        "NSTableView Sort Ordering v2 \(ArchiveWindowController.columnsAutosaveName)",
        "NSTableView Columns v3 \(ArchiveWindowController.columnsAutosaveName)",
        "NSTableView Supports v2 \(ArchiveWindowController.columnsAutosaveName)",
        "NSToolbar Configuration \(ArchiveWindowController.toolbarAutosaveName)",
        "NSWindow Frame \(ArchiveWindowController.frameAutosaveName)",
        "NSWindow Frame \(PreferencesWindowController.frameAutosaveName)",
        "NSWindow Frame \(ArchiveViewOptionsController.frameAutosaveName)"
    ]
    static let preferencesSuiteName = "KaitoFinderTests-\(ProcessInfo.processInfo.processIdentifier)"

    private let savedAutosaveValues: [String: Any]

    override init() {
        savedAutosaveValues = Dictionary(uniqueKeysWithValues: Self.autosaveKeys.compactMap { key in
            UserDefaults.standard.object(forKey: key).map { (key, $0) }
        })
        super.init()
        PendingWorkRegistry.shared = PendingWorkRegistry(fileURL: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("KaitoFinderTests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
            .appendingPathComponent("pending-work.json"))
        StagingRegistry.shared = StagingRegistry(root: URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("KaitoFinderTests-\(ProcessInfo.processInfo.processIdentifier)/Staging", isDirectory: true))
        // 異常終了した実行と pid が重なっても、残った値を読まない。
        Self.removePreferences()
        // アプリが起動時に作った AppDelegate は、差し替える前の store（.standard）を持ち続ける。
        MainActor.assumeIsolated {
            ArchivePreferencesStore.shared = ArchivePreferencesStore(defaults: UserDefaults(suiteName: Self.preferencesSuiteName)!)
        }
        // テストで表示されないウインドウでも、シート表示・文書のcloseは
        // _NSWindowTransformAnimationを開始する。_runBlockingが完了せず、
        // GCDワーカーを占有したまま残る（全件実行でtask_threadsが9→96、うち80が待機）。
        // プールが枯渇するとNSDocumentControllerのCoordinationキューが動けず、
        // 内包書庫を開くテストが順序依存でタイムアウトする。開始前の無効化で23以下に収まる。
        // principal classとして全テストより先に登録する。揮発性の登録ドメインのみを使い、
        // アプリの保存済み設定には書き込まない。
        UserDefaults.standard.register(defaults: ["NSAutomaticWindowAnimationsEnabled": false])

        // AppKitはテストホスト（実アプリ）のdefaultsへ書く。ユーザーの値を開始時に退避し、
        // 各テストの前にAppKitの保存値を消して、並び順や列・ウインドウの状態を隔離する。
        // ObservationCenterがobserverを保持し、全テストの終了後に元の値を戻す。
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    static func resetAutosaveDefaults() {
        for key in autosaveKeys { UserDefaults.standard.removeObject(forKey: key) }
    }

    static func removePreferences() {
        UserDefaults.standard.removePersistentDomain(forName: preferencesSuiteName)
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        Self.resetAutosaveDefaults()
        Self.removePreferences()
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        Self.removePreferences()
        // 値をすべて消しても空の plist が残る。実行のたびに増えないよう、書き出してからファイルも消す。
        CFPreferencesAppSynchronize(Self.preferencesSuiteName as CFString)
        try? FileManager.default.removeItem(at: URL.libraryDirectory
            .appendingPathComponent("Preferences/\(Self.preferencesSuiteName).plist"))
        for key in Self.autosaveKeys {
            if let value = savedAutosaveValues[key] { UserDefaults.standard.set(value, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        XCTestObservationCenter.shared.removeTestObserver(self)
    }
}
