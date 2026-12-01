import AppKit
import QuickLookThumbnailing

/// 表示された小さい画像だけを取り出す。選択・進捗シート・パスワード UI とは独立させる。
@MainActor final class ArchiveThumbnailProvider {
    typealias Generate = @MainActor (URL, QLThumbnailGenerator.Request) async throws -> NSImage

    private final class Production {
        let progress = Progress()
        var request: QLThumbnailGenerator.Request?
        var task: Task<Void, Never>?
    }

    private struct ThumbnailCache {
        private struct Entry {
            var image: NSImage
            var older: ObjectIdentifier?
            var newer: ObjectIdentifier?
        }

        let limit: Int
        private var entries: [ObjectIdentifier: Entry] = [:]
        private var oldest: ObjectIdentifier?
        private var newest: ObjectIdentifier?

        init(limit: Int) { self.limit = max(1, limit) }

        func peek(_ key: ObjectIdentifier) -> NSImage? { entries[key]?.image }

        mutating func value(for key: ObjectIdentifier) -> NSImage? {
            guard let entry = entries[key] else { return nil }
            touch(key)
            return entry.image
        }

        @discardableResult mutating func set(_ image: NSImage, for key: ObjectIdentifier) -> ObjectIdentifier? {
            if entries[key] != nil {
                entries[key]?.image = image
                touch(key)
                return nil
            }
            let previousNewest = newest
            entries[key] = Entry(image: image, older: previousNewest, newer: nil)
            if let previousNewest { entries[previousNewest]?.newer = key }
            else { oldest = key }
            newest = key
            guard entries.count > limit, let evicted = oldest else { return nil }
            let nextOldest = entries[evicted]?.newer
            entries.removeValue(forKey: evicted)
            oldest = nextOldest
            if let nextOldest { entries[nextOldest]?.older = nil }
            else { newest = nil }
            return evicted
        }

        mutating func removeAll() {
            entries.removeAll()
            oldest = nil
            newest = nil
        }

        private mutating func touch(_ key: ObjectIdentifier) {
            guard newest != key, let entry = entries[key] else { return }
            if let older = entry.older { entries[older]?.newer = entry.newer }
            else { oldest = entry.newer }
            if let newer = entry.newer { entries[newer]?.older = entry.older }
            let previousNewest = newest
            entries[key]?.older = previousNewest
            entries[key]?.newer = nil
            if let previousNewest { entries[previousNewest]?.newer = key }
            newest = key
        }
    }

    static let defaultCacheLimit = 512

    private let kindResolver: ArchiveKindResolver
    private let materializer: EntryMaterializer
    private let session: ArchiveSession
    private let generation: UInt64
    private let pendingRevision: UInt64?
    let pointSize: CGFloat
    private let scale: CGFloat
    private let generate: Generate
    // テストだけが名前で画像を判定する。通常は種類の判定（パッケージや実行権を含む）に従う。
    private let isImage: ((String) -> Bool)?
    private var cache: ThumbnailCache
    private var requested: Set<ObjectIdentifier> = []
    private var queue: [EntryNode?] = []
    private var queueHead = 0
    private var inFlight: [ObjectIdentifier: Production] = [:]
    private var cancelled = false
    private var cancellation: Task<Void, Never>?
    var canRead: ((EntryNode) -> Bool)?
    var isVisible: (EntryNode) -> Bool = { _ in true }
    var didProduce: ((EntryNode) -> Void)?
    var isIdle: Bool { queueHead == queue.count && inFlight.isEmpty }

    convenience init(materializer: EntryMaterializer, session: ArchiveSession, generation: UInt64,
                     kindResolver: ArchiveKindResolver? = nil, pointSize: CGFloat = 16, scale: CGFloat = 2,
                     cacheLimit: Int = defaultCacheLimit) {
        self.init(materializer: materializer, session: session, generation: generation,
                  kindResolver: kindResolver, pointSize: pointSize, scale: scale, cacheLimit: cacheLimit) { _, request in
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            return representation.nsImage
        }
    }

    // 実際の抽出を通したまま、生成の完了順序と取消しをテストで固定できる。
    init(materializer: EntryMaterializer, session: ArchiveSession, generation: UInt64,
         kindResolver: ArchiveKindResolver? = nil, pointSize: CGFloat = 16, scale: CGFloat = 2,
         cacheLimit: Int = defaultCacheLimit,
         isImage: ((String) -> Bool)? = nil, generate: @escaping Generate) {
        self.kindResolver = kindResolver ?? ArchiveKindResolver()
        self.materializer = materializer
        self.session = session
        self.generation = generation
        pendingRevision = session.pendingReadSnapshot?.revision
        self.pointSize = pointSize
        self.scale = scale
        self.cache = ThumbnailCache(limit: cacheLimit)
        self.generate = generate
        self.isImage = isImage
    }

    /// 生成を始めずに、既にあるサムネイルだけを返す（ドラッグ画像など、副作用を持ち込めない場面向け）。
    private var isCurrent: Bool {
        !session.usesPendingReading || (session.generation == generation && session.pendingReadSnapshot?.revision == pendingRevision)
    }
    func cachedThumbnail(for node: EntryNode) -> NSImage? { isCurrent ? cache.peek(ObjectIdentifier(node)) : nil }

    func thumbnail(for node: EntryNode) -> NSImage? {
        guard !cancelled, isCurrent, canRead?(node) != false else { return nil }
        let id = ObjectIdentifier(node)
        if let image = cache.value(for: id) { return image }
        // 暗号化の除外は await より前に行い、session の password prompt に到達させない。
        guard !node.isDirectory, let entry = node.entry, entry.kind == .file,
              !entry.isEncrypted, !entry.isIncomplete, entry.solidGroup < 0,
              let size = entry.uncompressedSize, size <= 8 * 1024 * 1024,
              isImage?(node.name) ?? kindResolver.kind(for: node).isImage,
              requested.insert(id).inserted else { return nil }
        queue.append(node)
        startNext()
        return nil
    }

    private func startNext() {
        while !cancelled, inFlight.count < 2, queueHead < queue.count {
            let node = queue[queueHead]!
            queue[queueHead] = nil
            queueHead += 1
            if queueHead == queue.count { queue.removeAll(keepingCapacity: true); queueHead = 0 }
            guard isVisible(node) else {
                requested.remove(ObjectIdentifier(node))
                continue
            }
            let production = Production()
            inFlight[ObjectIdentifier(node)] = production
            production.task = Task { [weak self] in
                guard let self else { return }
                await self.produce(node, production: production)
            }
        }
    }

    private func produce(_ node: EntryNode, production: Production) async {
        let id = ObjectIdentifier(node)
        defer {
            inFlight.removeValue(forKey: id)
            startNext()
        }
        do {
            try Task.checkCancellation()
            guard isCurrent else { return }
            guard isVisible(node) else { requested.remove(id); return }
            let payload = ArchiveEntryPayload(node: node, session: session, generation: generation)
            let url = try await materializer.materialize(payload, progress: production.progress)
            let image: NSImage
            do {
                try Task.checkCancellation()
                guard isVisible(node) else {
                    requested.remove(id)
                    await EntryMaterializer.discard(url)
                    return
                }
                let request = QLThumbnailGenerator.Request(fileAt: url,
                    size: CGSize(width: pointSize, height: pointSize), scale: scale, representationTypes: .thumbnail)
                production.request = request
                image = try await generate(url, request)
            } catch {
                await EntryMaterializer.discard(url)
                throw error
            }
            // 完了通知より先に削除する。取消しを無視して返った生成結果もここで回収する。
            await EntryMaterializer.discard(url)
            guard !cancelled, isCurrent, !Task.isCancelled, !production.progress.isCancelled else { return }
            let longestSide = max(image.size.width, image.size.height)
            if longestSide > pointSize {
                let ratio = pointSize / longestSide
                image.size = NSSize(width: image.size.width * ratio, height: image.size.height * ratio)
            }
            if let evicted = cache.set(image, for: id) {
                requested.remove(evicted)
            }
            didProduce?(node)
        } catch {
            // 失敗も requested に残し、この表示世代では再試行しない。通知やシートは出さない。
        }
    }

    @discardableResult func cancelAll() -> Task<Void, Never> {
        if let cancellation { return cancellation }
        cancelled = true
        queue.removeAll()
        queueHead = 0
        cache.removeAll()
        didProduce = nil
        let tasks = inFlight.values.compactMap(\.task)
        for production in inFlight.values {
            production.progress.cancel()
            production.task?.cancel()
            if let request = production.request { QLThumbnailGenerator.shared.cancel(request) }
        }
        let draining = Task {
            for task in tasks { await task.value }
        }
        cancellation = draining
        return draining
    }
}
