import Foundation

/// 一覧の絞り込みを組み立て、適用してよくなるまで保留する。
/// 要求は一度に一つだけ持つ。要求を置き換えたり取り消したりした後に組み立て終わった結果は、適用せずに捨てる。
final class ArchiveListFilterCoordinator {
    nonisolated static let asyncFilterThreshold = 20_000
    /// 完成した絞り込みを保留しているあいだ、適用できるかを確かめ直す間隔。
    private nonisolated static let filterHoldPollInterval: Duration = .milliseconds(100)
    enum FilterReason { case query, hiddenFiles }
    private enum FilterDecision { case discard, hold, apply }
    private struct FilterRequest {
        let token: UUID
        let root: EntryNode
        let configuration: EntryTreeFilter.Configuration
        let reason: FilterReason
        let isStillCurrent: () -> Bool
        var task: Task<Void, Never>?
        var revealTask: Task<Void, Never>?
    }
    private var filterRequest: FilterRequest?
    private let listLoading: ArchiveListLoadingIndicator
    private let closePreview: () -> Void
    private let canApplyNow: () -> Bool
    private let apply: (EntryTreeFilter, EntryTreeFilter.Configuration, FilterReason) -> Void
    #if DEBUG
    nonisolated enum FilterExecution: Sendable { case automatic, synchronous, asynchronous }
    nonisolated static let filterExecution = TaskLocal<FilterExecution>(wrappedValue: .automatic)
    private(set) var filterTaskForTesting: Task<Void, Never>?
    private(set) var filterSwapCountForTesting = 0
    #endif

    /// closePreview は、背景での組み立てを始めるときに呼ぶ。canApplyNow が false を返す間は、組み立て終わった結果を保留する。
    init(listLoading: ArchiveListLoadingIndicator, closePreview: @escaping () -> Void, canApplyNow: @escaping () -> Bool,
         apply: @escaping (EntryTreeFilter, EntryTreeFilter.Configuration, FilterReason) -> Void) {
        self.listLoading = listLoading
        self.closePreview = closePreview
        self.canApplyNow = canApplyNow
        self.apply = apply
    }

    func cancelFilterWork() {
        filterRequest?.task?.cancel()
        finishFilterWork()
    }

    private func finishFilterWork(token: UUID? = nil) {
        if let token, filterRequest?.token != token { return }
        filterRequest?.revealTask?.cancel()
        filterRequest = nil
        listLoading.update(filterPending: false)
    }

    /// 小さな木と、検索語のない絞り込みはその場で適用する。
    /// isStillCurrent は組み立て終わった後に呼び、一覧の木・世代・条件が要求したときと同じで、ロックされていないかを答える。
    func requestFilter(root: EntryNode, configuration: EntryTreeFilter.Configuration, reason: FilterReason,
                       isStillCurrent: @escaping () -> Bool) {
        var asynchronous = !configuration.query.isEmpty && root.nodeCount >= Self.asyncFilterThreshold
        #if DEBUG
        switch Self.filterExecution.get() {
        case .automatic: break
        case .synchronous: asynchronous = false
        case .asynchronous: asynchronous = !configuration.query.isEmpty
        }
        #endif
        guard asynchronous else {
            apply(EntryTreeFilter(root: root, query: configuration.query, showsHiddenFiles: configuration.showsHiddenFiles),
                  configuration, reason)
            return
        }
        ArchiveStageDiagnostics.measure(.filterRequest) {
            let token = UUID()
            filterRequest = FilterRequest(token: token, root: root, configuration: configuration, reason: reason,
                                          isStillCurrent: isStillCurrent)
            closePreview()
            let revealAt = ContinuousClock.now + ArchiveProgressTiming.revealDelay
            filterRequest?.revealTask = Task { [weak self] in
                do { try await Task.sleep(until: revealAt, clock: .continuous) }
                catch { return }
                guard let self, self.filterRequest?.token == token else { return }
                self.listLoading.update(filterPending: true)
            }
            let task = Task(priority: .userInitiated) { [weak self, root, configuration, token] in
                var result = await EntryTreeFilter.build(root: root, configuration: configuration)
                defer {
                    self?.finishFilterWork(token: token)
                    ArchiveBackgroundRelease.release(&result)
                }
                while !Task.isCancelled, result != nil {
                    switch self?.filterDecision(for: result!, token: token) ?? .discard {
                    case .discard: return
                    case .apply: self?.applyRequestedFilter(&result, token: token); return
                    case .hold: try? await Task.sleep(for: Self.filterHoldPollInterval)
                    }
                }
            }
            filterRequest?.task = task
            #if DEBUG
            filterTaskForTesting = task
            #endif
        }
    }

    private func filterDecision(for result: EntryTreeFilter, token: UUID) -> FilterDecision {
        guard let request = filterRequest, request.token == token, result.isBuilt(for: request.root, configuration: request.configuration),
              request.isStillCurrent() else { return .discard }
        return canApplyNow() ? .apply : .hold
    }

    private func applyRequestedFilter(_ result: inout EntryTreeFilter?, token: UUID) {
        guard let request = filterRequest, request.token == token, let filter = result else { return }
        finishFilterWork(token: token)
        ArchiveStageDiagnostics.measure(.filterSwap) {
            apply(filter, request.configuration, request.reason)
        }
        result = nil
        #if DEBUG
        filterSwapCountForTesting += 1
        #endif
    }
}
