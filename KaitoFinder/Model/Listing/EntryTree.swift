import Foundation
import GyoshukuKit
import KaitoKit

/// 表示用の名前とは別に、展開時に必要となる元のエントリを保持する。
// 構築中だけ変更し、公開後は全スレッドから読み取り専用で使う。
nonisolated final class EntryNode: NSObject, @unchecked Sendable {
    /// 一覧全体の値。数十万の node がそれぞれ空の欄を持たないよう、root だけが参照する object に分ける。
    private final class RootInfo {
        var archiveEntries: [ArchiveEntry] = []
        // archiveEntries と同じ並びで、それぞれの項目を表す node。root になる項目（"./" など）は、循環参照を避けて nil にする。
        var entryNodes: [EntryNode?] = []
        // 番号が昇順でない一覧でだけ作る、番号から最初の位置への対応。
        var entryPositions: [Int: Int]?
        var directoryNodes: [EntryNode] = []
        var pendingNodes: [UUID: EntryNode] = [:]
        var nodeCount = 0
        var visibleNodeCount = 0
        var visibleSize: UInt64?

        func position(ofEntryIndex index: Int) -> Int? {
            if let entryPositions { return entryPositions[index] }
            // 読み込んだままの一覧では番号と位置が一致する。項目を除いた一覧では、番号の昇順を使って探す。
            if archiveEntries.indices.contains(index), archiveEntries[index].index == index { return index }
            var low = 0, high = archiveEntries.count
            while low < high {
                let middle = (low + high) / 2
                if archiveEntries[middle].index < index { low = middle + 1 } else { high = middle }
            }
            return low < archiveEntries.count && archiveEntries[low].index == index ? low : nil
        }
    }

    private(set) weak var parent: EntryNode?
    private var rootInfo: RootInfo?
    var archiveEntries: [ArchiveEntry] { rootInfo?.archiveEntries ?? [] }
    var directoryNodes: [EntryNode] { rootInfo?.directoryNodes ?? [] }
    var pendingNodes: [UUID: EntryNode] { rootInfo?.pendingNodes ?? [:] }
    var nodeCount: Int { rootInfo?.nodeCount ?? 0 }
    var visibleNodeCount: Int { rootInfo?.visibleNodeCount ?? 0 }
    var visibleSize: UInt64? { rootInfo?.visibleSize }
    private(set) var editOccupancy: ArchivePathOccupancy.Overlay?
    private(set) var treeOrder = 0
    let name: String
    private(set) var path: String = ""
    let isDirectory: Bool
    private(set) var entry: ArchiveEntry?
    private(set) var children: [EntryNode] = []
    // 表示では併合する directory entry も、展開時の重複検査では失わない。
    private var directoryEntries: [ArchiveEntry] = []
    /// この node が表す項目。フォルダ以外では entry の一件だけなので、node ごとに配列を持たない。
    var representedEntries: [ArchiveEntry] { isDirectory ? directoryEntries : entry.map { [$0] } ?? [] }
    private var directories: [String: EntryNode] = [:]
    private(set) var size: UInt64?
    private(set) var compressedSize: UInt64?

    var isVirtual: Bool { isDirectory && entry == nil }
    private(set) var isHidden = false

    nonisolated static func isHiddenName(_ name: String) -> Bool {
        isHiddenComponent(ArchivePath.components(name).last ?? "")
    }

    private init(name: String, isDirectory: Bool, entry: ArchiveEntry? = nil) {
        var name = name
        name.makeContiguousUTF8()
        self.name = name
        self.isDirectory = isDirectory
        self.entry = entry
        size = entry?.uncompressedSize
        compressedSize = entry?.compressedSize
    }

    @concurrent static func build(from entries: [ArchiveEntry], format: GyoshukuKit.ArchiveFormat = .zip,
                                  indexingEdits: Bool = true) async -> EntryNode {
        tree(from: entries, format: format, indexingEdits: indexingEdits)
    }

    @concurrent static func buildRenameOccupancy(from entries: [ArchiveEntry], format: GyoshukuKit.ArchiveFormat) async
        -> ArchivePathOccupancy.Overlay? {
        ArchiveReservationDiagnostics.record(.renameIndex)
        let result = renameOccupancy(from: entries, format: format, checksCancellation: true)
        ArchiveReservationDiagnostics.record(.renameIndexBuilt)
        return result
    }

    static func renameOccupancy(from entries: [ArchiveEntry], format: GyoshukuKit.ArchiveFormat,
                                checksCancellation: Bool = false) -> ArchivePathOccupancy.Overlay? {
        var occupancy = ArchivePathOccupancy()
        for (offset, entry) in entries.enumerated() {
            if checksCancellation, offset % 256 == 0, Task.isCancelled { return nil }
            let directory = entry.kind == .directory
            guard let key = ArchiveNameIndex.cleanKey(entry, format: format) else { return nil }
            occupancy.insert(key, directory: directory)
        }
        return .init(occupancy)
    }

    static func tree(from entries: [ArchiveEntry], format: GyoshukuKit.ArchiveFormat = .zip,
                     indexingEdits: Bool = false) -> EntryNode {
        #if DEBUG
        let span = ArchiveStageDiagnostics.begin(.treeBuild)
        defer { span?.end() }
        #endif
        ArchiveReservationDiagnostics.record(.tree)
        let root = EntryNode(name: "", isDirectory: true), info = RootInfo()
        root.rootInfo = info
        info.archiveEntries = entries
        if !zip(entries, entries.dropFirst()).allSatisfy({ $0.index < $1.index }) {
            info.entryPositions = Dictionary(zip(entries.lazy.map(\.index), entries.indices), uniquingKeysWith: { first, _ in first })
        }
        var entryNodes: [EntryNode?] = []
        entryNodes.reserveCapacity(entries.count)
        var nodes: [EntryNode] = []
        nodes.reserveCapacity(entries.count + 1)
        nodes.append(root)
        for entry in entries {
            // tar の先頭の ./ だけを表示上取り除く。.. や途中の . は解決しない。
            let components = entry.pathComponents.drop(while: { $0 == "." })
            guard let leaf = components.last else {
                root.directoryEntries.append(entry)
                entryNodes.append(nil)
                continue
            }
            var parent = root
            for name in components.dropLast() {
                parent = parent.directory(named: name, nodes: &nodes)
            }
            if entry.kind == .directory {
                let directory = parent.directory(named: leaf, nodes: &nodes)
                directory.entry = entry
                directory.directoryEntries.append(entry)
                entryNodes.append(directory)
            } else {
                // 同名ファイルや、ファイルとフォルダの衝突も消さずに表示する。
                let node = EntryNode(name: leaf, isDirectory: false, entry: entry)
                node.parent = parent
                node.path = parent.path.isEmpty ? leaf : parent.path + "/" + leaf
                node.isHidden = parent.isHidden || Self.isHiddenComponent(leaf)
                parent.children.append(node)
                nodes.append(node)
                entryNodes.append(node)
            }
        }
        info.entryNodes = entryNodes
        // 子から親へ集計し、ディレクトリ自体の記録サイズは加算しない。
        for node in nodes.reversed() where node.isDirectory {
            node.size = sum(node.children.lazy.map(\.size))
            node.compressedSize = sum(node.children.lazy.map(\.compressedSize))
        }
        root.editOccupancy = indexingEdits ? renameOccupancy(from: entries, format: format) : nil
        var directoryNodes: [EntryNode] = []
        var visibleNodeCount = 0
        var visibleSize: UInt64? = 0
        for index in 1..<nodes.count {
            let node = nodes[index]
            if node.isDirectory { directoryNodes.append(node) }
            if !node.isHidden {
                visibleNodeCount += 1
                if !node.isDirectory, let total = visibleSize {
                    if let bytes = node.size {
                        let sum = total.addingReportingOverflow(bytes)
                        visibleSize = sum.overflow ? nil : sum.partialValue
                    } else {
                        visibleSize = nil
                    }
                }
            }
        }
        info.directoryNodes = directoryNodes
        info.nodeCount = nodes.count - 1
        info.visibleNodeCount = visibleNodeCount
        info.visibleSize = visibleSize
        var order = 0, pending = [root]
        while let node = pending.popLast() {
            node.treeOrder = order
            order += 1
            if let id = node.entry?.pendingID { info.pendingNodes[id] = node }
            pending.append(contentsOf: node.children.reversed())
        }
        return root
    }

    func nodes(at path: String) -> [EntryNode] {
        let parts = ArchivePath.components(path)
        guard let leaf = parts.last else { return [self] }
        return directory(components: parts.dropLast())?.children.filter { $0.name == leaf } ?? []
    }

    /// `paths` のどれかにある node。同じ名前の項目はすべて含み、同じ親の中では children の順に並ぶ。
    /// 一件ずつ nodes(at:) で探すと選択数と兄弟の数の積の時間がかかるので、親ごとに名前をまとめ、その子を一度だけ調べる。
    func nodes(atPaths paths: Set<String>) -> [EntryNode] {
        var result: [EntryNode] = [], namesByParent: [ArraySlice<String>: Set<String>] = [:]
        for path in paths {
            let parts = ArchivePath.components(path)
            if let leaf = parts.last { namesByParent[parts.dropLast(), default: []].insert(leaf) } else { result.append(self) }
        }
        for (parent, names) in namesByParent {
            guard let children = directory(components: parent)?.children else { continue }
            // 一件だけなら、すべての兄弟の名前から hash を作るより直接比べる方が軽い。
            if names.count == 1, let name = names.first {
                result += children.filter { $0.name == name }
            } else {
                result += children.filter { names.contains($0.name) }
            }
        }
        return result
    }

    /// `path` のフォルダ。同じ親の中で、フォルダの node は名前ごとに一つしかない。
    func directory(at path: String) -> EntryNode? { directory(components: ArchivePath.components(path)) }

    private func directory(components: some Sequence<String>) -> EntryNode? {
        var node = self
        for name in components {
            guard let child = node.directories[name] else { return nil }
            node = child
        }
        return node
    }

    /// 番号が `index` の項目を持つ node。root になる項目と、同じフォルダの後の項目に置き換えられた項目では nil。
    func node(forEntryIndex index: Int) -> EntryNode? {
        guard let info = rootInfo, let position = info.position(ofEntryIndex: index) else { return nil }
        let components = info.archiveEntries[position].pathComponents.drop(while: { $0 == "." })
        if let positions = info.entryPositions, positions.count < info.archiveEntries.count {
            // 同じ番号が重なる一覧では、最初の項目と同じパスの中で、並びの最初のものを選ぶ。
            return nodes(at: components.joined(separator: "/")).first { $0.entry?.index == index }
        }
        // 区切りを含む名前や空の名前の項目は、パスで引けないので番号でも引かない。
        guard let node = info.entryNodes[position], node.entry?.index == index,
              components.allSatisfy({ !$0.isEmpty && !$0.utf8.contains(47) }) else { return nil }
        return node
    }

    private func directory(named name: String, nodes: inout [EntryNode]) -> EntryNode {
        if let existing = directories[name] { return existing }
        let node = EntryNode(name: name, isDirectory: true)
        node.parent = self
        node.path = path.isEmpty ? name : path + "/" + name
        node.isHidden = isHidden || Self.isHiddenComponent(name)
        directories[name] = node
        children.append(node)
        nodes.append(node)
        return node
    }

    // AppleDouble (._*) もドットで始まる名前として含める。
    private static func isHiddenComponent(_ name: String) -> Bool { name.utf8.first == 46 || name == "__MACOSX" }

    private static func sum<Values: Sequence>(_ values: Values) -> UInt64? where Values.Element == UInt64? {
        var total: UInt64 = 0
        for value in values {
            guard let value else { return nil }
            let result = total.addingReportingOverflow(value)
            guard !result.overflow else { return nil }
            total = result.partialValue
        }
        return total
    }
}

/// 表示する子だけを選ぶ。元の node と children は削除・改名・取り出しで共有する。
nonisolated struct EntryTreeFilter: Sendable {
    struct Configuration: Sendable, Hashable {
        let query: String
        let showsHiddenFiles: Bool
    }
    let root: EntryNode
    let configuration: Configuration
    private var visible: Set<ObjectIdentifier> = []
    private let unfiltered: Bool
    private let showsHiddenFiles: Bool
    private(set) var totalCount = 0
    private(set) var totalSize: UInt64?
    private(set) var matchingCount = 0

    init(root: EntryNode, query: String, showsHiddenFiles: Bool = false) {
        self = Self(root: root, query: query, showsHiddenFiles: showsHiddenFiles, checksCancellation: false)!
    }

    #if DEBUG
    nonisolated static let computeWillStartForTesting = TaskLocal<(@Sendable () -> Void)?>(wrappedValue: nil)
    #endif

    @concurrent static func build(root: EntryNode, configuration: Configuration) async -> EntryTreeFilter? {
        #if DEBUG
        computeWillStartForTesting.get()?()
        #endif
        return Self(root: root, query: configuration.query, showsHiddenFiles: configuration.showsHiddenFiles,
                    checksCancellation: true)
    }

    func isBuilt(for root: EntryNode, configuration: Configuration) -> Bool {
        self.root === root && self.configuration == configuration
    }

    private init?(root: EntryNode, query: String, showsHiddenFiles: Bool, checksCancellation: Bool) {
        #if DEBUG
        let span = ArchiveStageDiagnostics.begin(.filterCompute)
        defer { span?.end() }
        #endif
        self.root = root
        configuration = .init(query: query, showsHiddenFiles: showsHiddenFiles)
        if checksCancellation, Task.isCancelled { return nil }
        unfiltered = query.isEmpty
        self.showsHiddenFiles = showsHiddenFiles
        totalSize = showsHiddenFiles ? root.size : root.visibleSize
        if unfiltered {
            totalCount = showsHiddenFiles ? root.nodeCount : root.visibleNodeCount
            matchingCount = totalCount
            return
        }
        #if DEBUG
        if Thread.isMainThread { ArchiveTestCounters.mainThreadFilters.get()?.increment() }
        #endif
        let matcher = EntryNameMatcher(query: query)
        var pending = [(root, false)]
        var visited: [EntryNode] = []
        var scanned = 0
        while let (node, matchedAncestor) = pending.popLast() {
            if checksCancellation, scanned % 1_024 == 0, Task.isCancelled { return nil }
            scanned += 1
            guard showsHiddenFiles || !node.isHidden else { continue }
            let matches = matchedAncestor || matcher.matches(node.name)
            if matches { visible.insert(ObjectIdentifier(node)) }
            visited.append(node)
            pending.append(contentsOf: node.children.map { ($0, matches && node.isDirectory) })
        }
        // 子から祖先へ辿り、名前に一致しない親も開けるように残す。
        for (offset, node) in visited.reversed().enumerated() {
            if checksCancellation, offset % 1_024 == 0, Task.isCancelled { return nil }
            if node.children.contains(where: contains) { visible.insert(ObjectIdentifier(node)) }
        }
        // 選択変更のたびに全項目を数え直さない。root 自身は表示上の件数に含めない。
        totalCount = visited.count - 1
        matchingCount = visible.count - (contains(root) ? 1 : 0)
    }

    func contains(_ node: EntryNode) -> Bool {
        unfiltered ? (showsHiddenFiles || !node.isHidden) : visible.contains(ObjectIdentifier(node))
    }

    func children(of node: EntryNode) -> [EntryNode] {
        // 部分木を複製して縮めると、編集時に隠れた子孫が脱落する。完全な node の参照を返す。
        node.children.filter(contains)
    }
}
