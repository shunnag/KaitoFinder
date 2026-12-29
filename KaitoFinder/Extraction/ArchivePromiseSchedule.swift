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
    /// 書き出し中の行の thread の合計は、この数を超えない。
    private var slots: [Slot]
    private var pending: [Row] = []

    init(slots count: Int) {
        slots = (0..<count).map { _ in Slot() }
    }

    mutating func add(_ row: Row) {
        pending.append(row)
    }

    mutating func finish(_ slot: Int) {
        slots[slot].threads = 0
    }

    /// 今始められる行を、始める順番に返す。返した行は、`finish` を呼ぶまで書き出し中として扱う。
    mutating func start() -> [Start] {
        var starts: [Start] = []
        pending.sort { $0.order == $1.order ? $0.sequence < $1.sequence : $0.order < $1.order }
        // 分け前を待っている大きいフォルダがあれば、小さい行には次の thread を渡さない。
        if startLargeFolders(&starts) {
            while availableThreads > 0, let (next, slot) = nextSmallRow() { starts.append(start(next, in: slot, threads: 1)) }
        }
        return starts
    }

    private var availableThreads: Int { slots.count - slots.reduce(0) { $0 + $1.threads } }

    private var occupiedResources: Set<Resource> {
        slots.filter(\.busy).reduce(into: []) { $0.formUnion($1.resources) }
    }

    /// 今すぐ書ける大きいフォルダを、書庫の順番によらず小さい行より先に始める。行の thread の数は、始めた後には増やせない。
    /// 小さい行を先に始めると、大きいフォルダは残りのわずかな thread で最後まで書くことになる。
    /// 小さい行の thread が戻れば分け前に届くときは、始めずに false を返す。
    private mutating func startLargeFolders(_ starts: inout [Start]) -> Bool {
        guard availableThreads > 0 else { return true }
        let occupied = occupiedResources
        let folders = pending.indices.filter { pending[$0].threads > 1 && canStart(largeFolder: $0, occupied: occupied) }
        guard !folders.isEmpty else { return true }
        // 書き出し中の大きいフォルダは待たない。それ以外の thread から、小さい行に一つずつ、多くても半分までを残して等分する。
        let shared = slots.count - slots.reduce(0) { $0 + ($1.writesLargeFolder ? $1.threads : 0) }
        var share = shared - smallRowCount(beside: folders, limit: shared / 2), started = 0
        for (position, folder) in folders.enumerated() {
            let next = folder - started
            let threads = min(pending[next].threads, max(1, share / (folders.count - position)))
            // 前のフォルダが同じ worker を使い始めたときは、その行が終わってから始める。小さい行は待たせない。
            guard let slot = freeSlot(for: pending[next].resources) else { continue }
            guard threads <= availableThreads else { return false }
            starts.append(start(next, in: slot, threads: threads))
            share -= threads
            started += 1
        }
        return true
    }

    /// 同じ solid group を先に使う行を追い越さずに、大きいフォルダ `index` を始められるか。
    private func canStart(largeFolder index: Int, occupied: Set<Resource>) -> Bool {
        let folder = pending[index]
        return folder.resources.isDisjoint(with: occupied) && freeSlot(for: folder.resources) != nil
            && pending[..<index].allSatisfy { $0.resources.isDisjoint(with: folder.resources) }
    }

    /// `folders` と同時に書ける小さい行の数。書き出し中の行も数える。同じ solid group の行は、まとめて一つに数える。
    private func smallRowCount(beside folders: [Int], limit: Int) -> Int {
        var count = slots.count(where: { $0.busy && !$0.writesLargeFolder })
        var resources = folders.reduce(into: occupiedResources) { $0.formUnion(pending[$1].resources) }
        for next in pending.indices where pending[next].threads == 1 {
            guard count < limit else { break }
            guard pending[next].resources.isDisjoint(with: resources) else { continue }
            resources.formUnion(pending[next].resources)
            count += 1
        }
        return min(count, limit)
    }

    private func nextSmallRow() -> (row: Int, slot: Int)? {
        let occupied = occupiedResources
        for next in pending.indices where pending[next].threads == 1 && pending[next].resources.isDisjoint(with: occupied) {
            if let slot = freeSlot(for: pending[next].resources) { return (next, slot) }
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

    private mutating func start(_ next: Int, in slot: Int, threads: Int) -> Start {
        let row = pending.remove(at: next)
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
