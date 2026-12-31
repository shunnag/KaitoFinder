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
        /// 最初の行の文書の設定で、一度だけ数を決める。
        private var workers: [Worker] = []
        private var rows = ArchivePromiseSchedule(slots: 0)
        private var incoming: [Job] = []
        /// まだ始めていない行。key は届いた順の番号。
        private var waiting: [Int: Job] = [:]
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
                    if workers.isEmpty {
                        workers = (0..<policy.promiseThreads()).map { _ in Worker() }
                        rows = ArchivePromiseSchedule(slots: workers.count)
                    }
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
                        ArchivePromiseSchedule.Resource.solid(ObjectIdentifier(job.session), $0.solidGroup)
                    })
                    // 同じ provider の再要求は進捗を共有するため、独立した行とは区別する。
                    resources.insert(.progress(ObjectIdentifier(job.progress)))
                    // 並列に書き出すかどうかと、その並列数の規則は、drag でない展開と同じ。
                    var hardware = ArchiveHardware.current
                    hardware.automaticThreads = workers.count
                    let threads = ExtractionExecution.automatic.workerCount(entries: entries, hasSources: readsPending,
                        hardware: hardware, dictionarySize: policy.dictionarySize)
                    rows.add(.init(resources: resources, threads: threads,
                        order: entries.map(\.index).min() ?? job.payload.entryIndex ?? Int.max, sequence: sequence))
                    waiting[sequence] = job
                    sequence += 1
#if DEBUG
                    queue.scheduledRowCount.withLock { $0 = sequence }
#endif
                }
            }
            for start in rows.start() {
                write(waiting.removeValue(forKey: start.sequence)!, in: start.slot, threads: start.threads, queue: queue)
            }
            scheduling = false
        }

        private func write(_ job: Job, in slot: Int, threads: Int, queue: ArchivePromiseExtractionQueue) {
            let worker = workers[slot]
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
            rows.finish(slot)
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
