import Foundation
import KaitoKit
import Synchronization

// 一回の drag の行を、自動の並列数までの thread で並列に書き出す。大きいフォルダの行は小さい行より先に始め、thread を分け合う。
// 同じ solid group は直列に流し、worker の reader と復号状態を引き継ぐ。
nonisolated final class ArchivePromiseExtractionQueue: Sendable {
    struct Job: Sendable {
        let payload: ArchiveEntryPayload
        let session: ArchiveSession
        let url: URL
        let progress: Progress
        let didWrite: (@Sendable (Int) -> Void)?
        let completion: @Sendable ((any Error)?) -> Void
    }
    private let scheduler = Scheduler()
#if DEBUG
    let readerReopenCount = Mutex(0)
    let activeCount = Mutex(0)
    let maximumActiveCount = Mutex(0)
    let processedIndices = Mutex<[Int]>([])
    /// テストで、この数の行が届くまで書き出しを始めない。一度に drag した行の届く時刻がずれても、同じ回に並べる。
    let expectedRowCount = Mutex(0)
    /// 分類を終えて、書き出しの順番に並べた行の数。
    let scheduledRowCount = Mutex(0)
#endif

    func enqueue(_ job: Job) {
        Task { await scheduler.enqueue(job, queue: self) }
    }

    private actor Scheduler {
        private enum Resource: Hashable {
            case solid(ObjectIdentifier, Int)
            case progress(ObjectIdentifier)
        }
        private struct ScheduledJob {
            let job: Job
            let resources: Set<Resource>
            /// この行だけを書き出すときに使う thread の数。2 以上は、並列に書き出せる大きいフォルダ。
            let threads: Int
            let order: Int
            let sequence: Int
        }
        private struct Slot {
            let worker = Worker()
            var resources = Set<Resource>()
            var solidGroups = Set<Resource>()
            /// 書き出し中の行が使う thread の数。
            var threads = 0
            /// 最後に始めた行が、並列に書き出せる大きいフォルダかどうか。
            var writesLargeFolder = false
            var busy: Bool { threads > 0 }
        }
        /// 最初の行の文書の設定で、一度だけ数を決める。書き出し中の行の thread の合計は、この数を超えない。
        private var slots: [Slot] = []
        private var incoming: [Job] = []
        private var pending: [ScheduledJob] = []
        private var sequence = 0
        private var scheduling = false

        func enqueue(_ job: Job, queue: ArchivePromiseExtractionQueue) {
            incoming.append(job)
            startScheduling(queue, coalescing: true)
        }

        private func startScheduling(_ queue: ArchivePromiseExtractionQueue, coalescing: Bool = false) {
            guard !scheduling else { return }
#if DEBUG
            guard sequence + incoming.count >= queue.expectedRowCount.withLock({ $0 }) else { return }
#endif
            scheduling = true
            Task {
                // AppKit の行ごとの callback をまとめ、到着済みの行をアーカイブ順に流す。
                if coalescing { try? await Task.sleep(for: .milliseconds(10)) }
                await schedule(queue)
            }
        }

        private func schedule(_ queue: ArchivePromiseExtractionQueue) async {
            while !incoming.isEmpty {
                let jobs = incoming
                incoming.removeAll(keepingCapacity: true)
                for job in jobs {
                    let policy = job.session.executionPolicy
                    if slots.isEmpty { slots = (0..<policy.promiseThreads()).map { _ in Slot() } }
                    let entries: [ArchiveEntry]
                    let readsPending = job.session.usesPendingReading || job.payload.revision != nil
                    if readsPending {
                        entries = (try? job.session.pendingReadSnapshot?.resolve(job.payload)) ?? []
                    } else {
                        let snapshot = await job.session.snapshot(classifying: job.payload)
                        entries = (try? job.payload.resolve(in: snapshot.entries, generation: snapshot.generation,
                                                            subtrees: snapshot.subtrees, syntax: snapshot.syntax)) ?? []
                    }
                    // 分類後も、実行直前の resolve で世代・暗号・原本の同一性を再検証する。
                    var resources = Set(entries.filter { $0.solidGroup >= 0 }.map {
                        Resource.solid(ObjectIdentifier(job.session), $0.solidGroup)
                    })
                    // 同じ provider の再要求は進捗を共有するため、独立した行とは区別する。
                    resources.insert(.progress(ObjectIdentifier(job.progress)))
                    // 並列に書き出すかどうかと、その並列数の規則は、drag でない展開と同じ。
                    var hardware = ArchiveHardware.current
                    hardware.automaticThreads = slots.count
                    let threads = ExtractionExecution.automatic.workerCount(entries: entries, hasSources: readsPending,
                        hardware: hardware, dictionarySize: policy.dictionarySize)
                    pending.append(.init(job: job, resources: resources, threads: threads,
                        order: entries.map(\.index).min() ?? job.payload.entryIndex ?? Int.max, sequence: sequence))
                    sequence += 1
#if DEBUG
                    queue.scheduledRowCount.withLock { $0 = sequence }
#endif
                }
            }
            pending.sort { $0.order == $1.order ? $0.sequence < $1.sequence : $0.order < $1.order }
            // 分け前を待っている大きいフォルダがあれば、小さい行には次の thread を渡さない。
            if startLargeFolders(queue) {
                while availableThreads > 0, let (next, slot) = nextSmallRow() { start(next, in: slot, threads: 1, queue: queue) }
            }
            scheduling = false
        }

        private var availableThreads: Int { slots.count - slots.reduce(0) { $0 + $1.threads } }

        private var occupiedResources: Set<Resource> {
            slots.filter(\.busy).reduce(into: []) { $0.formUnion($1.resources) }
        }

        /// 今すぐ書ける大きいフォルダを、書庫の順番によらず小さい行より先に始める。行の thread の数は、始めた後には増やせない。
        /// 小さい行を先に始めると、大きいフォルダは残りのわずかな thread で最後まで書くことになる。
        /// 小さい行の thread が戻れば分け前に届くときは、始めずに false を返す。
        private func startLargeFolders(_ queue: ArchivePromiseExtractionQueue) -> Bool {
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
                guard let slot = freeSlot(for: pending[next]) else { continue }
                guard threads <= availableThreads else { return false }
                start(next, in: slot, threads: threads, queue: queue)
                share -= threads
                started += 1
            }
            return true
        }

        /// 同じ solid group を先に使う行を追い越さずに、大きいフォルダ `index` を始められるか。
        private func canStart(largeFolder index: Int, occupied: Set<Resource>) -> Bool {
            let folder = pending[index]
            return folder.resources.isDisjoint(with: occupied) && freeSlot(for: folder) != nil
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

        private func nextSmallRow() -> (job: Int, slot: Int)? {
            let occupied = occupiedResources
            for next in pending.indices where pending[next].threads == 1 && pending[next].resources.isDisjoint(with: occupied) {
                if let slot = freeSlot(for: pending[next]) { return (next, slot) }
            }
            return nil
        }

        /// 遅れて届く同じ group も元の reader へ戻し、新しい group は空き worker へ分散する。
        private func freeSlot(for scheduled: ScheduledJob) -> Int? {
            let matching = slots.indices.filter { !slots[$0].solidGroups.isDisjoint(with: scheduled.resources) }
            let candidates = matching.isEmpty ? slots.indices.sorted {
                slots[$0].solidGroups.count < slots[$1].solidGroups.count
            } : matching
            return candidates.first { !slots[$0].busy }
        }

        private func start(_ next: Int, in slot: Int, threads: Int, queue: ArchivePromiseExtractionQueue) {
            let scheduled = pending.remove(at: next), job = scheduled.job
            slots[slot].threads = threads
            slots[slot].writesLargeFolder = scheduled.threads > 1
            slots[slot].resources = scheduled.resources
            slots[slot].solidGroups.formUnion(scheduled.resources.filter {
                if case .solid = $0 { return true }
                return false
            })
            let worker = slots[slot].worker
            // 書き出しは thread を長く塞ぐ。CPU の数だけ並ぶので、Swift concurrency の共有の thread では行わない。
            Task.detached(executorPreference: DispatchQueue.global(qos: .userInitiated)) {
#if DEBUG
                let active = queue.activeCount.withLock { $0 += 1; return $0 }
                queue.maximumActiveCount.withLock { $0 = max($0, active) }
#endif
                var failure: (any Error)?
                do { try await worker.extract(job, execution: threads > 1 ? .parallel(workers: threads) : .serial, queue: queue) }
                catch { failure = error }
#if DEBUG
                queue.activeCount.withLock { $0 -= 1 }
#endif
                job.completion(failure)
                await self.finished(slot, queue: queue)
            }
        }

        private func finished(_ slot: Int, queue: ArchivePromiseExtractionQueue) {
            slots[slot].threads = 0
            startScheduling(queue)
        }
    }

    private actor Worker {
        private var reader: ArchiveReader?
        private var session: ArchiveSession?
        private var revision: ArchiveSession.ReadRevision?

        func extract(_ job: Job, execution: ExtractionExecution, queue: ArchivePromiseExtractionQueue) async throws {
            try ArchiveImportPlan.checkCancellation(job.progress)
            let result: ExtractionResult
            if job.session.usesPendingReading || job.payload.revision != nil {
                result = try await ExtractionService.extract([job.payload], from: job.session, to: job.url,
                    progress: job.progress, promisedItem: job.payload, didWrite: job.didWrite)
            } else {
                let snapshot = try await job.session.resolveForPromiseExtraction([job.payload],
                    reusing: session === job.session ? revision : nil, progress: job.progress)
                if let replacement = snapshot.reader {
                    reader = replacement
                    session = job.session
                    revision = snapshot.revision
#if DEBUG
                    queue.readerReopenCount.withLock { $0 += 1 }
#endif
                }
                job.progress.beginFileCopy(to: job.url)
#if DEBUG
                queue.processedIndices.withLock { $0 += snapshot.selection.entries.map(\.index) }
#endif
                result = try ExtractionService.extractResolved(snapshot.selection.entries, reader: reader!, to: job.url,
                    progress: job.progress, promisedItem: job.payload,
                    request: .init(quarantine: snapshot.quarantine, didWrite: job.didWrite, execution: execution),
                    environment: .init(session: job.session))
            }
            try ArchiveCopyOut.check(result)
        }
    }
}
