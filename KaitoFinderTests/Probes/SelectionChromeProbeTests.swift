import AppKit
import KaitoKit
import XCTest
@testable import KaitoFinder

/// 選択の変更・メニューとツールバーの検証・フォルダの移動・並べ替えに主スレッドが使う時間を測る。
/// KAITOFINDER_PERFORMANCE_PROBES=1 に加えて項目数を渡したときだけ動く。
/// - KAITOFINDER_PROBE_CHROME_ROWS: 一階層に並ぶ項目をすべて選んだときの、選択の通知と検証
/// - KAITOFINDER_PROBE_CHROME_ENTRIES: 項目の半分がフォルダで深さ 4 の書庫での、フォルダの移動と並べ替え
/// - KAITOFINDER_PROBE_CHROME_REPEATS: 通知と検証を続けて呼ぶ回数（既定 100）
/// - KAITOFINDER_PROBE_ITERATIONS: 繰り返す回数（既定 5）。先頭に暖機の 1 回（iteration 0）を足す
///
/// 出力は PROBE-CHROME の行（版、測定、操作、回、項目数、呼び出し回数、ミリ秒、書庫のアイコンの照会数）。
/// 変更前の commit と同じ file で比べるため、上の三つは TestEnvironment の enum ではなく文字列で読む。
nonisolated final class SelectionChromeProbeTests: XCTestCase {
    private struct Configuration {
        let count: Int
        let repeats: Int
        let iterations: Int

        init(_ key: String) throws {
            let environment = ProcessInfo.processInfo.environment
            guard TestEnvironment.isEnabled(.performanceProbes), let text = environment[key] else {
                throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 and \(key) to run this probe")
            }
            let repeats = environment["KAITOFINDER_PROBE_CHROME_REPEATS"] ?? "100", iterations = environment["KAITOFINDER_PROBE_ITERATIONS"] ?? "5"
            guard let count = Int(text), count > 1, let repeated = Int(repeats), repeated > 0, let iterated = Int(iterations), iterated > 0 else {
                throw NSError(domain: "SelectionChromeProbeTests", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "\(key)=\(text) repeats=\(repeats) iterations=\(iterations)"])
            }
            self.count = count
            self.repeats = repeated
            self.iterations = iterated
            ArchiveProbeTrace.line("PROBE-CHROME-HEADER\tversion\tmeasurement\toperation\titeration\tentries\tcalls\tduration_ms\ticon_lookups")
        }
    }

    @MainActor private struct Recorder {
        let measurement: String
        let entries: Int
        let controller: ArchiveWindowController

        private var iconLookups: Int {
            #if DEBUG
            controller.archiveIconLookupsForTesting
            #else
            0
            #endif
        }

        func measure(_ operation: String, iteration: Int, calls: Int = 1, _ body: () throws -> Void) rethrows {
            let lookups = iconLookups, start = ContinuousClock.now
            for _ in 0..<calls { try body() }
            let duration = start.duration(to: .now).components
            let ms = Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15
            ArchiveProbeTrace.line(["PROBE-CHROME", "1", measurement, operation, String(iteration), String(entries), String(calls),
                                    String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), ms),
                                    String(iconLookups - lookups)].joined(separator: "\t"))
        }
    }

    /// 実在する書庫の session に合成した一覧を重ねる。選択とフォルダの表示だけを測り、項目の内容は読まない。
    @MainActor private func interface(_ root: EntryNode) throws -> (DeferredSaveFixture, ArchiveWindowController) {
        let fixture = try DeferredSaveFixture(behavior: .immediate)
        fixture.store.preferences.folderOpening = .enter
        let controller = ArchiveWindowController(preferencesStore: fixture.store)
        fixture.document.addWindowController(controller)
        closeDocumentAfterTest(fixture.document, controller: controller, retaining: fixture)
        controller.outlineView.autosaveTableColumns = false
        controller.outlineView.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        controller.display(root, session: try XCTUnwrap(fixture.document.session))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        return (fixture, controller)
    }

    @MainActor func testSelectionAndValidationWhenEnabled() throws {
        let configuration = try Configuration("KAITOFINDER_PROBE_CHROME_ROWS"), repeats = configuration.repeats
        let root = EntryNode.tree(from: (0..<configuration.count).map {
            archiveColumnEntry(String(format: "file%07d.txt", $0), index: $0, method: "stored")
        })
        let (_, controller) = try interface(root), view = controller.outlineView
        let quickLook = try XCTUnwrap(controller.window?.toolbar?.items.first { $0.itemIdentifier.rawValue == "quickLook" })
        let open = NSMenuItem(title: "", action: #selector(ArchiveWindowController.openEntry(_:)), keyEquivalent: "")
        let changed = Notification(name: NSOutlineView.selectionDidChangeNotification, object: view)
        for iteration in 0...configuration.iterations {
            for (measurement, rows) in [("all_rows", IndexSet(0..<configuration.count)), ("one_row", IndexSet(integer: configuration.count / 2))] {
                let recorder = Recorder(measurement: measurement, entries: configuration.count, controller: controller)
                view.deselectAll(nil)
                recorder.measure("select", iteration: iteration) { view.selectRowIndexes(rows, byExtendingSelection: false) }
                recorder.measure("selection_did_change", iteration: iteration, calls: repeats) { controller.outlineViewSelectionDidChange(changed) }
                recorder.measure("validate_quick_look", iteration: iteration, calls: repeats) {
                    XCTAssertTrue(controller.validateToolbarItem(quickLook))
                }
                recorder.measure("validate_open", iteration: iteration, calls: repeats) { XCTAssertTrue(controller.validateMenuItem(open)) }
                XCTAssertEqual(view.numberOfSelectedRows, rows.count)
            }
        }
    }

    /// 項目の半分をフォルダ、残りをその直下のファイルにする。どの階層も同じ数に枝分かれさせ、深さ 4 までで打ち切る。
    private static func directoryHeavyEntries(_ count: Int) -> [ArchiveEntry] {
        let folders = count / 2
        var fanout = 2
        while (1...4).reduce(0, { total, depth in total + (0..<depth).reduce(1) { value, _ in value * fanout } }) < folders { fanout += 1 }
        var paths: [String] = [], level = [""]
        for _ in 0..<4 {
            var next: [String] = []
            for parent in level {
                for index in 0..<fanout where paths.count + next.count < folders { next.append(parent + String(format: "d%03d/", index)) }
            }
            paths += next
            level = next
        }
        return paths.enumerated().map { archiveColumnEntry($1, index: $0 * 2, kind: .directory, size: 0, method: "stored") }
            + paths.enumerated().map { archiveColumnEntry($1 + "file.txt", index: $0 * 2 + 1, method: "stored") }
    }

    @MainActor func testNavigationAndSortingWhenEnabled() throws {
        let configuration = try Configuration("KAITOFINDER_PROBE_CHROME_ENTRIES")
        let root = EntryNode.tree(from: Self.directoryHeavyEntries(configuration.count))
        XCTAssertEqual(root.nodeCount, configuration.count / 2 * 2)
        XCTAssertEqual(root.directoryNodes.count, configuration.count / 2)
        let (_, controller) = try interface(root), view = controller.outlineView
        let recorder = Recorder(measurement: "folders", entries: root.nodeCount, controller: controller)
        let top = try XCTUnwrap(root.children.first)
        let deep = try XCTUnwrap(top.children.first(where: \.isDirectory)?.children.first(where: \.isDirectory))
        XCTAssertEqual(ArchivePath.components(deep.path).count, 3)
        for iteration in 0...configuration.iterations {
            view.expandItem(top)
            for (name, folder) in [("top", top), ("deep", deep)] {
                recorder.measure("enter_\(name)", iteration: iteration) { controller.navigate(to: folder, history: .push) }
                XCTAssertEqual(controller.currentFolderPath, folder.path)
                recorder.measure("back_\(name)", iteration: iteration) { controller.goBack(nil) }
                XCTAssertEqual(controller.currentFolderPath, "")
                controller.navigate(to: folder, history: .push)
                recorder.measure("sort_\(name)", iteration: iteration) {
                    view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
                }
                view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
                recorder.measure("enclosing_\(name)", iteration: iteration) { controller.goToEnclosingFolder(nil) }
                XCTAssertEqual(controller.selectedNodes.map(\.path), [folder.path])
                controller.navigate(to: root, history: .push)
            }
            recorder.measure("sort_root", iteration: iteration) {
                view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: false)]
            }
            view.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        }
    }
}
