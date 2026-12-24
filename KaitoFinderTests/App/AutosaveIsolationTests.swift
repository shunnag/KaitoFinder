import AppKit
import XCTest
@testable import KaitoFinder

nonisolated final class AutosaveIsolationTests: XCTestCase {
    @MainActor func testResetRestoresDefaultSortForNextController() async throws {
        let fixture = try ScenarioFixture()
        let (_, first) = try await scenarioDocument(fixture)
        first.outlineView.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
        XCTAssertNotNil(UserDefaults.standard.object(
            forKey: "NSTableView Sort Ordering v2 \(ArchiveWindowController.columnsAutosaveName)"))

        TestProcessSetup.resetAutosaveDefaults()
        for key in TestProcessSetup.autosaveKeys { XCTAssertNil(UserDefaults.standard.object(forKey: key), key) }

        let (_, second) = try await scenarioDocument(fixture)
        XCTAssertEqual(second.outlineView.sortDescriptors.first?.key, "name")
        XCTAssertEqual(second.outlineView.sortDescriptors.first?.ascending, true)
    }

    /// 既定の保存先を使う文書・メニュー・設定の読み書きが、利用者の設定（.standard）を変えないことを確かめる。
    @MainActor func testSharedPreferencesStayOutOfStandardDefaults() async throws {
        let store = ArchivePreferencesStore.shared, original = store.preferences
        defer { store.preferences = original }
        var changed = original
        changed.saveBehavior = original.saveBehavior == .onSave ? .immediate : .onSave
        changed.compressionThreads = original.compressionThreads == 3 ? 2 : 3
        changed.powerPolicy = original.powerPolicy == .alwaysUseAllCores ? .reduceInLowPowerMode : .alwaysUseAllCores
        // 保存するキーは定数を列挙せず、別の suite へ一度保存して集める。
        let reference = try ArchivePreferencesTestDefaults()
        ArchivePreferencesStore(defaults: reference.defaults).preferences = changed
        let keys = try XCTUnwrap(reference.defaults.persistentDomain(forName: reference.name)).keys
        XCTAssertTrue(keys.contains(ArchivePreferencesStore.Key.saveBehavior))
        XCTAssertTrue(keys.contains(ArchivePreferencesStore.Key.lhaLevel))
        let application = try XCTUnwrap(Bundle.main.bundleIdentifier)
        func standardPreferences() -> NSDictionary {
            NSDictionary(dictionary: (UserDefaults.standard.persistentDomain(forName: application) ?? [:]).filter { keys.contains($0.key) })
        }
        let before = standardPreferences()

        store.preferences = changed
        XCTAssertEqual(ArchivePreferencesStore.storedPowerPolicy(), changed.powerPolicy)
        let fixture = try ScenarioFixture(), delegate = AppDelegate()
        _ = try await scenarioDocument(fixture)
        delegate.toggleHiddenFiles(nil)
        delegate.toggleFoldersOnTop(nil)
        XCTAssertEqual(store.preferences.showsHiddenFiles, !original.showsHiddenFiles)
        XCTAssertEqual(store.preferences.keepsFoldersOnTop, !original.keepsFoldersOnTop)
        XCTAssertEqual(standardPreferences(), before)
    }

    /// 各テストの前と全テストの後に使う `removePreferences` が、共有の suite の値をすべて消し、設定を既定値へ戻すことを確かめる。
    @MainActor func testPreferencesSuiteIsRemoved() {
        // 消した suite は、nil のほか空の辞書としても返る。
        let suite = { UserDefaults.standard.persistentDomain(forName: TestProcessSetup.preferencesSuiteName) ?? [:] }
        XCTAssertTrue(suite().isEmpty, "前のテストの設定が残っています。")
        let store = ArchivePreferencesStore.shared
        store.preferences.saveBehavior = .onSave
        store.preferences.zipLevel = 1
        XCTAssertEqual(suite()[ArchivePreferencesStore.Key.zipLevel] as? Int, 1)

        TestProcessSetup.removePreferences()
        XCTAssertTrue(suite().isEmpty)
        XCTAssertEqual(store.preferences, ArchivePreferences())
    }

    /// 期待値は本番の定数から作る。定数は列挙できないため、本番に autosave 名を足したときは、ここと `autosaveKeys` の両方へ足す。
    @MainActor func testAutosaveKeysCoverAllApplicationAutosaveNames() {
        XCTAssertEqual(TestProcessSetup.autosaveKeys.sorted(), [
            "NSTableView Sort Ordering v2 \(ArchiveWindowController.columnsAutosaveName)",
            "NSTableView Columns v3 \(ArchiveWindowController.columnsAutosaveName)",
            "NSTableView Supports v2 \(ArchiveWindowController.columnsAutosaveName)",
            "NSToolbar Configuration \(ArchiveWindowController.toolbarAutosaveName)",
            "NSWindow Frame \(ArchiveWindowController.frameAutosaveName)",
            "NSWindow Frame \(PreferencesWindowController.frameAutosaveName)",
            "NSWindow Frame \(ArchiveViewOptionsController.frameAutosaveName)"
        ].sorted())
    }
}
