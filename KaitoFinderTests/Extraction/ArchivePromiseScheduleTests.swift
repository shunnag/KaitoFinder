import XCTest
@testable import KaitoFinder

/// drag の行を始める順番・worker・thread の数が、待っている行をすべて順番に調べる規則と同じになることを確かめる。
/// Reference は、ArchivePromiseSchedule に分ける前の ArchivePromiseExtractionQueue の規則の写し。変更の前後を同じ入力で比べる。
nonisolated final class ArchivePromiseScheduleTests: XCTestCase {
    private typealias Resource = ArchivePromiseSchedule.Resource
    private typealias Row = ArchivePromiseSchedule.Row
    private typealias Start = ArchivePromiseSchedule.Start

    private final class Reference {
        /// 入力が規則の分岐をすべて通ったことを確かめるため、行を待たせた理由を残す。
        enum Wait: CaseIterable { case solidGroup, progress, worker, share, folderWorker, folderOrder }
        private struct Slot {
            var resources = Set<Resource>()
            var solidGroups = Set<Resource>()
            var threads = 0
            var writesLargeFolder = false
            var busy: Bool { threads > 0 }
        }
        private var slots: [Slot]
        private var pending: [Row] = []
        private var starts: [Start] = []
        private(set) var waits = Set<Wait>()

        init(slots count: Int) { slots = (0..<count).map { _ in Slot() } }
        func add(_ row: Row) { pending.append(row) }
        func finish(_ slot: Int) { slots[slot].threads = 0 }

        func start() -> [Start] {
            starts = []
            pending.sort { $0.order == $1.order ? $0.sequence < $1.sequence : $0.order < $1.order }
            if startLargeFolders() {
                while availableThreads > 0, let (next, slot) = nextSmallRow() { start(next, in: slot, threads: 1) }
            }
            return starts
        }

        private var availableThreads: Int { slots.count - slots.reduce(0) { $0 + $1.threads } }

        private var occupiedResources: Set<Resource> {
            slots.filter(\.busy).reduce(into: []) { $0.formUnion($1.resources) }
        }

        private func startLargeFolders() -> Bool {
            guard availableThreads > 0 else { return true }
            let occupied = occupiedResources
            let folders = pending.indices.filter { pending[$0].threads > 1 && canStart(largeFolder: $0, occupied: occupied) }
            guard !folders.isEmpty else { return true }
            let shared = slots.count - slots.reduce(0) { $0 + ($1.writesLargeFolder ? $1.threads : 0) }
            var share = shared - smallRowCount(beside: folders, limit: shared / 2), started = 0
            for (position, folder) in folders.enumerated() {
                let next = folder - started
                let threads = min(pending[next].threads, max(1, share / (folders.count - position)))
                guard let slot = freeSlot(for: pending[next]) else { waits.insert(.folderWorker); continue }
                guard threads <= availableThreads else { waits.insert(.share); return false }
                start(next, in: slot, threads: threads)
                share -= threads
                started += 1
            }
            return true
        }

        private func canStart(largeFolder index: Int, occupied: Set<Resource>) -> Bool {
            let folder = pending[index]
            guard folder.resources.isDisjoint(with: occupied) && freeSlot(for: folder) != nil else { return false }
            guard pending[..<index].allSatisfy({ $0.resources.isDisjoint(with: folder.resources) }) else {
                waits.insert(.folderOrder)
                return false
            }
            return true
        }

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
            for next in pending.indices where pending[next].threads == 1 {
                let blocked = pending[next].resources.intersection(occupied)
                guard blocked.isEmpty else {
                    waits.insert(blocked.contains(where: Self.isSolid) ? .solidGroup : .progress)
                    continue
                }
                if let slot = freeSlot(for: pending[next]) { return (next, slot) }
                waits.insert(.worker)
            }
            return nil
        }

        private func freeSlot(for row: Row) -> Int? {
            let matching = slots.indices.filter { !slots[$0].solidGroups.isDisjoint(with: row.resources) }
            let candidates = matching.isEmpty ? slots.indices.sorted {
                slots[$0].solidGroups.count < slots[$1].solidGroups.count
            } : matching
            return candidates.first { !slots[$0].busy }
        }

        private func start(_ next: Int, in slot: Int, threads: Int) {
            let row = pending.remove(at: next)
            slots[slot].threads = threads
            slots[slot].writesLargeFolder = row.threads > 1
            slots[slot].resources = row.resources
            slots[slot].solidGroups.formUnion(row.resources.filter(Self.isSolid))
            starts.append(Start(sequence: row.sequence, slot: slot, threads: threads))
        }

        private static func isSolid(_ resource: Resource) -> Bool {
            if case .solid = resource { return true }
            return false
        }
    }

    /// 種から同じ列を作る乱数（SplitMix64）。
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9e37_79b9_7f4a_7c15
            var value = state
            value = (value ^ (value >> 30)) &* 0xbf58_476d_1ce4_e5b9
            value = (value ^ (value >> 27)) &* 0x94d0_49bb_1331_11eb
            return value ^ (value >> 31)
        }
        mutating func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &self) < percent }
    }

    /// session と進捗の代わり。ObjectIdentifier が重ならないように、テストの間は解放しない。
    private final class Token: Sendable {}
    private static let sessions = (0..<3).map { _ in Token() }
    private static let progresses = (0..<4_000).map { _ in Token() }

    /// 独立した行・一つか複数の solid group の行・大きいフォルダを混ぜる。割合と group の数は、一回の drag ごとに変える。
    private static func rows(slots: Int, using random: inout Random) -> [Row] {
        let count = Int.random(in: 1...60, using: &random), sessions = Int.random(in: 1...3, using: &random)
        let groups = Int.random(in: 1...2 * slots + 2, using: &random), independent = [0, 20, 100].randomElement(using: &random)!
        let several = [0, 0, 30].randomElement(using: &random)!, large = [0, 5, 30].randomElement(using: &random)!
        let shared = [0, 0, 20].randomElement(using: &random)!, ordered = random.chance(60)
        var progresses: [Int] = []
        return (0..<count).map { sequence in
            let session = ObjectIdentifier(Self.sessions[Int.random(in: 0..<sessions, using: &random)])
            let first = Int.random(in: 0..<groups, using: &random)
            let last = random.chance(several) ? first + Int.random(in: 1...3, using: &random) : first
            var resources: Set<Resource> = random.chance(independent) ? [] : Set((first...last).map { Resource.solid(session, $0) })
            // 同じ provider の再要求は、前の行の進捗を使う。
            let progress = random.chance(shared) ? progresses.randomElement(using: &random) ?? sequence : sequence
            progresses.append(progress)
            resources.insert(.progress(ObjectIdentifier(Self.progresses[progress])))
            let threads = slots > 1 && random.chance(large) ? Int.random(in: 2...slots, using: &random) : 1
            // 書庫では同じ group の行が続く。別の書庫の行や選び直した行では、順番が重なる。
            let order = random.chance(2) ? Int.max : ordered ? first * 8 + Int.random(in: 0..<8, using: &random)
                : Int.random(in: 0..<count, using: &random)
            return Row(resources: resources, threads: threads, order: order, sequence: sequence)
        }
    }

    /// 行が何回かに分かれて届き、書き出し中の行が不規則な順番で終わっても、始める行・worker・thread の数は変わらない。
    func testStartsMatchTheLinearScan() {
        var waits = Set<Reference.Wait>()
        for seed in 0..<600 as Range<UInt64> {
            var random = Random(state: seed)
            let slots = [1, 2, 3, 4, 8, 10, 24].randomElement(using: &random)!
            let rows = Self.rows(slots: slots, using: &random), batch = Int.random(in: 1...rows.count, using: &random)
            var schedule = ArchivePromiseSchedule(slots: slots), arrived = 0, started: [Int] = [], busy: [Int] = []
            let reference = Reference(slots: slots)
            while arrived < rows.count || !busy.isEmpty {
                // 次に始める行を選ぶまでに、いくつかの行が届き、いくつかの行が終わる。
                let arrives = arrived < rows.count && (busy.isEmpty || random.chance(40))
                if arrives {
                    let next = min(rows.count, arrived + Int.random(in: 1...batch, using: &random))
                    for row in rows[arrived..<next] {
                        schedule.add(row)
                        reference.add(row)
                    }
                    arrived = next
                }
                busy.shuffle(using: &random)
                for _ in 0..<min(busy.count, Int.random(in: arrives ? 0...2 : 1...3, using: &random)) {
                    let slot = busy.removeLast()
                    schedule.finish(slot)
                    reference.finish(slot)
                }
                let starts = schedule.start(), expected = reference.start()
                guard starts == expected else {
                    return XCTFail("seed=\(seed) slots=\(slots) after \(started.count) rows: \(starts) instead of \(expected)")
                }
                started += starts.map(\.sequence)
                busy += starts.map(\.slot)
            }
            XCTAssertEqual(started.sorted(), Array(rows.indices), "seed=\(seed)")
            waits.formUnion(reference.waits)
        }
        XCTAssertEqual(waits, Set(Reference.Wait.allCases))
    }

    /// 一つの行が終わるたびに調べる行の数は、待っている行の数によらない。worker より少ない solid group の行だけなら、
    /// いつも空いた worker があり、待っている行のほとんどは始められない。
    func testFinishedRowsDoNotRescanTheWaitingRows() {
        let slots = 10, session = ObjectIdentifier(Self.sessions[0])
        // 行の数から、solid group の数を決める。0 は独立した行。
        let shapes: [(name: String, groups: (Int) -> Int)] = [
            ("8 groups", { _ in 8 }), ("10 rows in each group", { $0 / 10 }), ("one row in each group", { $0 }), ("independent rows", { _ in 0 })
        ]
        for shape in shapes {
            for count in [200, 2_000] {
                let groups = shape.groups(count)
                var schedule = ArchivePromiseSchedule(slots: slots), finished = 0, most = 0
                for sequence in 0..<count {
                    var resources: Set = [Resource.progress(ObjectIdentifier(Self.progresses[sequence]))]
                    if groups > 0 { resources.insert(.solid(session, sequence * groups / count)) }
                    schedule.add(Row(resources: resources, threads: 1, order: sequence, sequence: sequence))
                }
                var busy = schedule.start()
                while !busy.isEmpty {
                    let before = schedule.examinedRowCount
                    schedule.finish(busy.removeFirst().slot)
                    finished += 1
                    busy += schedule.start()
                    most = max(most, schedule.examinedRowCount - before)
                }
                XCTAssertEqual(finished, count, shape.name)
                // 始める行を選ぶときと、もう始められないことを確かめるときに、書き出し中の行が塞ぐ列を一度ずつ調べる。
                XCTAssertLessThanOrEqual(most, 2 * (slots + 1), "\(shape.name), \(count) rows")
            }
        }
    }
}
