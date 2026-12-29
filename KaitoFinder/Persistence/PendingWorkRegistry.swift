import Darwin
import Foundation
import Synchronization

/// 作成前に記録し、defer が実行されなかった作業領域だけを次回起動時に回収する。
/// 分割セットの公開の staging は別の台帳 `RecoverableWorkIndex` が扱う。こちらは同じ volume 上の Foundation のパスと
/// device / inode で足りるが、あちらは未マウントの volume も volume UUID と相対パスで探し、fd/NOFOLLOW で回復する。
nonisolated final class PendingWorkRegistry: Sendable {
    private static let current = Mutex<PendingWorkRegistry?>(nil)
    static var shared: PendingWorkRegistry {
        get { current.withLock { $0 ?? defaultRegistry } }
        set { current.withLock { $0 = newValue } }
    }

    private static let defaultRegistry = PendingWorkRegistry(fileURL: FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("KaitoFinder", isDirectory: true)
        .appendingPathComponent("pending-work.json"))

    private struct Entry: Codable {
        let path: String
        var device: Int64?
        var inode: UInt64?
        var processID: Int32?
    }

    // 同じ台帳を開く別インスタンスも、読み込みから atomic 保存まで直列化する。
    // Mutex はプロセス内、flock は別のアプリプロセスとの更新競合を防ぐ。
    private static let lock = Mutex(())
    private let ledger: LockedJSONFile<Entry>

    init(fileURL: URL) { ledger = LockedJSONFile(fileURL: fileURL, corruptPolicy: .resetToEmpty) }

    /// 作業ディレクトリを台帳に記録できなかったときの扱い。
    enum RegistrationFailurePolicy: Sendable { case log, `throw` }

    /// `makeWorkDirectory` が作った作業ディレクトリ。`remove()` は、消してから台帳の記録を外す。
    struct WorkDirectory: Sendable {
        let url: URL
        fileprivate let registry: PendingWorkRegistry
        func remove() { registry.removeAndUnregister(url) }
    }

    /// `archive` の隣に、`prefix` と UUID を名前にした mode 0700 の作業ディレクトリを作る。
    /// 台帳への記録、mkdir、同一性の記録の順に行い、台帳は段階ごとに書く。どこで終了しても、次回起動時の `sweep` が回収できる。
    /// `onRegistrationFailure` は使う側で違う。取り込みと新規作成の作業コピーは作り直せるので、台帳に書けなくても `.log` で
    /// 知らせるだけにして続ける。退避は利用者の入力を持ち、台帳になければ次回起動時に見つけられないので、`.throw` で失敗させる。
    /// 同一性を記録できないときも同じ方針に従う。mkdir の失敗は、どちらの方針でも投げる。
    func makeWorkDirectory(named prefix: String, beside archive: URL,
                           onRegistrationFailure policy: RegistrationFailurePolicy) throws -> WorkDirectory {
        let work = WorkDirectory(url: archive.deletingLastPathComponent()
            .appendingPathComponent(prefix + UUID().uuidString, isDirectory: true), registry: self)
        do { try register(work.url) }
        catch {
            guard policy == .log else { throw error }
            NSLog("台帳への記録に失敗しました: %@", String(describing: error))
        }
        do {
            try FileManager.default.createDirectory(at: work.url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            // 退避の記録は、ディレクトリがないと確かめられたときだけ外す。
            switch policy {
            case .log: unregister(work.url)
            case .throw: work.remove()
            }
            throw error
        }
        do { try recordIdentity(work.url) }
        catch {
            guard policy == .log else {
                work.remove()
                throw error
            }
            NSLog("同一性の記録に失敗しました: %@", String(describing: error))
        }
        return work
    }

    func register(_ directory: URL) throws {
        try ledger.withExclusiveAccess(mutex: Self.lock) {
            var entries = try ledger.read()
            if !entries.contains(where: { $0.path == directory.path }) {
                entries.append(Entry(path: directory.path, processID: getpid()))
            }
            try ledger.save(entries)
        }
    }

    func recordIdentity(_ directory: URL) throws {
        try ledger.withExclusiveAccess(mutex: Self.lock) {
            var info = stat()
            guard lstat(directory.path, &info) == 0 else { throw ExtractionFailure.system(errno) }
            guard info.isDirectory else { throw ExtractionFailure.system(ENOTDIR) }
            var entries = try ledger.read()
            if let index = entries.firstIndex(where: { $0.path == directory.path }) {
                entries[index].device = Int64(info.st_dev)
                entries[index].inode = info.st_ino
            }
            try ledger.save(entries)
        }
    }

    func unregister(_ directory: URL) {
        try? ledger.withExclusiveAccess(mutex: Self.lock) {
            var entries = try ledger.read()
            entries.removeAll { $0.path == directory.path }
            try ledger.save(entries)
        }
    }

    /// 削除失敗は次回の sweep に残す。存在確認は symlink を辿らず ENOENT だけを採用する。
    func removeAndUnregister(_ directory: URL) {
        do {
            try removeDirectory(directory)
            unregister(directory)
        } catch {
            var info = stat()
            if lstat(directory.path, &info) != 0, errno == ENOENT { unregister(directory) }
            else { NSLog("作業領域を削除できません: %@", String(describing: error)) }
        }
    }

    /// 起動時の回収。対象は `WorkAreaName.add` / `.new` / `.staging` の接頭辞を持つ登録済みディレクトリだけで、
    /// 所有プロセスが生きているものと、台帳の device / inode に一致しないものは残す。
    /// `WorkAreaName.volume`（分割公開の staging）はこの台帳に載らず、`RecoverableWorkIndex` と `VolumePublishRecovery` が回収する。
    func sweep() throws -> [URL] {
        try ledger.withExclusiveAccess(mutex: Self.lock) {
            let entries = try ledger.read()
            var removed: [URL] = []
            var retained: [Entry] = []
            for entry in entries {
                // 起動時の utility Task より先に新しい作業が登録されることがある。
                // 他の起動中インスタンスも含め、所有プロセスが生きている領域は回収しない。
                // mkdir 前の登録も残し、以後の recordIdentity が台帳から脱落しないようにする。
                if let pid = entry.processID, pid > 0, kill(pid, 0) == 0 || errno == EPERM {
                    retained.append(entry)
                    continue
                }
                let directory = URL(fileURLWithPath: entry.path)
                let name = directory.lastPathComponent
                guard name.hasPrefix(WorkAreaName.add) || name.hasPrefix(WorkAreaName.new)
                        || name.hasPrefix(WorkAreaName.staging) else { continue }
                var info = stat()
                guard lstat(directory.path, &info) == 0 else {
                    if errno != ENOENT { retained.append(entry) }
                    continue
                }
                guard info.isDirectory,
                      entry.device == nil || entry.device == Int64(info.st_dev),
                      entry.inode == nil || entry.inode == info.st_ino else { continue }
                // removeItem は子孫の symlink も辿らず、リンク自身だけを削除する。
                do {
                    try removeDirectory(directory)
                    removed.append(directory)
                } catch {
                    NSLog("作業領域を回収できません: %@", String(describing: error))
                    retained.append(entry)
                }
            }
            try ledger.save(retained)
            return removed
        }
    }

    @discardableResult func startLaunchSweep() -> Task<Void, Never> {
        Task.detached(priority: .utility) {
            do { _ = try self.sweep() }
            catch { NSLog("台帳の回収に失敗しました: %@", String(describing: error)) }
        }
    }

    private func removeDirectory(_ directory: URL) throws {
        if directory.lastPathComponent.hasPrefix(WorkAreaName.staging) { try StagingRegistry.removeSnapshot(directory) }
        else { try FileManager.default.removeItem(at: directory) }
    }
}
