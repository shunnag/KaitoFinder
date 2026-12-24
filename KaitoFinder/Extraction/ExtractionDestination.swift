import Darwin
import Foundation
import KaitoKit

/// root を呼出側が排他的に所有する間だけ使う、同期 worker 専用の出力先。
/// パスの実体検査に加え、各成分を descriptor 相対・NOFOLLOW で開く。
/// キャッシュは「1 インスタンス = 1 つの同期 worker」に依存する（§12-4 の並列展開では worker ごとに作る）。
nonisolated final class ExtractionDestination {
    private let root: URL
    private let descriptor: Int32
    private let quarantine: Data?
    private let permissionMask: mode_t
    private let budget: ExtractionOutputBudget
    private let readOnly: Bool
    private let nameSyntax: ExtractionPath.NameSyntax
    /// 書いた file の inode を覚えるか。`hardlink` の target の照合だけが使う。
    private let recordsIdentities: Bool
    private let didWrite: (@Sendable (Int) -> Void)?
    private(set) var createdDirectories: [URL] = []
    private var createdDirectoryPaths = Set<String>()
    private var identities: [String: (dev_t, ino_t)] = [:]
    private var cachedParents: [(components: [String], descriptor: Int32)] = []
    private static let maxCachedParents = 12
    private var cachedValidatedParent: [String]?
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    init(url: URL, quarantine: Data?, readOnly: Bool = false, nameSyntax: ExtractionPath.NameSyntax = .portable,
         budget: ExtractionOutputBudget = .init(archiveLimit: FinderArchiveLimits.total), recordsIdentities: Bool = true,
         didWrite: (@Sendable (Int) -> Void)? = nil) throws {
        self.budget = budget
        self.recordsIdentities = recordsIdentities
        self.readOnly = readOnly
        self.nameSyntax = nameSyntax
        self.didWrite = didWrite
        guard url.isFileURL else { throw ExtractionFailure.refused(String(localized: "出力先はfile URLが必要です。")) }
        guard let resolvedRoot = ExtractionPath.resolvedPath(url.path) else {
            throw ExtractionFailure.refused(String(localized: "出力先の実パスを解決できません。"))
        }
        // 元のパスを NOFOLLOW で開き、root 自身の symlink を拒否する（祖先の別名は許す）。
        descriptor = Darwin.open(url.path, Self.directoryFlags)
        guard descriptor >= 0 else { throw ExtractionFailure.system(errno) }
        // target と同じ正規化を使い、Foundation による /private の省略と混在させない。
        root = URL(fileURLWithPath: resolvedRoot, isDirectory: true)
        self.quarantine = quarantine
        permissionMask = ExtractionPermissions.processMask
    }

    deinit {
        for cached in cachedParents { Darwin.close(cached.descriptor) }
        Darwin.close(descriptor)
    }

    /// Estimate known output on each actual volume. Missing parents inherit the
    /// nearest existing directory's volume. O_EXCL will skip existing leaves.
    func preflight(_ entries: [ArchiveEntry], mapping: ExtractionService.OutputMapping,
                   checkCancellation: () throws -> Void) throws {
        guard entries.count > 1 else { return }
        var remaining: [dev_t: UInt64] = [:]
        var planned = Set<String>()
        var previous: [String]?
        var parent: (fd: Int32, device: dev_t, complete: Bool)?
        defer { if let parent { close(parent.fd) } }

        for entry in entries {
            try checkCancellation()
            guard entry.kind == .file || (entry.kind == .hardlink && (entry.compressedSize ?? entry.uncompressedSize ?? 0) > 0),
                  let size = entry.uncompressedSize, size > 0,
                  let path = try? mapping.components(entry.name), let leaf = path.last,
                  planned.insert(path.joined(separator: "/")).inserted else { continue }
            let components = Array(path.dropLast())
            if previous != components {
                if let parent { close(parent.fd) }
                parent = nil
                previous = components
                parent = try existingParent(forEstimate: components)
            }
            guard let parent else { continue }
            if parent.complete {
                var info = stat()
                if fstatat(parent.fd, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT { continue }
            }
            let available = try remaining[parent.device] ?? budget.usableCapacity(on: parent.fd)
            guard size <= available else { throw ExtractionFailure.system(ENOSPC) }
            remaining[parent.device] = available - size
        }
    }

    private func existingParent(forEstimate components: [String]) throws -> (fd: Int32, device: dev_t, complete: Bool)? {
        var fd = dup(descriptor)
        guard fd >= 0 else { throw ExtractionFailure.system(errno) }
        var complete = true
        for component in components {
            let next = openat(fd, component, Self.directoryFlags)
            guard next >= 0 else {
                if errno == ENOENT { complete = false; break }
                // Let the normal entry path report inaccessible or invalid parents.
                close(fd)
                return nil
            }
            close(fd)
            fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            throw ExtractionFailure.system(code)
        }
        return (fd, info.st_dev, complete)
    }

    func url(_ components: [String]) -> URL {
        root.appendingPathComponent(components.joined(separator: "/"))
    }

    func validate(_ components: [String]) throws {
        let candidate = url(components), path = candidate.path
        // containment検査のENOENT以外の失敗を「外側のパス」と誤報しない。
        // どの親も作る前に、終端NULを含むPATH_MAXと各成分のNAME_MAXを確認する。
        guard components.allSatisfy({ $0.utf8.count <= Int(NAME_MAX) }),
              path.utf8.count < Int(PATH_MAX) else {
            throw ExtractionFailure.system(ENAMETOOLONG)
        }
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." &&
                  !$0.utf8.contains(0) && !$0.utf8.contains(47) &&
                  (nameSyntax == .portable ? !$0.utf8.contains(92) : !ExtractionPath.containsBackslashParent($0)) }) else {
            throw ExtractionFailure.refused(String(localized: "出力先の外へ解決されるパスです。"))
        }
        let parent = Array(components.dropLast())
        if parent != cachedValidatedParent {
            // root は init で検証済み。連続する兄弟では親の実体検査を共有する。
            guard parent.isEmpty || ExtractionPath.isInside(url(parent), root: root) else {
                // root 自身へ戻る親リンク等は従来の葉までの検査を保ち、NOFOLLOW の拒否理由を変えない。
                guard ExtractionPath.isInside(candidate, root: root) else {
                    throw ExtractionFailure.refused(String(localized: "出力先の外へ解決されるパスです。"))
                }
                return
            }
            cachedValidatedParent = parent
        }
        var info = stat()
        let exists = lstat(path, &info) == 0
        // 既存 symlink の葉と、ENOENT 以外の検査失敗は従来と同じ理由で拒否する。
        guard exists ? ExtractionPath.isInside(candidate, root: root) : errno == ENOENT else {
            throw ExtractionFailure.refused(String(localized: "出力先の外へ解決されるパスです。"))
        }
    }

    private func parentDescriptor(for components: [String], create: Bool = true) throws -> Int32 {
        if components.isEmpty { return descriptor }
        if let index = cachedParents.lastIndex(where: { $0.components == components }) {
            let hit = cachedParents[index]
            if index != cachedParents.count - 1 {
                cachedParents.remove(at: index)
                cachedParents.append(hit)
            }
            return hit.descriptor
        }
        let parent = try openDirectory(components, create: create)
        if cachedParents.count >= Self.maxCachedParents {
            let evicted = cachedParents.removeFirst()
            Darwin.close(evicted.descriptor)
        }
        cachedParents.append((components, parent))
        return parent
    }

    func prepareParents(for components: [String], beforeCreating: () throws -> Void) throws {
        let parent = Array(components.dropLast())
        do { _ = try parentDescriptor(for: parent, create: false) }
        catch {
            // stream の取得失敗では、直列経路と同じく親を残さない。
            try beforeCreating()
            _ = try parentDescriptor(for: parent)
        }
    }

    private func openDirectory(_ components: [String], create: Bool) throws -> Int32 {
        var prefixLength = 0
        var baseDescriptor = descriptor
        if !components.isEmpty {
            for cached in cachedParents.reversed() where cached.components.count <= components.count && cached.components.count > prefixLength {
                if components.starts(with: cached.components) {
                    prefixLength = cached.components.count
                    baseDescriptor = cached.descriptor
                    if prefixLength == components.count { break }
                }
            }
        }
        var current = dup(baseDescriptor)
        guard current >= 0 else { throw ExtractionFailure.system(errno) }
        var traversed = Array(components.prefix(prefixLength))
        do {
            for component in components.dropFirst(prefixLength) {
                traversed.append(component)
                var created = false
                if create {
                    if mkdirat(current, component, 0o700) == 0 { created = true }
                    else if errno != EEXIST { throw ExtractionFailure.system(errno) }
                }
                let next = openat(current, component, Self.directoryFlags)
                guard next >= 0 else { throw ExtractionFailure.system(errno) }
                if created {
                    do { try ExtractionQuarantine.apply(quarantine, toDescriptor: next) }
                    catch {
                        close(next)
                        unlinkat(current, component, AT_REMOVEDIR)
                        throw error
                    }
                    createdDirectories.append(url(traversed))
                    createdDirectoryPaths.insert(traversed.joined(separator: "/"))
                }
                close(current)
                current = next
            }
            return current
        } catch {
            close(current)
            throw error
        }
    }

    @discardableResult
    func directory(_ components: [String], explicit: Bool) throws -> ExtractionResult.WrittenItem.Identity {
        // 今回合成した directory だけを明示 entry に昇格できる。既存の属性は奪わない。
        if explicit, !createdDirectoryPaths.contains(components.joined(separator: "/")) {
            let parent = try parentDescriptor(for: Array(components.dropLast()), create: true)
            var info = stat()
            if fstatat(parent, components.last!, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                throw ExtractionFailure.refused(String(localized: "出力先に既存の項目があります。"))
            }
            guard errno == ENOENT else { throw ExtractionFailure.system(errno) }
        }
        let directory = try openDirectory(components, create: true)
        defer { close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0 else { throw ExtractionFailure.system(errno) }
        return ExtractionResult.WrittenItem.Identity(info)
    }

    @discardableResult
    func file(_ components: [String], entry: ArchiveEntry, stream: EntryStream, buffer: inout [UInt8],
              createParents: Bool = true,
              checkCancellation: () throws -> Void) throws -> ExtractionResult.WrittenItem.Identity {
        try createExclusiveFile(components, entry: entry, createParents: createParents, checkCancellation: checkCancellation) { file, allowance in
            try ExtractionService.consume(stream, buffer: &buffer, checkCancellation: checkCancellation) { bytes in
                try budget.writing(bytes.count, on: file, file: &allowance) {
                    try Self.writeAll(file, bytes, checkCancellation: checkCancellation)
                }
                didWrite?(bytes.count)
            }
        }
    }

    /// O_EXCL で 0600 に作り、quarantine → 本文（fill）→ 属性 → 読み取り専用化 → identity 記録の順を守る。
    /// 途中で失敗した出力は defer で unlink し、未検証の payload を公開しない。
    /// `beforeRecordingIdentity` は属性を付けた後、取消し検査と identity 記録の前に呼ぶ（退避物の再照合の位置）。
    private func createExclusiveFile(_ components: [String], entry: ArchiveEntry, createParents: Bool = true,
                                     isStaged: Bool = false, checkCancellation: () throws -> Void,
                                     fill: (Int32, inout ExtractionOutputBudget.File) throws -> Void,
                                     beforeRecordingIdentity: () throws -> Void = {}) throws -> ExtractionResult.WrittenItem.Identity {
        let parent = try parentDescriptor(for: Array(components.dropLast()), create: createParents)
        let leaf = components.last!
        // 同名の既存ファイル、symlink、別 entry は絶対に上書きしない。
        let file = openat(parent, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw ExtractionFailure.system(errno) }
        var complete = false
        defer {
            close(file)
            if !complete { unlinkat(parent, leaf, 0) }
        }
        // 0600 のまま quarantine を先に適用し、CRC 検証完了後だけ既定の mode へ広げる。
        // 属性設定失敗時も未検証 payload を公開しない。宣言サイズで read を止めない。
        try ExtractionQuarantine.apply(quarantine, toDescriptor: file)
        var allowance = try budget.begin(on: file, declared: entry.uncompressedSize ?? 0, isStaged: isStaged)
        try fill(file, &allowance)
        try attributes(entry, descriptor: file)
        // プレビューと外部オープンは所有者の読み取りだけを許す。公開前、同じ fd で適用する。
        if readOnly {
            try ArchiveTemporaryCopy.mark(descriptor: file)
            if fchmod(file, 0o400) != 0 { throw ExtractionFailure.system(errno) }
        }
        try beforeRecordingIdentity()
        try checkCancellation()
        var info = stat()
        guard fstat(file, &info) == 0 else { throw ExtractionFailure.system(errno) }
        if recordsIdentities { identities[components.joined(separator: "/")] = (info.st_dev, info.st_ino) }
        complete = true
        return ExtractionResult.WrittenItem.Identity(info)
    }

    /// EINTR は再試行し、部分書き込みは続きから書く。0 byte の write は EIO として扱う。
    private static func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer, checkCancellation: () throws -> Void) throws {
        var offset = 0
        while offset < bytes.count {
            try checkCancellation()
            let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw ExtractionFailure.system(count == 0 ? EIO : errno) }
            offset += count
        }
    }

    @discardableResult
    func symlink(_ components: [String], target: String, staged: ArchivePendingChanges.PendingAddition? = nil) throws -> ExtractionResult.WrittenItem.Identity {
        guard !target.isEmpty, !target.utf8.contains(0) else {
            throw ExtractionFailure.refused(String(localized: "シンボリックリンクのtargetが空またはNULを含みます。"))
        }
        let parentComponents = Array(components.dropLast())
        let parent = try parentDescriptor(for: parentComponents)
        // target の .. は先に潰さず、既存リンクの解決後に実ディレクトリを辿る。
        // 未作成の a/.. は拒否するため、後続 entry でも解釈を変更できない。
        let targetPath = target.hasPrefix("/") ? target : url(parentComponents).path + "/" + target
        guard let resolved = ExtractionPath.resolvedPath(targetPath, requireExistingParents: true),
              resolved == root.path || ExtractionPath.isInside(URL(fileURLWithPath: resolved), root: root),
              resolved != url(components).path else {
            throw ExtractionFailure.refused(String(localized: "シンボリックリンクのtargetが安全な出力先へ解決されません。"))
        }
        let leaf = components.last!
        guard symlinkat(target, parent, leaf) == 0 else { throw ExtractionFailure.system(errno) }
        do {
            // 大文字小文字など、文字列が違っても同じ inode を指す自己参照を拒否する。
            var linkInfo = stat(), targetInfo = stat()
            guard fstatat(parent, leaf, &linkInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw ExtractionFailure.system(errno)
            }
            if lstat(resolved, &targetInfo) == 0 {
                guard linkInfo.st_dev != targetInfo.st_dev || linkInfo.st_ino != targetInfo.st_ino else {
                    throw ExtractionFailure.refused(String(localized: "シンボリックリンクが自分自身を参照します。"))
                }
            } else if errno != ENOENT { throw ExtractionFailure.system(errno) }
            // symlink の mode/mtime は既存の reader 展開と同じ扱い。staging の生属性を付け足さない。
            if let staged { try staged.stagedStamp.verify() }
            try ExtractionQuarantine.apply(quarantine, to: url(components))
            return ExtractionResult.WrittenItem.Identity(linkInfo)
        }
        catch { unlinkat(parent, leaf, 0); throw error }
    }

    /// 退避物も descriptor 相対の O_EXCL 出力を使う。属性と読み取り専用化は公開前に適用する。
    @discardableResult
    func stagedFile(_ components: [String], entry: ArchiveEntry, addition: ArchivePendingChanges.PendingAddition,
                    buffer: inout [UInt8], checkCancellation: () throws -> Void) throws -> ExtractionResult.WrittenItem.Identity {
        let input = open(addition.stagedURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard input >= 0 else { throw ExtractionFailure.system(errno) }
        defer { close(input) }
        try addition.stagedStamp.verify(descriptor: input)
        return try createExclusiveFile(components, entry: entry, isStaged: true, checkCancellation: checkCancellation, fill: { file, allowance in
            while true {
                try checkCancellation()
                let count = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw ExtractionFailure.system(errno) }
                if count == 0 { break }
                try buffer.withUnsafeBytes { bytes in
                    try budget.writing(count, on: file, file: &allowance) {
                        try Self.writeAll(file, UnsafeRawBufferPointer(rebasing: bytes[..<count]), checkCancellation: checkCancellation)
                    }
                }
                didWrite?(count)
            }
        }, beforeRecordingIdentity: { try addition.stagedStamp.verify(descriptor: input) })
    }

    @discardableResult
    func hardlink(_ components: [String], target: [String]) throws -> ExtractionResult.WrittenItem.Identity {
        let source = try openDirectory(Array(target.dropLast()), create: false)
        defer { close(source) }
        var info = stat()
        guard fstatat(source, target.last!, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw ExtractionFailure.system(errno)
        }
        guard info.isRegularFile,
              let identity = identities[target.joined(separator: "/")],
              info.st_dev == identity.0, info.st_ino == identity.1 else {
            throw ExtractionFailure.refused(String(localized: "hard link targetのinodeが展開時と一致しません。"))
        }
        let parent = try parentDescriptor(for: Array(components.dropLast()))
        guard linkat(source, target.last!, parent, components.last!, 0) == 0 else {
            throw ExtractionFailure.system(errno)
        }
        identities[components.joined(separator: "/")] = identity
        return ExtractionResult.WrittenItem.Identity(info)
    }

    func finishDirectory(_ components: [String], entry: ArchiveEntry,
                         appliesQuarantine: Bool = false) throws {
        let directory = try openDirectory(components, create: false)
        defer { close(directory) }
        if appliesQuarantine { try ExtractionQuarantine.apply(quarantine, toDescriptor: directory) }
        try attributes(entry, descriptor: directory)
    }

    func finishSynthesizedDirectory(_ url: URL) throws {
        let components = Array(url.pathComponents.dropFirst(root.pathComponents.count))
        let directory = try openDirectory(components, create: false)
        defer { close(directory) }
        guard fchmod(directory, 0o777 & ~permissionMask) == 0 else { throw ExtractionFailure.system(errno) }
    }

    private func attributes(_ entry: ArchiveEntry, descriptor: Int32) throws {
        if let date = entry.modificationDate {
            // APFS の Int64 ナノ秒範囲へ飽和し、検証済みの本文を日時だけで捨てない。
            let value = date.timeIntervalSince1970
            let seconds = value.isNaN ? 0 : min(9_223_372_036, max(-9_223_372_036, value))
            var times = [timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
                         timespec(tv_sec: Int(floor(seconds)), tv_nsec: Int((seconds - floor(seconds)) * 1_000_000_000))]
            guard futimens(descriptor, &times) == 0 else { throw ExtractionFailure.system(errno) }
        }
        // 特殊ビットを除去し、格納 mode のない項目にも起動時の umask を反映する。
        // 格納 mode のない readOnly ファイルは、この後に 0400 とするまで 0600 を保つ。
        let mode = entry.posixPermissions.map { mode_t($0 & 0o777) }
            ?? (entry.kind == .directory ? 0o777 : readOnly ? nil : 0o666)
        if let mode, fchmod(descriptor, mode & ~permissionMask) != 0 {
            throw ExtractionFailure.system(errno)
        }
    }
}
