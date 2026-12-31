import Darwin
import Foundation
import GyoshukuKit
import KaitoKit

nonisolated struct ArchiveImportPlan: Sendable {
    struct Options: Sendable, Equatable {
        var excludesDSStore = true
        var excludesHiddenFiles = false
        var excludesStagingFiles = false

        func excludes(_ url: URL) -> Bool { excludes(name: url.lastPathComponent) }

        func excludes(name: String) -> Bool {
            (excludesStagingFiles && name.hasPrefix(WorkAreaName.commonPrefix))
                || (excludesDSStore && name == ".DS_Store")
                || (excludesHiddenFiles && EntryNode.isHiddenName(name))
        }
    }
    struct Item: Sendable {
        let url: URL
        let path: String
        let isDirectory: Bool
        var byteCount: UInt64 = 0

        /// 走査した種類と byte 数を保ったまま、追加先フォルダの下のパスへ付け替える。
        func rebased(under folder: String) -> Self {
            folder.isEmpty ? self : Self(url: url, path: folder + "/" + path, isDirectory: isDirectory, byteCount: byteCount)
        }

        /// 一括追加に渡す形。フォルダは中身を読ませず、日時を指定しない空の directory にする。
        var addition: ArchiveAddition {
            ArchiveAddition(path: path, source: isDirectory ? .directory(modificationDate: nil) : .contents(of: url))
        }
    }
    struct Failure: Sendable {
        let name: String
        let reason: String
    }
    var items: [Item] = []
    var failures: [Failure] = []
    var replacingEntries: [Int] = []
    var expectedEntries: [ArchiveEntry]? = nil
    var sourceStamps: [ArchiveImportSourceStamp] = []

    static func path(_ raw: String, format: GyoshukuKit.ArchiveFormat = .zip) throws -> String {
        let parts = ArchivePath.components(raw, omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              !raw.utf8.contains(0),
              format.allowsColonsAndBackslashes || (!raw.utf8.contains(92) && !raw.utf8.contains(58)) else {
            throw ExtractionFailure.refused(String(localized: "安全でない追加先パスです: \(raw)。"))
        }
        return ArchivePath.precomposed(raw)
    }

    /// `recordsSourceStamps` は、確認を挟む追加だけが使う。走査時の stat から `items` と同じ順の `sourceStamps` を作る。
    /// 既定では空のままにし、確認のない追加に照合を増やさない。
    static func build(urls: [URL], folder: String, existing: [ArchiveEntry], progress: Progress,
                      options: Options = Options(), format: GyoshukuKit.ArchiveFormat = .zip,
                      occupancy cached: ArchivePathOccupancy.Overlay? = nil, recordsSourceStamps: Bool = false) throws -> Self {
        let target = folder.isEmpty ? "" : try path(folder, format: format)
        var occupied = Set<String>(), files = Set<String>()
        for entry in cached == nil ? existing : [] {
            let raw = entry.pathComponents.drop(while: { $0 == "." }).joined(separator: "/")
            guard let key = try? path(raw, format: format) else { continue }
            occupied.insert(key)
            if entry.kind != .directory { files.insert(key) }
            var parts = ArchivePath.components(key)
            while parts.count > 1 { parts.removeLast(); occupied.insert(parts.joined(separator: "/")) }
        }
        if !target.isEmpty {
            let parts = ArchivePath.components(target)
            let ancestors = (1...parts.count).map { parts.prefix($0).joined(separator: "/") }
            guard cached?.isFolder(target) ?? (occupied.contains(target) && !ancestors.contains(where: files.contains)) else {
                throw ExtractionFailure.refused(String(localized: "追加先フォルダが見つからないか、ファイルと衝突しています: \(target)。"))
            }
        }
        var plan = Self(expectedEntries: existing)
        for url in urls {
            try checkCancellation(progress)
            if options.excludes(url) { continue }
            do {
                guard url.isFileURL else { throw ExtractionFailure.refused(String(localized: "追加元はfile URLが必要です。")) }
                let leaf = try path(url.lastPathComponent, format: format)
                let rootPath = target.isEmpty ? leaf : target + "/" + leaf
                // 仮想フォルダとの衝突も拒否する。フォルダの暗黙の併合は行わない。
                guard !occupied.contains(rootPath), cached?.containsSubtree(at: rootPath) != true else {
                    throw ExtractionFailure.refused(String(localized: "同じ名前の項目が既にあります: \(rootPath)。"))
                }
                var pending = [(url, rootPath)], batch: [Item] = [], names = Set<String>()
                var stamps: [ArchiveImportSourceStamp] = []
                while let (source, name) = pending.popLast() {
                    try checkCancellation(progress)
                    let key = try path(name, format: format)
                    guard names.insert(key).inserted, !occupied.contains(key), cached?.containsSubtree(at: key) != true else {
                        throw ExtractionFailure.refused(String(localized: "同じ名前の項目が既にあります: \(key)。"))
                    }
                    var info = stat()
                    guard lstat(source.path, &info) == 0 else { throw ExtractionFailure.system(errno) }
                    let kind = info.st_mode & S_IFMT
                    guard kind == S_IFREG || kind == S_IFDIR || kind == S_IFLNK else {
                        throw ExtractionFailure.refused(String(localized: "この種類のファイルは追加できません: \(source.lastPathComponent)。"))
                    }
                    batch.append(Item(url: source, path: key, isDirectory: kind == S_IFDIR,
                                      byteCount: kind == S_IFREG ? UInt64(max(0, info.st_size)) : 0))
                    if recordsSourceStamps { stamps.append(ArchiveImportSourceStamp(source, info: info)) }
                    // リンクを再帰しない。writer が lstat でリンク自体を保存する。
                    if kind == S_IFDIR {
                        let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
                            .map { (url: $0, name: $0.lastPathComponent) }
                            .filter { !options.excludes(name: $0.name) }
                            .sorted { $0.name < $1.name }
                        pending.append(contentsOf: children.reversed().map { ($0.url, key + "/" + $0.name) })
                    }
                }
                occupied.formUnion(names)
                plan.items.append(contentsOf: batch)
                plan.sourceStamps.append(contentsOf: stamps)
            } catch is CancellationError { throw CancellationError() }
            catch { plan.failures.append(Failure(name: url.lastPathComponent, reason: ArchiveErrorText.describe(error))) }
        }
        // 衝突などの事前検査は全項目を報告するが、一つでも失敗なら原本を一切変えない。
        return plan
    }

    static func checkCancellation(_ progress: Progress) throws { try progress.checkCancellation() }
}
