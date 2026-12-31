import Darwin
import Foundation
import KaitoKit
import ObjectiveC
import XCTest
@testable import KaitoFinder

/// 一つのフォルダに多数の項目が並ぶ一覧の、選択の復元・tree の構築・名前順の並べ替え・memory を測る。
/// KAITOFINDER_PERFORMANCE_PROBES=1 に加えて KAITOFINDER_PROBE_TREE_ENTRIES を渡したときだけ動く。
/// - KAITOFINDER_PROBE_TREE_ENTRIES: 項目数。カンマで区切って並べる（例: 20000,100000,500000）
/// - KAITOFINDER_PROBE_ITERATIONS: 繰り返す回数（既定 5）。先頭に暖機の 1 回（iteration 0）を足す。0 なら暖機の 1 回だけ
///
/// 出力は PROBE-TREE の行（版、操作、段階、名前の種類、項目数、選択数、回、値）。時間はミリ秒、memory は byte。
/// 変更前の tree へ単独で複写して比べるため、どちらの tree にもある API だけを使い、環境変数は TestEnvironment の enum ではなく文字列で読む。
/// 選択の復元は、変更前には項目数の二乗の時間がかかる。変更前の 500,000 件では測らない。
nonisolated final class TreeLookupProbeTests: XCTestCase {
    private enum Names: String, CaseIterable {
        case ascii, ja

        var folder: String { self == .ascii ? "folder" : "資料" }

        func file(_ number: Int) -> String {
            let digits = String(format: "%07d", locale: Locale(identifier: "en_US_POSIX"), number)
            return self == .ascii ? "item-\(digits).txt" : "文書-\(digits)の記録.txt"
        }

        /// 書庫の並びが名前の順にならないよう、番号を並べ替えて名付ける。
        func entries(_ count: Int) -> [ArchiveEntry] {
            (0..<count).map { archiveColumnEntry(folder + "/" + file($0 * 7_368_787 % count), index: $0, size: 1) }
        }
    }

    private struct Row {
        let operation: String, names: Names, entries: Int
        var selected = 0

        func print(_ stage: String, iteration: Int, _ value: String) {
            ArchiveProbeTrace.line(["PROBE-TREE", "1", operation, stage, names.rawValue, String(entries), String(selected),
                                    String(iteration), value].joined(separator: "\t"))
        }

        func print(_ stage: String, iteration: Int, _ duration: Duration) {
            let ms = Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
            print(stage, iteration: iteration, String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), ms))
        }
    }

    private static func configuration() throws -> (counts: [Int], iterations: Int) {
        let environment = ProcessInfo.processInfo.environment, key = "KAITOFINDER_PROBE_TREE_ENTRIES"
        guard TestEnvironment.isEnabled(.performanceProbes), let text = environment[key] else {
            throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 and \(key) to run this probe")
        }
        let counts = text.split(separator: ",").map { Int($0) ?? 0 }, iterations = environment["KAITOFINDER_PROBE_ITERATIONS"] ?? "5"
        guard !counts.isEmpty, counts.allSatisfy({ $0 > 0 }), let repeats = Int(iterations), repeats >= 0 else {
            throw NSError(domain: "TreeLookupProbeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(key)=\(text) iterations=\(iterations)"])
        }
        ArchiveProbeTrace.line("PROBE-TREE-HEADER\tversion\toperation\tstage\tnames\tentries\tselected\titeration\tvalue")
        return (counts, repeats)
    }

    /// 選んでから並べ替え・検索・再表示を行うときと同じ形の状態（ArchiveWindowController.captureViewState）を作り、同じ tree の上で復元する。
    @MainActor func testSelectionRestoreWhenEnabled() throws {
        let (counts, iterations) = try Self.configuration()
        for names in Names.allCases {
            for count in counts {
                let root = EntryNode.tree(from: names.entries(count)), files = root.children[0].children
                XCTAssertEqual(files.count, count)
                // 一件と少数の選択は、全選択を速くした代わりに遅くなっていないことを見る。
                for selected in [1, 10, count] where selected <= count {
                    let nodes = stride(from: 0, to: count, by: count / selected).prefix(selected).map { files[$0] }
                    let row = Row(operation: "selection_restore", names: names, entries: count, selected: selected)
                    for iteration in 0...iterations {
                        var start = ContinuousClock.now
                        let state = ArchiveViewState(selectedPaths: Set(nodes.map(\.path)), expandedPaths: [names.folder], topPath: nodes[0].path,
                            selectedEntryIndices: Set(nodes.compactMap { $0.entry?.pendingID == nil ? $0.entry?.index : nil }),
                            selectedPendingIDs: Set(nodes.compactMap { $0.entry?.pendingID }), generation: 1)
                        row.print("capture", iteration: iteration, start.duration(to: .now))
                        start = .now
                        let resolved = state.resolve(in: root, currentGeneration: 1)
                        row.print("resolve", iteration: iteration, start.duration(to: .now))
                        XCTAssertTrue(resolved.selected.elementsEqual(nodes, by: ===))
                        XCTAssertEqual(resolved.expanded.count, 1)
                        XCTAssertTrue(resolved.top === nodes[0])
                    }
                }
            }
        }
    }

    func testTreeBuildWhenEnabled() throws {
        let (counts, iterations) = try Self.configuration()
        for names in Names.allCases {
            for count in counts {
                let entries = names.entries(count), row = Row(operation: "tree_build", names: names, entries: count)
                for iteration in 0...iterations {
                    var start = ContinuousClock.now
                    var root: EntryNode? = EntryNode.tree(from: entries)
                    row.print("build", iteration: iteration, start.duration(to: .now))
                    XCTAssertEqual(root?.nodeCount, count + 1)
                    start = .now
                    root = nil
                    row.print("release", iteration: iteration, start.duration(to: .now))
                }
            }
        }
    }

    /// tree だけが増やす memory。一覧（[ArchiveEntry]）は先に作っておき、差に含めない。
    func testTreeMemoryWhenEnabled() throws {
        let (counts, iterations) = try Self.configuration()
        for names in Names.allCases {
            for count in counts {
                let entries = names.entries(count), row = Row(operation: "tree_memory", names: names, entries: count)
                row.print("node_instance", iteration: 0, String(class_getInstanceSize(EntryNode.self)))
                for iteration in 0...iterations {
                    let before = try Self.memory()
                    let root = EntryNode.tree(from: entries)
                    let after = try Self.memory()
                    row.print("heap_in_use", iteration: iteration, String(after.heap - before.heap))
                    row.print("heap_blocks", iteration: iteration, String(after.blocks - before.blocks))
                    row.print("footprint", iteration: iteration, String(after.footprint - before.footprint))
                    XCTAssertEqual(root.nodeCount, count + 1)
                }
                withExtendedLifetime(entries) {}
            }
        }
    }

    private static func memory() throws -> (heap: Int, blocks: Int, footprint: Int) {
        var statistics = malloc_statistics_t()
        malloc_zone_statistics(nil, &statistics)
        var info = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size) }
        }
        guard result == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
        return (Int(statistics.size_in_use), Int(statistics.blocks_in_use), Int(info.phys_footprint))
    }

    /// ArchiveEntrySort は変えていない。大きいフォルダの並べ替えを速くするかどうかを決めるための値。
    @MainActor func testNameSortWhenEnabled() throws {
        let (counts, iterations) = try Self.configuration()
        let resolver = ArchiveKindResolver()
        for names in Names.allCases {
            for count in counts {
                let root = EntryNode.tree(from: names.entries(count)), files = root.children[0].children
                let row = Row(operation: "name_sort", names: names, entries: count)
                for iteration in 0...iterations {
                    for (stage, ascending) in [("ascending", true), ("descending", false)] {
                        let start = ContinuousClock.now
                        let sorted = ArchiveEntrySort.sorted(files, descriptors: [NSSortDescriptor(key: "name", ascending: ascending)],
                                                             foldersOnTop: true, kindResolver: resolver)
                        row.print(stage, iteration: iteration, start.duration(to: .now))
                        XCTAssertEqual(sorted.first?.name, names.file(ascending ? 0 : count - 1))
                    }
                }
            }
        }
    }
}
