import Foundation
import KaitoKit
import XCTest
@testable import KaitoFinder

/// 選択と展開の復元（ArchiveViewState.resolve）と番号からの検索（EntryNode.node(forEntryIndex:)）を、乱数で作った tree の上で、
/// 一件ごとに兄弟を先頭から調べていた実装の写し（Reference）と比べる。node は同じ instance が同じ順に並ぶことまで確かめる。
nonisolated final class ArchiveViewStateResolveTests: XCTestCase {
    private enum Reference {
        static func nodes(at path: String, in root: EntryNode) -> [EntryNode] {
            let parts = ArchivePath.components(path)
            guard let leaf = parts.last else { return [root] }
            var parent = root
            for part in parts.dropLast() {
                // フォルダの node は、同じ親の中で名前ごとに一つしかない。
                guard let child = parent.children.first(where: { $0.isDirectory && $0.name == part }) else { return [] }
                parent = child
            }
            return parent.children.filter { $0.name == leaf }
        }

        static func node(forEntryIndex index: Int, in root: EntryNode) -> EntryNode? {
            guard let entry = root.archiveEntries.first(where: { $0.index == index }) else { return nil }
            let path = entry.pathComponents.drop(while: { $0 == "." }).joined(separator: "/")
            return nodes(at: path, in: root).first { $0.entry?.index == index }
        }

        static func resolve(_ state: ArchiveViewState, in root: EntryNode, currentGeneration: UInt64?)
            -> (selected: [EntryNode], expanded: [EntryNode], collapsed: [EntryNode], top: EntryNode?) {
            let current = currentGeneration != nil && state.generation == currentGeneration
            let indices = current ? state.selectedEntryIndices : nil, pendingIDs = current ? state.selectedPendingIDs : nil
            var candidates = state.selectedPaths.flatMap { nodes(at: $0, in: root) }
            if let indices { candidates += indices.compactMap { node(forEntryIndex: $0, in: root) } }
            if let pendingIDs { candidates += pendingIDs.compactMap { root.pendingNodes[$0] } }
            var seen: Set<ObjectIdentifier> = []
            let selected = candidates.filter { node in
                guard seen.insert(ObjectIdentifier(node)).inserted else { return false }
                if let id = node.entry?.pendingID, let pendingIDs { return pendingIDs.contains(id) }
                if let entry = node.entry, entry.pendingID == nil, let indices { return indices.contains(entry.index) }
                return state.selectedPaths.contains(node.path)
            }.sorted { $0.treeOrder < $1.treeOrder }
            func folders(_ paths: Set<String>) -> [EntryNode] {
                paths.flatMap { nodes(at: $0, in: root).filter(\.isDirectory) }.sorted { $0.treeOrder < $1.treeOrder }
            }
            return (selected, folders(state.expandedPaths), folders(state.collapsedPaths),
                    state.topPath.flatMap { nodes(at: $0, in: root).last })
        }
    }

    private struct Random {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(max(1, bound)))
        }
        mutating func pick<Element>(_ values: [Element]) -> Element { values[next(values.count)] }
        mutating func subset<Element>(_ values: [Element], oneIn divisor: Int) -> [Element] { values.filter { _ in next(divisor) == 0 } }
    }

    private enum Numbering: CaseIterable { case contiguous, gaps, shuffled, repeated }

    /// 同じ名前とみなす綴り（NFC と NFD）と、パスとして特別な名前を混ぜる。
    private static let names = ["a", "b", "c.txt", ".", "..", ".hidden", "caf\u{E9}", "cafe\u{301}", "が", "か\u{3099}", "\u{301}x", "日本語"]

    private func entries(_ random: inout Random, _ numbering: Numbering) -> [ArchiveEntry] {
        let count = random.next(40)
        var indices = Array(0..<count)
        switch numbering {
        case .contiguous: break
        case .gaps:
            var next = random.next(3)
            for offset in indices.indices { indices[offset] = next; next += 1 + random.next(3) }
        case .shuffled:
            for offset in indices.indices.reversed() { indices.swapAt(offset, random.next(offset + 1)) }
        case .repeated:
            for offset in indices.indices { indices[offset] = random.next(count / 2 + 1) }
        }
        return indices.map { index in
            var components = (0..<(1 + random.next(3))).map { _ in random.pick(Self.names) }
            if random.next(8) == 0 { components.insert(".", at: 0) }
            // 区切りを含む名前や空の名前は、表示されてもパスからは引けない。
            if random.next(12) == 0 { components[random.next(components.count)] = random.pick(["", "a/b", "/", "a/"]) }
            if random.next(30) == 0 { components = random.pick([[], ["."], ["", ""]]) }
            let pending = random.next(4) == 0 ? ["kaitofinder.pending": UUID(uuid: uuid(&random)).uuidString] : [:]
            return archiveColumnEntry(components.joined(separator: "/"), index: index,
                kind: random.pick([.file, .file, .directory, .symlink]), pathComponents: components, formatSpecific: pending)
        }
    }

    private func uuid(_ random: inout Random) -> uuid_t {
        func byte() -> UInt8 { UInt8(random.next(256)) }
        return (byte(), byte(), byte(), byte(), byte(), byte(), byte(), byte(),
                byte(), byte(), byte(), byte(), byte(), byte(), byte(), byte())
    }

    private func allNodes(in root: EntryNode) -> [EntryNode] {
        var result: [EntryNode] = [], pending = [root]
        while let node = pending.popLast() {
            result.append(node)
            pending.append(contentsOf: node.children.reversed())
        }
        return result
    }

    private func paths(_ random: inout Random, from known: [String], oneIn divisor: Int) -> [String] {
        var paths = random.subset(known, oneIn: divisor)
        for _ in 0..<random.next(4) {
            let path = random.pick(known)
            paths.append(random.pick(["", "/", "missing", path + "/", "/" + path, path + "/missing", "./" + path,
                                      path.replacingOccurrences(of: "/", with: "//"),
                                      path.decomposedStringWithCanonicalMapping, path.precomposedStringWithCanonicalMapping]))
        }
        return paths
    }

    private func identifiers(_ nodes: [EntryNode]) -> [ObjectIdentifier] { nodes.map(ObjectIdentifier.init) }

    @MainActor func testRandomizedTreesResolveTheSameNodesInTheSameOrder() {
        var random = Random(state: 2026_12_22), selections = 0, duplicates = 0, merged = 0, pending = 0
        for round in 0..<300 {
            for numbering in Numbering.allCases {
                let entries = entries(&random, numbering), root = EntryNode.tree(from: entries), nodes = allNodes(in: root)
                let known = nodes.map(\.path), indices = entries.map(\.index), pendingIDs = entries.compactMap(\.pendingID)
                merged += nodes.count { $0.isDirectory && $0.representedEntries.count > 1 }
                duplicates += known.count - Set(known).count
                pending += pendingIDs.count
                for divisor in [1, 2, 6, 40] {
                    var state = ArchiveViewState(selectedPaths: Set(paths(&random, from: known, oneIn: divisor)),
                        expandedPaths: Set(paths(&random, from: known, oneIn: divisor)),
                        topPath: random.pick([nil] + paths(&random, from: known, oneIn: 2)))
                    state.collapsedPaths = Set(paths(&random, from: known, oneIn: divisor))
                    if random.next(4) != 0 { state.selectedEntryIndices = Set(random.subset(indices, oneIn: divisor) + [-1, random.next(100)]) }
                    if random.next(4) != 0 { state.selectedPendingIDs = Set(random.subset(pendingIDs, oneIn: divisor) + [UUID(uuid: uuid(&random))]) }
                    state.generation = random.pick([nil, 1, 2])
                    let generation: UInt64? = random.pick([nil, 1, 1])
                    let expected = Reference.resolve(state, in: root, currentGeneration: generation)
                    let actual = state.resolve(in: root, currentGeneration: generation)
                    let message = "\(round) \(numbering) \(divisor)"
                    XCTAssertEqual(identifiers(actual.selected), identifiers(expected.selected), message)
                    XCTAssertEqual(identifiers(actual.expanded), identifiers(expected.expanded), message)
                    XCTAssertEqual(identifiers(actual.collapsed), identifiers(expected.collapsed), message)
                    XCTAssertTrue(actual.top === expected.top, message)
                    selections += expected.selected.count
                }
            }
        }
        // 比べる対象が十分に現れる乱数列であることも確かめる。
        XCTAssertGreaterThan(selections, 10_000)
        XCTAssertGreaterThan(duplicates, 1_000)
        XCTAssertGreaterThan(merged, 300)
        XCTAssertGreaterThan(pending, 5_000)
    }

    func testRandomizedEntryIndicesFindTheSameNodes() {
        var random = Random(state: 20_261_222), found = 0, missed = 0
        for round in 0..<600 {
            for numbering in Numbering.allCases {
                let entries = entries(&random, numbering), root = EntryNode.tree(from: entries)
                for index in -2...((entries.map(\.index).max() ?? 0) + 2) {
                    let expected = Reference.node(forEntryIndex: index, in: root), actual = root.node(forEntryIndex: index)
                    XCTAssertTrue(actual === expected, "\(round) \(numbering) \(index)")
                    if expected != nil { found += 1 } else if entries.contains(where: { $0.index == index }) { missed += 1 }
                }
                for child in root.children { XCTAssertNil(child.node(forEntryIndex: entries[0].index)) }
            }
        }
        XCTAssertGreaterThan(found, 10_000)
        XCTAssertGreaterThan(missed, 1_000)
    }

    @MainActor func testSelectingEveryItemInAFlatFolderRestoresTheListOrder() {
        // 同じ名前の項目が三つずつ並ぶ。
        let entries = (0..<900).map { archiveColumnEntry("folder/資料\($0 * 7 % 300).txt", index: $0) }
        let root = EntryNode.tree(from: entries), files = root.children[0].children
        var state = ArchiveViewState(selectedPaths: Set(files.map(\.path)), expandedPaths: ["folder"], topPath: files[450].path)
        XCTAssertEqual(identifiers(state.resolve(in: root).selected), identifiers(files))
        state.selectedEntryIndices = Set(stride(from: 0, to: 900, by: 2))
        state.generation = 3
        let resolved = state.resolve(in: root, currentGeneration: 3)
        XCTAssertEqual(resolved.selected.compactMap { $0.entry?.index }, Array(stride(from: 0, to: 900, by: 2)))
        XCTAssertEqual(identifiers(resolved.expanded), identifiers(root.children))
        XCTAssertTrue(resolved.top === files.last { $0.path == files[450].path })
    }

    func testPathHelpersMatchTheInlineExpressionsByteForByte() {
        let names = ["a", "file.txt", "", "caf\u{E9}", "cafe\u{301}", "か\u{3099}", "\u{301}x", "日本語.txt", "\u{212B}"]
        let parents = ["", "a", "a/b", "caf\u{E9}/x", "cafe\u{301}/か\u{3099}", "資料/2026/12"]
        for parent in parents {
            for name in names {
                let inline = (parent.isEmpty ? name : parent + "/" + name).precomposedStringWithCanonicalMapping
                XCTAssertEqual(Array(ArchivePath.joined(parent, name).utf8), Array(inline.utf8), "\(parent) \(name)")
            }
        }
        for path in parents + parents.map({ $0 + "/leaf/" }) + ["/a//b/c", "/"] {
            let parts = ArchivePath.components(path).dropLast()
            XCTAssertEqual(Array(ArchivePath.parent(of: path).utf8), Array(parts.joined(separator: "/").utf8), path)
            let ancestors = (1..<(parts.count + 1)).map { parts.prefix($0).joined(separator: "/") }
            XCTAssertEqual(ArchivePath.ancestorPaths(of: path).map { Array($0.utf8) }, ancestors.map { Array($0.utf8) }, path)
        }
        XCTAssertEqual(ArchivePath.ancestorPaths(of: "a/b/c.txt"), ["a", "a/b"])
        XCTAssertEqual(ArchivePath.ancestorPaths(of: "a"), [])
        XCTAssertEqual(ArchivePath.parent(of: "a"), "")
    }

    func testExpandingAncestorsKeepsTheSelectionAndAddsOnlyFoldersAboveThePath() {
        var state = ArchiveViewState(selectedPaths: ["x"], expandedPaths: ["x"], topPath: "x")
        state.selectedEntryIndices = [4]
        state.generation = 2
        state.collapsedPaths = ["y"]
        let expanded = state.expandingAncestors(of: "a/b/c.txt")
        XCTAssertEqual(expanded.expandedPaths, ["x", "a", "a/b"])
        XCTAssertEqual(expanded.selectedPaths, ["x"])
        XCTAssertEqual(expanded.selectedEntryIndices, [4])
        XCTAssertEqual(expanded.collapsedPaths, ["y"])
        XCTAssertEqual(expanded.topPath, "x")
        XCTAssertEqual(expanded.generation, 2)
        XCTAssertEqual(state.expandingAncestors(of: "top.txt").expandedPaths, ["x"])
    }

    func testRepresentedEntriesAndTreeTotalsPerKindOfNode() throws {
        let entries = [archiveColumnEntry("./", index: 0, kind: .directory), archiveColumnEntry("dir/", index: 1, kind: .directory),
                       archiveColumnEntry("dir/", index: 2, kind: .directory), archiveColumnEntry("dir/file", index: 3, size: 7),
                       archiveColumnEntry("virtual/.hidden", index: 4, size: 5), archiveColumnEntry("link", index: 5, kind: .symlink, size: 1)]
        let root = EntryNode.tree(from: entries)
        XCTAssertEqual(root.archiveEntries, entries)
        XCTAssertEqual(root.directoryNodes.map(\.path), ["dir", "virtual"])
        XCTAssertEqual([root.nodeCount, root.visibleNodeCount], [5, 4])
        XCTAssertEqual(root.size, 13)
        XCTAssertEqual(root.visibleSize, 8)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: allNodes(in: root).map { ($0.path, $0.representedEntries.map(\.index)) }),
                       ["": [0], "dir": [1, 2], "dir/file": [3], "virtual": [], "virtual/.hidden": [4], "link": [5]])
        XCTAssertEqual(try XCTUnwrap(root.nodes(at: "dir/file").first).representedEntries, [entries[3]])
        // 一覧全体の値は root だけが持つ。
        for node in allNodes(in: root).dropFirst() {
            XCTAssertTrue(node.archiveEntries.isEmpty && node.directoryNodes.isEmpty && node.pendingNodes.isEmpty, node.path)
            XCTAssertEqual([node.nodeCount, node.visibleNodeCount], [0, 0], node.path)
            XCTAssertNil(node.visibleSize, node.path)
        }
    }

    func testTreeIsReleasedWithItsRoot() {
        let id = UUID()
        let entries = [archiveColumnEntry("./", index: 0, kind: .directory), archiveColumnEntry("dir/", index: 1, kind: .directory),
                       archiveColumnEntry("dir/file", index: 2, formatSpecific: ["kaitofinder.pending": id.uuidString])]
        var root: EntryNode? = EntryNode.tree(from: entries)
        weak let releasedRoot = root
        weak let releasedFile = root?.pendingNodes[id]
        XCTAssertNotNil(releasedFile)
        root = nil
        XCTAssertNil(releasedRoot)
        XCTAssertNil(releasedFile)
    }
}
