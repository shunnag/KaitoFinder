/// 一回の drag の行を、どの順番で、どの worker に、いくつの thread で始めるかを決める。書き出しは ArchivePromiseExtractionQueue が行う。
nonisolated struct ArchivePromiseSchedule {
    /// 同時には一つの行しか使えないもの。
    enum Resource: Hashable {
        case solid(ObjectIdentifier, Int)
        case progress(ObjectIdentifier)
    }
    struct Row {
        let resources: Set<Resource>
        /// この行だけを書き出すときに使う thread の数。2 以上は、並列に書き出せる大きいフォルダ。
        let threads: Int
        let order: Int
        /// 届いた順の番号。行ごとに違う。
        let sequence: Int

        func precedes(_ other: Row) -> Bool { (order, sequence) < (other.order, other.sequence) }
    }
    struct Start: Equatable {
        let sequence: Int
        let slot: Int
        let threads: Int
    }
    /// 一つの worker の状態。
    private struct Slot {
        var resources = Set<Resource>()
        var solidGroups = Set<Resource>()
        /// 書き出し中の行が使う thread の数。
        var threads = 0
        /// 最後に始めた行が、並列に書き出せる大きいフォルダかどうか。
        var writesLargeFolder = false
        var busy: Bool { threads > 0 }
    }
    /// 同じ条件が揃うのを待つ小さい行。
    private struct Lane {
        /// 待つ条件になる resource。`arrange` の時点で、worker かほかの行も使っているものだけを数える。
        let resources: Set<Resource>
        /// 後の行から並べる。空にはしない。
        var rows: [Row]
        var first: Row { rows.last! }
    }
    /// 書き出し中の行の thread の合計は、この数を超えない。
    private var slots: [Slot]
    /// 届いたが、まだ `folders` と `lanes` に分けていない行。
    private var arrived: [Row] = []
    /// 並列に書き出せる大きいフォルダ。先の行から並べる。
    private var folders: [Row] = []
    /// それ以外の行。先頭の行が後のものから並べる。
    private var lanes: [Lane] = []
#if DEBUG
    /// 始める行を選ぶために調べた行の数。列は先頭の行だけを調べる。
    private(set) var examinedRowCount = 0
#endif

    init(slots count: Int) {
        slots = (0..<count).map { _ in Slot() }
    }

    mutating func add(_ row: Row) {
        arrived.append(row)
    }

    mutating func finish(_ slot: Int) {
        slots[slot].threads = 0
    }

    /// 今始められる行を、始める順番に返す。返した行は、`finish` を呼ぶまで書き出し中として扱う。
    mutating func start() -> [Start] {
        var starts: [Start] = []
        if !arrived.isEmpty { arrange() }
        // 分け前を待っている大きいフォルダがあれば、小さい行には次の thread を渡さない。
        if startLargeFolders(&starts) {
            while availableThreads > 0, let (lane, slot) = nextSmallRow() {
                starts.append(start(removeFirst(of: lane), in: slot, threads: 1))
            }
        }
        return starts
    }

    /// 届いた行を加えて、待っている行を並べ直す。一つの行だけが使う resource は、ほかの行を待たせず、worker も選ばない。
    /// それを除いた resource が同じ小さい行は、始められる時も worker も同じなので、一つの列にして先頭の行だけを調べる。
    private mutating func arrange() {
        let rows = (arrived + folders + lanes.flatMap(\.rows)).sorted { $1.precedes($0) }
        arrived.removeAll()
#if DEBUG
        examinedRowCount += rows.count
#endif
        var seen = slots.reduce(into: occupiedResources) { $0.formUnion($1.solidGroups) }, shared = Set<Resource>()
        for row in rows { for resource in row.resources where !seen.insert(resource).inserted { shared.insert(resource) } }
        folders = rows.reversed().filter { $0.threads > 1 }
        lanes = Dictionary(grouping: rows.filter { $0.threads == 1 }) { $0.resources.intersection(shared) }
            .map { Lane(resources: $0.key, rows: $0.value) }
            .sorted { $1.first.precedes($0.first) }
    }

    /// 列の先頭の行を取り出し、次の行の順番に合わせて列を並べ直す。
    private mutating func removeFirst(of index: Int) -> Row {
        let row = lanes[index].rows.removeLast()
        guard !lanes[index].rows.isEmpty else {
            lanes.remove(at: index)
            return row
        }
        var index = index
        while index > 0, lanes[index - 1].first.precedes(lanes[index].first) {
            lanes.swapAt(index - 1, index)
            index -= 1
        }
        return row
    }

    private var availableThreads: Int { slots.count - slots.reduce(0) { $0 + $1.threads } }

    private var occupiedResources: Set<Resource> {
        slots.filter(\.busy).reduce(into: []) { $0.formUnion($1.resources) }
    }

    /// 今すぐ書ける大きいフォルダを、書庫の順番によらず小さい行より先に始める。行の thread の数は、始めた後には増やせない。
    /// 小さい行を先に始めると、大きいフォルダは残りのわずかな thread で最後まで書くことになる。
    /// 小さい行の thread が戻れば分け前に届くときは、始めずに false を返す。
    private mutating func startLargeFolders(_ starts: inout [Start]) -> Bool {
        guard availableThreads > 0, !folders.isEmpty else { return true }
#if DEBUG
        examinedRowCount += folders.count
#endif
        let occupied = occupiedResources
        let startable = folders.indices.filter { canStart(largeFolder: $0, occupied: occupied) }
        guard !startable.isEmpty else { return true }
        // 書き出し中の大きいフォルダは待たない。それ以外の thread から、小さい行に一つずつ、多くても半分までを残して等分する。
        let shared = slots.count - slots.reduce(0) { $0 + ($1.writesLargeFolder ? $1.threads : 0) }
        var share = shared - smallRowCount(beside: startable, limit: shared / 2), started = 0
        for (position, folder) in startable.enumerated() {
            let next = folder - started
            let threads = min(folders[next].threads, max(1, share / (startable.count - position)))
            // 前のフォルダが同じ worker を使い始めたときは、その行が終わってから始める。小さい行は待たせない。
            guard let slot = freeSlot(for: folders[next].resources) else { continue }
            guard threads <= availableThreads else { return false }
            starts.append(start(folders.remove(at: next), in: slot, threads: threads))
            share -= threads
            started += 1
        }
        return true
    }

    /// 同じ solid group を先に使う行を追い越さずに、大きいフォルダ `index` を始められるか。
    private func canStart(largeFolder index: Int, occupied: Set<Resource>) -> Bool {
        let folder = folders[index]
        return folder.resources.isDisjoint(with: occupied) && freeSlot(for: folder.resources) != nil
            && folders[..<index].allSatisfy { $0.resources.isDisjoint(with: folder.resources) }
            && lanes.allSatisfy { folder.precedes($0.first) || $0.resources.isDisjoint(with: folder.resources) }
    }

    /// `startable` のフォルダと同時に書ける小さい行の数。書き出し中の行も数える。同じ solid group の行は、まとめて一つに数える。
    private func smallRowCount(beside startable: [Int], limit: Int) -> Int {
        var count = slots.count(where: { $0.busy && !$0.writesLargeFolder })
        var resources = startable.reduce(into: occupiedResources) { $0.formUnion(folders[$1].resources) }
        for lane in lanes.reversed() {
            guard count < limit else { break }
            guard lane.resources.isDisjoint(with: resources) else { continue }
            resources.formUnion(lane.resources)
            count += lane.resources.isEmpty ? lane.rows.count : 1
        }
        return min(count, limit)
    }

    private mutating func nextSmallRow() -> (lane: Int, slot: Int)? {
        let occupied = occupiedResources
        for lane in lanes.indices.reversed() {
#if DEBUG
            examinedRowCount += 1
#endif
            guard lanes[lane].resources.isDisjoint(with: occupied) else { continue }
            if let slot = freeSlot(for: lanes[lane].resources) { return (lane, slot) }
        }
        return nil
    }

    /// 遅れて届く同じ group も元の reader へ戻し、新しい group は空き worker へ分散する。
    private func freeSlot(for resources: Set<Resource>) -> Int? {
        let matching = slots.indices.filter { !slots[$0].solidGroups.isDisjoint(with: resources) }
        let candidates = matching.isEmpty ? slots.indices.sorted {
            slots[$0].solidGroups.count < slots[$1].solidGroups.count
        } : matching
        return candidates.first { !slots[$0].busy }
    }

    private mutating func start(_ row: Row, in slot: Int, threads: Int) -> Start {
        slots[slot].threads = threads
        slots[slot].writesLargeFolder = row.threads > 1
        slots[slot].resources = row.resources
        slots[slot].solidGroups.formUnion(row.resources.filter {
            if case .solid = $0 { return true }
            return false
        })
        return Start(sequence: row.sequence, slot: slot, threads: threads)
    }
}
