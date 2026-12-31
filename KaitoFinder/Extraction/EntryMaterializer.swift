import Foundation
import Darwin
import KaitoKit
import Synchronization

/// ファイル属性だけでなく、一時コピーの出自を文書の再オープンにも引き継ぐ。
nonisolated enum ArchiveTemporaryCopy {
    private static let attribute = "com.shunnag.KaitoFinder.temporaryCopy"

    static func mark(descriptor: Int32) throws {
        var value: UInt8 = 1
        guard fsetxattr(descriptor, attribute, &value, 1, 0, 0) == 0 else {
            throw ExtractionFailure.system(errno)
        }
    }

    static func contains(_ url: URL) -> Bool {
        var value: UInt8 = 0
        return getxattr(url.path, attribute, &value, 1, 0, XATTR_NOFOLLOW) == 1 && value == 1
    }
}

/// 読み終えた後も残しておける reader と、それで読める世代。取り出してから戻すまで、一つの読み取りだけが持つ。
private nonisolated final class RetainedReader: Sendable {
    let revision: ArchiveSession.ReadRevision
    /// 持っている読み取りは一つだけなので、lock を待つことはない。
    let archive: Mutex<ArchiveReader>
    /// 復号の途中の状態を持っている solid group。
    let solidGroup = Mutex<Int?>(nil)
    #if DEBUG
    let identity: ObjectIdentifier
    /// この文書で何番目に開いた reader か。
    let serial = Mutex(0)
    #endif

    init(_ archive: sending ArchiveReader, revision: ArchiveSession.ReadRevision) {
        self.revision = revision
        #if DEBUG
        identity = ObjectIdentifier(archive)
        #endif
        self.archive = Mutex(archive)
    }
}

/// 文書ごとに一つ所有する。公開したコピーも文書の終了時に回収する。
/// クイックルックの矢印キーやサムネイルは同じ書庫の項目を続けて読むので、読み終えた reader を少しだけ残し、次の読み取りで使う。
actor EntryMaterializer {
    private let session: ArchiveSession
    private let temporaryDirectory: ExtractionTemporaryDirectory
    private var documentDirectory: URL?
    private var closed = false
    /// どの読み取りも使っていない reader。最後に使ったものを末尾に置く。
    private var idleReaders: [RetainedReader] = []
    private var idleRelease: Task<Void, Never>?
    private let maximumIdleReaders: Int
    private let readerIdleInterval: Duration
    #if DEBUG
    /// 項目を読むために開いた reader の数。
    nonisolated let readerOpenCount = Mutex(0)
    /// 読み取りが reader を使い始めた・使い終えた記録。serial は開いた順番、reader は KaitoKit の reader そのもの。
    nonisolated struct ReaderUse: Equatable, Sendable {
        let serial: Int
        let reader: ObjectIdentifier
        let began: Bool
    }
    nonisolated let readerUses = Mutex<[ReaderUse]>([])
    var idleReaderCount: Int { idleReaders.count }
    #endif

    /// `maximumIdleReaders` 個までの reader を、最後に読み終えてから `readerIdleInterval` の間だけ残す。0 なら要求ごとに開き直す。
    init(session: ArchiveSession, temporaryDirectory: ExtractionTemporaryDirectory = ExtractionTemporaryDirectory(),
         maximumIdleReaders: Int = 2, readerIdleInterval: Duration = .seconds(15)) {
        self.session = session
        self.temporaryDirectory = temporaryDirectory
        self.maximumIdleReaders = maximumIdleReaders
        self.readerIdleInterval = readerIdleInterval
    }

    func materialize(_ payload: ArchiveEntryPayload, progress: Progress,
                     didWrite: (@Sendable (Int) -> Void)? = nil) async throws -> URL {
        if closed || progress.isCancelled || Task.isCancelled { throw CancellationError() }
        if documentDirectory == nil { documentDirectory = try temporaryDirectory.create() }
        return try await Self.extract(payload, for: self, session: session, documentDirectory: documentDirectory!,
                                      progress: progress, didWrite: didWrite)
    }

    @concurrent private static func extract(_ payload: ArchiveEntryPayload, for materializer: EntryMaterializer,
                                            session: ArchiveSession, documentDirectory: URL, progress: Progress,
                                            didWrite: (@Sendable (Int) -> Void)?) async throws -> URL {
        let entries: [KaitoKit.ArchiveEntry]
        if session.usesPendingReading {
            guard let snapshot = session.pendingReadSnapshot else { throw ArchiveEntryPayload.staleSelection }
            entries = try snapshot.resolve(payload)
        } else {
            let snapshot = await session.snapshot()
            entries = try payload.resolve(in: snapshot.entries, generation: snapshot.generation, syntax: .init(session.format))
        }
        let capability = EntryReadCapability(entry: entries.first, isDirectory: payload.isDirectory, format: session.format)
        if let refusal = capability.refusal { throw refusal }
        let leaf = try ExtractionPath.components(payload.path, syntax: .init(session.format)).last!
        // 同名 entry と取消し直後の再要求は別の領域に置き、古い worker の掃除と競合させない。
        let directory = try ExtractionTemporaryDirectory(root: documentDirectory).create()
        let url = directory.appendingPathComponent(leaf)
        do {
            let (result, reader) = try await read(payload, solidGroup: entries.first.flatMap(solidGroup), to: url, for: materializer,
                                                  session: session, progress: progress, didWrite: didWrite)
            try ArchiveCopyOut.check(result)
            if progress.isCancelled || Task.isCancelled { throw CancellationError() }
            guard result.written.count == 1, let written = result.written.first else {
                throw ExtractionFailure.refused(String(localized: "単一ファイルを展開できませんでした"))
            }
            // 失敗した読み取りと取り消した読み取りの reader は、復号の途中の状態が分からないので残さない。
            if let reader { await materializer.keepReader(reader) }
            return written.url
        } catch {
            try FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    /// 一つの項目を、残してある reader か新しい reader で `url` へ書き出す。次の読み取りのために残せる reader も返す。
    @concurrent private static func read(_ payload: ArchiveEntryPayload, solidGroup: Int?, to url: URL, for materializer: EntryMaterializer,
                                         session: ArchiveSession, progress: Progress, didWrite: (@Sendable (Int) -> Void)?) async throws
        -> (result: ExtractionResult, reader: RetainedReader?) {
        if progress.isCancelled || Task.isCancelled { throw CancellationError() }
        // 保存前モードでも reader を残さず、要求ごとに開く。読み出し用の投影と、退避物を消させない lease は要求ごとに
        // 取り直すもので、reader だけを次の要求へ引き継いでも、それらと同じ版である保証がない。
        if !materializer.retainsReader(for: solidGroup) || session.usesPendingReading || payload.revision != nil {
            #if DEBUG
            materializer.readerOpenCount.withLock { $0 += 1 }
            #endif
            return (try await ExtractionService.extract([payload], from: session, to: url, progress: progress, promisedItem: payload,
                                                        readOnly: true, didWrite: didWrite), nil)
        }
        let retained = await materializer.takeReader(for: solidGroup)
        let first = try await read(payload, with: retained, to: url, for: materializer, session: session, progress: progress, didWrite: didWrite)
        // 使い回した reader には、前の項目で使った出力量と鍵の導出の上限が積み重なっている。新しい reader でも失敗するかを一度だけ
        // 確かめ、読める項目と失敗の理由を、要求ごとに開くときと同じにする。
        guard first.reader === retained, !first.result.failures.isEmpty, !first.result.cancelled,
              !progress.isCancelled, !Task.isCancelled else { return first }
        return try await read(payload, with: nil, to: url, for: materializer, session: session, progress: progress, didWrite: didWrite)
    }

    /// `retained` が今の版なら、それで読む。版が変わっていたか nil なら、session が開いた新しい reader で読む。
    @concurrent private static func read(_ payload: ArchiveEntryPayload, with retained: RetainedReader?, to url: URL,
                                         for materializer: EntryMaterializer, session: ArchiveSession, progress: Progress,
                                         didWrite: (@Sendable (Int) -> Void)?) async throws
        -> (result: ExtractionResult, reader: RetainedReader?) {
        let (opened, selection, quarantine, revision) = try await session.resolveForPromiseExtraction([payload],
            reusing: retained?.revision, solidHistory: materializer.solidHistory, progress: progress)
        let reader: RetainedReader
        if let opened {
            reader = RetainedReader(opened, revision: revision)
            #if DEBUG
            let serial = materializer.readerOpenCount.withLock { $0 += 1; return $0 }
            reader.serial.withLock { $0 = serial }
            #endif
        } else { reader = retained! }
        try ExtractionService.requireReadable(selection.entries, format: reader.archive.withLock { $0.format })
        if let group = selection.entries.first.flatMap(solidGroup) { reader.solidGroup.withLock { $0 = group } }
        #if DEBUG
        // 同じ reader を二つの読み取りが持てば、lock で待つ前に重なりが記録に残る。
        let serial = reader.serial.withLock { $0 }, identity = reader.identity
        materializer.readerUses.withLock { $0.append(.init(serial: serial, reader: identity, began: true)) }
        defer { materializer.readerUses.withLock { $0.append(.init(serial: serial, reader: identity, began: false)) } }
        #endif
        progress.beginFileCopy(to: url)
        let result = try reader.archive.withLock { archive in
            try ExtractionService.extractResolved(selection.entries, reader: archive, to: url, progress: progress, promisedItem: payload,
                request: .init(quarantine: quarantine, readOnly: true, didWrite: didWrite), environment: .init(session: session))
        }
        return (result, reader)
    }

    private static func solidGroup(_ entry: KaitoKit.ArchiveEntry) -> Int? { entry.solidGroup >= 0 ? entry.solidGroup : nil }

    // MARK: - 残しておく reader

    /// `solidGroup` の項目を読む reader を残すか。残さない項目は、残してある reader に触れず、読み取りのたびに新しい reader で読む。
    /// 7z は残さない。7z の reader は solid folder の途中の復号器を残し、KaitoKit の並列の復号器は、手放されるまで「worker の数 + 1」単位の
    /// 予約を持ち続ける。256 MiB の block（辞書は 64 MiB）なら、worker が二つでも 963 MiB、十なら 3.5 GiB で、メモリが 8 GB の Mac の
    /// 予算（4 GiB）では二つ目の reader が並列に復号できない。残すには、残した reader の分け前に上限が要る。
    /// RAR は solid group の項目だけ残す。ほかの項目は独立に復号するので、使い回しても速くならず、続く項目の先読みが残る。
    /// 残す RAR の reader は、直近に復号した出力も持つ（solidHistory）。
    /// ほかの形式で残るのは、DMG の chunk だけになる（MaterializerReaderPoolTests が確かめる）。
    private nonisolated func retainsReader(for solidGroup: Int?) -> Bool {
        guard maximumIdleReaders > 0 else { return false }
        return switch session.format {
        case .sevenZip: false
        case .rar: solidGroup != nil
        default: true
        }
    }

    /// 残す reader が、直近に復号した solid の出力を持つための予算。近くの前の項目へ戻るときに、group の先頭から復号し直さずに済む。
    /// 使うのは RAR だけ。7z は、出力だけを残して復号器を手放すことができないので、reader ごと残さない。
    /// KaitoKit は一つの reader に 4 MiB まで、process 全体で 16 MiB まで持つ。取れなければ、持たずに読む。約 4 MiB 以上の項目と、
    /// 暗号化した項目がある書庫では働かない。持つ出力は CRC を確かめた項目だけなので、読める項目と失敗の理由は変わらない。
    private nonisolated var solidHistory: ParallelDecodeMemoryBudget? {
        session.format == .rar ? FinderArchiveLimits.previewSolidHistory : nil
    }

    /// `solidGroup` の項目を読む reader を取り出す。空いているものがなければ、ほかの読み取りを待たずに nil を返す。
    private func takeReader(for solidGroup: Int?) -> RetainedReader? {
        idleReaders.removeAll { $0.revision.generation != session.generation }
        // KaitoKit の StuffIt X の reader は、途中まで読んだ solid group の復号の状態をすべて持ち続ける。一つの reader に一つの
        // group だけを読ませ、残る状態を reader の数までに抑える。ほかの形式の reader が持つのは、最後に読んだ group だけ。
        let keepsEveryGroup = session.format == .stuffItX
        let groups = idleReaders.map { $0.solidGroup.withLock { $0 } }
        if let index = groups.lastIndex(of: solidGroup)
            ?? groups.lastIndex(where: { !keepsEveryGroup || solidGroup == nil || $0 == nil }) {
            return idleReaders.remove(at: index)
        }
        // 呼び出し側が新しい reader を開くので、先に一番古いものを手放し、復号の状態を余分に持たない。
        if idleReaders.count >= maximumIdleReaders { idleReaders.removeFirst() }
        return nil
    }

    /// 項目を最後まで読めた reader を、次の読み取りのために残す。
    private func keepReader(_ reader: RetainedReader) {
        guard !closed, retainsReader(for: reader.solidGroup.withLock { $0 }), reader.revision.generation == session.generation else { return }
        idleReaders.removeAll { $0.revision != reader.revision }
        if idleReaders.count >= maximumIdleReaders { idleReaders.removeFirst() }
        idleReaders.append(reader)
        idleRelease?.cancel()
        idleRelease = Task { [weak self, readerIdleInterval] in
            do { try await Task.sleep(for: readerIdleInterval) } catch { return }
            await self?.releaseIdleReaders()
        }
    }

    private func releaseIdleReaders() {
        // 待ち終えた直後に次の読み取りが終わったときは、その読み取りが始めた待ちに任せる。
        guard !Task.isCancelled else { return }
        idleReaders.removeAll()
    }

    /// controller が要求を drain してから呼ぶ。大きな木の削除も UI actor では行わない。
    func close() async {
        closed = true
        idleRelease?.cancel()
        idleRelease = nil
        idleReaders.removeAll()
        guard let directory = documentDirectory else { return }
        documentDirectory = nil
        await Self.removeDocumentDirectory(directory)
    }

    @concurrent private static func removeDocumentDirectory(_ directory: URL) async {
        do {
            try ExtractionTemporaryDirectory(root: directory).sweepOnLaunch()
            try FileManager.default.removeItem(at: directory)
        } catch { NSLog("文書の一時コピーを削除できません: %@", String(describing: error)) }
    }

    /// main actor に戻る直前の取消しでも、公開されなかった完成ファイルを回収する。
    @concurrent static func discard(_ url: URL) async {
        do { try FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        catch { NSLog("一時コピーを削除できません: %@", String(describing: error)) }
    }
}
