import Darwin
import Foundation
import KaitoKit
import Synchronization

/// staging の中の領域。rawValue はディスク上のディレクトリ名なので、以前の版が残した staging を回復できるよう変えない。
nonisolated enum VolumePublishArea: String, Sendable {
    case work, new, old, abandoned

    /// この領域に置く巻として journal に載っている名前。work に置くのは巻ではなく単一の作業書庫。
    func volumeNames(in record: VolumePublishJournalRecord) -> [String] {
        switch self {
        case .work: [record.workName]
        case .old: record.oldVolumes.map(\.name)
        case .new, .abandoned: record.newVolumes.map(\.name)
        }
    }
}

nonisolated extension VolumePublishDirectory {
    func directory(_ area: VolumePublishArea, create: Bool = false) throws -> VolumePublishDirectory {
        try directory(area.rawValue, create: create)
    }
    func info(_ area: VolumePublishArea) throws -> stat? { try info(area.rawValue) }
}

/// journal に載る名前と予約ディレクトリだけが判定対象。Finder/AppleDouble 等は判定に使わない。
nonisolated struct VolumePublishTransaction: Sendable {
    let parent: VolumePublishDirectory
    let staging: VolumePublishDirectory
    let journal: VolumePublishJournal
    let renamer: VolumeExclusiveRename
    let index: RecoverableWorkIndex
    var record: VolumePublishJournalRecord
    var operations = VolumePublishOperations()
    var stagingLock: VolumePublishLock? = nil
    var isNetworkVolume = false
    var stampsProveContent = false
    /// `validateHashes` が巻を並べて hash する。公開中の取引だけに渡し、journal には残さない。回復は一つずつ計算する。
    var hashesConcurrently = false
    var metadataStore = ArchiveVolumeMetadataStore.shared
    var indexedURL: URL? = nil
    var oldProof: [String: VolumeFileStamp] = [:]
    var newProof: [String: VolumeFileStamp] = [:]

    struct Contents: Sendable {
        let oldAtFinal: [Bool]
        let oldRetired: [Bool]
        let newStaged: [Bool]
        let newAtFinal: [Bool]
        let abandoned: Bool
        let oldDirectoryEmpty: Bool
        let foreignFinal: Set<String>
        var allOld: Bool { zip(oldAtFinal, oldRetired).allSatisfy { $0 || $1 } }
        var allNew: Bool { !newStaged.isEmpty && zip(newStaged, newAtFinal).allSatisfy { $0 || $1 } }
    }

    var forwardNames: Set<String> { Set(record.newVolumes.map(\.name) + [record.nextName]) }
    func forwardObstacles(_ contents: Contents) -> Set<String> { contents.foreignFinal.intersection(forwardNames) }

    func optionalDirectory(_ area: VolumePublishArea) throws -> VolumePublishDirectory? {
        guard let info = try staging.info(area) else { return nil }
        guard info.isDirectory else { throw VolumePublishError.unsafePath(area.rawValue) }
        return try staging.directory(area)
    }
    func oldDirectoryEmpty() throws -> Bool {
        guard let old = try optionalDirectory(.old) else { return true }
        return try record.oldVolumes.allSatisfy { try old.info($0.name) == nil }
    }
    func preparedIsDisposable() throws -> Bool {
        guard record.phase == .prepared, try oldDirectoryEmpty(), try staging.info(.abandoned) == nil else { return false }
        let new = try optionalDirectory(.new)
        for volume in record.newVolumes {
            if try new?.info(volume.name) == nil, try volume.matches(in: parent) { return false }
        }
        return true
    }

    func abandonedIsDisposable() throws -> Bool {
        guard record.phase == .abandoned, try oldDirectoryEmpty(), try staging.info(.new) == nil else { return false }
        guard let abandoned = try optionalDirectory(.abandoned) else { return true }
        return try record.newVolumes.allSatisfy { try abandoned.info($0.name) == nil || $0.matches(in: abandoned) }
    }

    mutating func inspect() throws -> Contents {
        try record.validate(stagingName: staging.url.lastPathComponent)
        try parent.verifyPath(); try staging.verifyPath()
        let old = try optionalDirectory(.old), new = try optionalDirectory(.new)
        let abandoned = try optionalDirectory(.abandoned)
        guard new == nil || abandoned == nil else { throw VolumePublishError.validationFailed }
        var oldFinal: [Bool] = [], retired: [Bool] = []
        for volume in record.oldVolumes {
            var atFinal = try oldMatches(volume, in: parent)
            let atOld = try old.map { try oldMatches(volume, in: $0) } ?? false
            if atFinal && atOld {
                guard let replacement = record.newVolumes.first(where: { $0.name == volume.name }),
                      try newMatches(replacement, in: parent) else { throw VolumePublishError.validationFailed }
                atFinal = false
            }
            oldFinal.append(atFinal); retired.append(atOld)
        }
        let oldNames = Set(zip(record.oldVolumes, oldFinal).filter { $0.1 }.map { $0.0.name })
        var newStaged: [Bool] = [], newFinal: [Bool] = []
        for volume in record.newVolumes {
            let staged = try new.map { try newMatches(volume, in: $0) } ?? false
            let final = try !oldNames.contains(volume.name) && newMatches(volume, in: parent)
            if staged && final { throw VolumePublishError.validationFailed }
            newStaged.append(staged); newFinal.append(final)
        }
        let newNames = Set(zip(record.newVolumes, newFinal).filter { $0.1 }.map { $0.0.name })
        var foreign: Set<String> = []
        let maximum = max(record.oldVolumes.count, record.newVolumes.count)
        let names = Set(record.oldVolumes.map(\.name) + record.newVolumes.map(\.name)
                        + [record.scheme.nextFileName(after: maximum)])
        for name in names where !oldNames.contains(name) && !newNames.contains(name) {
            if try parent.info(name) != nil { foreign.insert(name) }
        }
        return Contents(oldAtFinal: oldFinal, oldRetired: retired, newStaged: newStaged,
                        newAtFinal: newFinal, abandoned: abandoned != nil,
                        oldDirectoryEmpty: try oldDirectoryEmpty(), foreignFinal: foreign)
    }

    mutating func phase(_ value: VolumePublishJournalRecord.Phase) throws {
        record.phase = value
        try journal.write(record)
    }

    func persistMetadata() throws {
        guard let metadata = record.metadata, try VolumePublishFS.usesAppleDouble(parent) else { return }
        let layout = ArchiveVolumeLayout(scheme: record.scheme, volumes: record.newVolumes.map {
            .init(url: parent.url.appendingPathComponent($0.name), length: $0.length)
        }, openedVolumeIndex: 0)
        try metadataStore.save(metadata, layout: layout)
    }
    func persistRestoredMetadata() throws {
        guard let metadata = record.previousMetadata, try VolumePublishFS.usesAppleDouble(parent),
              try record.oldVolumes.allSatisfy({ try $0.matches(in: parent, useHash: record.hashesOldVolumes) }) else { return }
        // FAT/SMB は rename で synthetic inode を変えうる。完全な旧セットを証明できたときだけ鍵を付け直す。
        let layout = ArchiveVolumeLayout(scheme: record.scheme, volumes: record.oldVolumes.map {
            .init(url: parent.url.appendingPathComponent($0.name), length: $0.size)
        }, openedVolumeIndex: 0)
        try metadataStore.save(metadata, layout: layout)
    }
    /// 検証済みの commit / rollback の後、メタデータの保存は任意。quarantine は既に各巻に付いている。
    func persistMetadataWarning(restored: Bool = false) -> String? {
        do {
            if restored { try persistRestoredMetadata() } else { try persistMetadata() }
            return nil
        } catch {
            let message = String(localized: "巻サイズの設定を記録できませんでした。次回開くときに巻サイズを確認してください。")
            NSLog("Volume metadata cache: %@ (%@)", metadataStore.fileURL.path, String(describing: error))
            return message
        }
    }

    mutating func markOldKept() throws {
        guard record.phase == .done, record.keptOldVolumes != true else { return }
        record.keptOldVolumes = true
        try journal.write(record)
    }
    func barrier(_ point: VolumePublishBarrier) throws {
        try parent.sync(full: true)
        operations.didBarrier(point)
    }

    /// S5 の全 hash 照合の証拠。rename 中は inode/size/mtime が変わったものだけ再検査する。
    mutating func proveOldBeforeRetiring() throws {
        for volume in record.oldVolumes {
            guard try volume.matches(in: parent, useHash: record.hashesOldVolumes),
                  let info = try parent.info(volume.name) else { throw VolumePublishError.setChanged }
            if record.hashesOldVolumes { operations.didHash(parent.url.appendingPathComponent(volume.name)) }
            oldProof[volume.name] = VolumeFileStamp(info)
        }
    }
    mutating func oldMatches(_ volume: VolumePublishJournalRecord.OldVolume, in directory: VolumePublishDirectory) throws -> Bool {
        guard let info = try directory.info(volume.name), info.isRegularFile else { return false }
        if oldProof[volume.name] == VolumeFileStamp(info) { return true }
        let matches = try volume.matches(in: directory, useHash: record.hashesOldVolumes)
        if record.hashesOldVolumes { operations.didHash(directory.url.appendingPathComponent(volume.name)) }
        if matches { oldProof[volume.name] = VolumeFileStamp(info) }
        return matches
    }
    mutating func newMatches(_ volume: VolumePublishJournalRecord.NewVolume, in directory: VolumePublishDirectory) throws -> Bool {
        guard let info = try directory.info(volume.name), info.isRegularFile else { return false }
        if newProof[volume.name] == VolumeFileStamp(info) { return true }
        let matches = try volume.matches(in: directory)
        operations.didHash(directory.url.appendingPathComponent(volume.name))
        if matches { newProof[volume.name] = VolumeFileStamp(info) }
        return matches
    }
    mutating func retireOld(hook: (VolumePublishStep) throws -> Void) throws {
        guard record.phase != .done else { throw VolumePublishError.alreadyUsed }
        try phase(.retiring)
        let old = try optionalDirectory(.old)
        let gateRetired: Bool
        if let gate = record.oldVolumes.first, let old { gateRetired = try oldMatches(gate, in: old) }
        else { gateRetired = record.oldVolumes.isEmpty }
        if gateRetired, let gate = record.newVolumes.first, try newMatches(gate, in: parent) {
            let new = try optionalDirectory(.new) ?? staging.directory(.new, create: true)
            try renamer.move(gate.name, from: parent, to: new)
        }
        if let gate = record.oldVolumes.first, let old { try retire(gate, to: old) }
        try barrier(.retiredGate)
        try hook(.s6)
        if let old {
            for i in record.oldVolumes.indices.dropFirst() {
                try retire(record.oldVolumes[i], to: old)
                try hook(.retiredVolume(i))
            }
        }
        try hook(.s7)
    }
    private mutating func retire(_ volume: VolumePublishJournalRecord.OldVolume, to old: VolumePublishDirectory) throws {
        if try oldMatches(volume, in: old) {
            if forwardNames.contains(volume.name), try parent.info(volume.name) != nil {
                guard let replacement = record.newVolumes.first(where: { $0.name == volume.name }),
                      try newMatches(replacement, in: parent),
                      try optionalDirectory(.new)?.info(volume.name) == nil else { throw VolumePublishError.nameOccupied(volume.name) }
            }
            return
        }
        guard try oldMatches(volume, in: parent), let before = try parent.info(volume.name) else { throw VolumePublishError.setChanged }
        let fd = try parent.openFile(volume.name)
        defer { close(fd) }
        var held = stat()
        guard fstat(fd, &held) == 0, VolumePublishFS.sameFile(before, held) else { throw VolumePublishError.setChanged }
        try renamer.move(volume.name, from: parent, to: old)
        // FAT の rename は synthetic inode を変えうる。保持 fd で移動先を照合し、再 hash はしない。
        guard fstat(fd, &held) == 0, let after = try old.info(volume.name), VolumePublishFS.sameFile(held, after),
              held.st_dev == before.st_dev, held.st_size == before.st_size,
              held.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
              held.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
              record.hashesOldVolumes || held.st_ino == before.st_ino else { throw VolumePublishError.setChanged }
        oldProof[volume.name] = VolumeFileStamp(after)
    }
    mutating func placeNew(hook: (VolumePublishStep) throws -> Void) throws -> [String: UInt64] {
        guard record.phase != .done else { throw VolumePublishError.alreadyUsed }
        try phase(.placing)
        let new = try optionalDirectory(.new)
        var inodes: [String: UInt64] = [:]
        for i in record.newVolumes.indices.dropFirst() {
            try place(record.newVolumes[i], from: new, inodes: &inodes)
            try hook(.placedVolume(i))
        }
        try barrier(.placedSiblings)
        try hook(.s8)
        guard let gate = record.newVolumes.first else { throw VolumePublishError.validationFailed }
        try place(gate, from: new, inodes: &inodes)
        try parent.sync(full: true)
        try phase(.placed)
        try hook(.s9)
        return inodes
    }
    private mutating func place(_ volume: VolumePublishJournalRecord.NewVolume, from new: VolumePublishDirectory?,
                               inodes: inout [String: UInt64]) throws {
        if try parent.info(volume.name) == nil {
            guard let new, try newMatches(volume, in: new) else { throw VolumePublishError.contentMismatch(volume.name) }
            try renamer.move(volume.name, from: new, to: parent)
        } else if try !newMatches(volume, in: parent) { throw VolumePublishError.nameOccupied(volume.name) }
        guard let info = try parent.info(volume.name), info.isRegularFile else { throw VolumePublishError.validationFailed }
        inodes[volume.name] = info.st_ino
    }

    /// 一つの巻の大きさと全文 hash を照合し、その直後に証拠にする stat を採る。
    private func prove(_ volume: VolumePublishJournalRecord.NewVolume, in directory: VolumePublishDirectory) throws -> stat {
        guard try volume.matches(in: directory), let info = try directory.info(volume.name) else { throw VolumePublishError.contentMismatch(volume.name) }
        operations.didProve(directory.url.appendingPathComponent(volume.name))
        return info
    }
    /// 全巻の `prove` を並べて実行し、巻の番号順に結果を返す。幅は concurrentPerform が機械に合わせ、呼び出した thread も加わる。
    /// 失敗した巻より番号の大きい巻は省いてよい。省いた巻は nil で、番号順に結果を見る `validateHashes` は手前の失敗で止まる。
    private func proveConcurrently(in directory: VolumePublishDirectory) -> [Result<stat, any Error>?] {
        struct State { var results: [Result<stat, any Error>?]; var firstFailure = Int.max }
        let volumes = record.newVolumes
        let state = Mutex(State(results: .init(repeating: nil, count: volumes.count)))
        DispatchQueue.concurrentPerform(iterations: volumes.count) { index in
            guard state.withLock({ index < $0.firstFailure }) else { return }
            let result = Result { try prove(volumes[index], in: directory) }
            state.withLock {
                $0.results[index] = result
                if case .failure = result { $0.firstFailure = min($0.firstFailure, index) }
            }
        }
        return state.withLock { $0.results }
    }
    mutating func validateHashes(in directory: VolumePublishDirectory, inodes: [String: UInt64]? = nil) throws {
        try record.validate(stagingName: staging.url.lastPathComponent)
        guard !record.newVolumes.isEmpty else { throw VolumePublishError.validationFailed }
        try directory.verifyPath()
        try directory.requireAbsent(record.nextName)
        var identityChanged = false
        let volumes = record.newVolumes
        let proven = hashesConcurrently && volumes.count > 1 ? proveConcurrently(in: directory) : .init(repeating: nil, count: volumes.count)
        // 並べた結果も番号順に反映する。証拠の stat は採り直さない。採り直すと、hash した後の書き込みまで証明済みになる。
        for (volume, result) in zip(volumes, proven) {
            let info = try result?.get() ?? prove(volume, in: directory)
            if let inodes, inodes[volume.name] != info.st_ino { identityChanged = true }
            operations.didHash(directory.url.appendingPathComponent(volume.name))
            newProof[volume.name] = VolumeFileStamp(info)
        }
        try directory.requireAbsent(record.nextName) // 非協調の writer が hash の間に次巻を足したかもしれない。
        if identityChanged {
            throw VolumePublishError.publishedVerificationPending(staging: staging.url,
                diagnostic: "Published and verified by hash; placed inode changed")
        }
    }
    mutating func recheckStamps(in directory: VolumePublishDirectory, beforeProof: [String: VolumeFileStamp],
                               inodes: [String: UInt64]? = nil) throws {
        try record.validate(stagingName: staging.url.lastPathComponent)
        try directory.verifyPath()
        try directory.requireAbsent(record.nextName)
        for volume in record.newVolumes {
            // hash の最終 path 検査と証拠の stat の間も、mtime 等の変化は全文で照合し直す。
            guard let info = try directory.info(volume.name), info.isRegularFile,
                  info.st_size == volume.length, beforeProof[volume.name] == newProof[volume.name],
                  newProof[volume.name] == VolumeFileStamp(info),
                  inodes == nil || inodes?[volume.name] == info.st_ino else {
                try validateHashes(in: directory, inodes: inodes)
                return
            }
            operations.didRecheckStamps(directory.url.appendingPathComponent(volume.name))
        }
        try directory.requireAbsent(record.nextName)
    }
    mutating func validateNew(in directory: VolumePublishDirectory, inodes: [String: UInt64]? = nil,
                             options: ReaderOptions = .kaitoFinder(), validation: (@Sendable (ArchiveReader) throws -> Void)? = nil) throws {
        var beforeProof: [String: VolumeFileStamp] = [:]
        try ArchiveStageDiagnostics.measure(directory.url != parent.url ? .splitStagedProof : .splitPlacedProof) {
            if stampsProveContent, validation != nil {
                // 採取できない巻は近道を使わず、従来の全文 hash に判定を任せる。
                for volume in record.newVolumes {
                    if let info = try? directory.info(volume.name) { beforeProof[volume.name] = VolumeFileStamp(info) }
                }
            }
            try validateHashes(in: directory, inodes: inodes)
        }
        do {
            #if DEBUG
            let span = ArchiveStageDiagnostics.begin(directory.url != parent.url ? .splitStagedReader : .splitPlacedReader)
            defer { span?.end() }
            #endif
            let reader = try operations.openReader(directory.url.appendingPathComponent(record.newGate), options)
            if record.newVolumes.count == 1 {
                guard reader.volumeSet == nil else { throw VolumePublishError.validationFailed }
            } else {
                guard let set = reader.volumeSet, set.volumes.count == record.newVolumes.count, set.scheme == record.scheme else { throw VolumePublishError.validationFailed }
                for (actual, wanted) in zip(set.volumes, record.newVolumes) {
                    guard actual.url.lastPathComponent == wanted.name, actual.length == wanted.length,
                          let info = try directory.info(wanted.name), actual.inode == info.st_ino,
                          inodes == nil || inodes?[wanted.name] == actual.inode else { throw VolumePublishError.validationFailed }
                }
            }
            try validation?(reader)
        } catch is CancellationError where directory.url != parent.url {
            // 公開前の取消しは再 hash や保存失敗への変換をせず、そのまま返す。
            throw CancellationError()
        } catch {
            // reader の失敗は byte の破損と別。hash が一致する新セットを後退させない。
            try validateHashes(in: directory, inodes: inodes)
            if directory.url == parent.url {
                throw VolumePublishError.publishedReaderFailed(staging: staging.url,
                    diagnostic: "Published and verified by hash; reader failed: \(error)")
            }
            throw VolumePublishError.stagedReaderFailed(String(describing: error))
        }
        if validation != nil {
            try ArchiveStageDiagnostics.measure(directory.url != parent.url ? .splitStagedRecheck : .splitPlacedRecheck) {
                if stampsProveContent { try recheckStamps(in: directory, beforeProof: beforeProof, inodes: inodes) }
                else { try validateHashes(in: directory, inodes: inodes) }
            }
        }
        try directory.requireAbsent(record.nextName)
    }

    mutating func rollback(allowLiveMoves: Bool = true) throws {
        guard record.phase != .done else { throw VolumePublishError.alreadyUsed }
        if try staging.info(.abandoned) == nil {
            if try staging.info(.new) != nil {
                try renamer.move(VolumePublishArea.new.rawValue, from: staging, to: staging,
                                 as: VolumePublishArea.abandoned.rawValue, verifyPaths: false)
            } else { _ = try staging.directory(.abandoned, create: true); try staging.sync() }
        }
        let abandoned = try staging.directory(.abandoned), old = try optionalDirectory(.old)
        var failure: (any Error)?
        // foreign gate でも停止せず、証明できる新巻をすべて先に引き戻す。
        for (i, volume) in record.newVolumes.enumerated() {
            do {
                let original = record.oldVolumes.first { $0.name == volume.name }
                let backedUp = try original.map { original in try old.map { try original.matches(in: $0, useHash: record.hashesOldVolumes) } ?? false } ?? false
                let isOld = try original?.matches(in: parent, useHash: record.hashesOldVolumes) ?? false
                if !isOld || backedUp, try volume.matches(in: parent) {
                    guard allowLiveMoves else { throw VolumePublishError.setChanged }
                    try renamer.move(volume.name, from: parent, to: abandoned, verifyPaths: false)
                }
            } catch {
                if i == 0 { throw error }
                if failure == nil { failure = error }
            }
            if i == 0 { try barrier(.withdrawnGate) }
        }
        if let failure { throw failure }
        if !allowLiveMoves {
            guard try oldDirectoryEmpty() else { throw VolumePublishError.setChanged }
        }
        try phase(.abandoned)
        if allowLiveMoves { try restoreOld() }
    }
    private mutating func restoreOld() throws {
        // 何も退避していなければ戻す義務は無い。公開中の名前が別に変わっていても同じ。
        if try oldDirectoryEmpty() { return }
        let old = try optionalDirectory(.old)
        if let gate = record.oldVolumes.first, try gate.matches(in: parent, useHash: record.hashesOldVolumes),
           try !record.oldVolumes.allSatisfy({ try $0.matches(in: parent, useHash: record.hashesOldVolumes) }) {
            guard let old else { throw VolumePublishError.setChanged }
            try renamer.move(gate.name, from: parent, to: old, verifyPaths: false)
            try barrier(.withdrawnGate)
        }
        // 新巻の引き戻しを済ませてから旧名の占有を判定する。foreign gate に旧兄弟も繋がない。
        for volume in record.oldVolumes {
            if try parent.info(volume.name) != nil, try !volume.matches(in: parent, useHash: record.hashesOldVolumes) {
                throw VolumePublishError.nameOccupied(volume.name)
            }
        }
        if !record.oldVolumes.isEmpty {
            try parent.requireAbsent(record.scheme.nextFileName(after: record.oldVolumes.count))
        }
        for volume in record.oldVolumes.dropFirst() { try restore(volume, from: old) }
        // 次の旧巻名は gate を戻す前に確認。離れた new-only の foreign 名には触れない。
        if !record.oldVolumes.isEmpty {
            try parent.requireAbsent(record.scheme.nextFileName(after: record.oldVolumes.count))
        }
        try barrier(.restoredSiblings)
        guard try record.oldVolumes.dropFirst().allSatisfy({ try $0.matches(in: parent, useHash: record.hashesOldVolumes) }) else {
            throw VolumePublishError.setChanged
        }
        if let gate = record.oldVolumes.first { try restore(gate, from: old) }
        for volume in record.oldVolumes {
            guard try volume.matches(in: parent, useHash: record.hashesOldVolumes) else { throw VolumePublishError.setChanged }
        }
        try barrier(.restoredOld)
    }
    private func restore(_ volume: VolumePublishJournalRecord.OldVolume, from old: VolumePublishDirectory?) throws {
        if try volume.matches(in: parent, useHash: record.hashesOldVolumes) { return }
        guard let old, try volume.matches(in: old, useHash: record.hashesOldVolumes) else { throw VolumePublishError.setChanged }
        try renamer.move(volume.name, from: old, to: parent, verifyPaths: false)
    }

    /// 保存時モードの置き換えは Trash を使う。取り消せないと確認した編集は、証明済みの旧データを直接除去する。
    func dispose(_ area: VolumePublishArea, allowRemoval: Bool = true) throws -> VolumeDisposal {
        guard let directory = try optionalDirectory(area) else { return .none }
        func volumesAreProven() throws -> Bool {
            if area == .old {
                return try record.phase == .done && record.oldVolumes.allSatisfy {
                    try directory.info($0.name) == nil || $0.matches(in: directory, useHash: record.hashesOldVolumes)
                }
            }
            return try record.phase == .abandoned && record.newVolumes.allSatisfy {
                try directory.info($0.name) == nil || $0.matches(in: directory)
            }
        }
        if area == .old, try !volumesAreProven() { return .kept(directory.url) }
        try directory.verifyPath()
        if try area.volumeNames(in: record).allSatisfy({ try directory.info($0) == nil }) {
            try VolumePublishRemoval.remove(area.rawValue, from: staging, operations: operations)
            try staging.sync()
            return .none
        }
        func removeProvenVolumes() throws -> VolumeDisposal {
            try directory.verifyPath()
            // Trash が失敗するまでの間にも変更されうるので、unlink の直前に証拠を更新する。
            guard allowRemoval, try volumesAreProven() else { return .kept(directory.url) }
            if area == .old {
                // durable な done は、公開中の巻が今も残っている証拠にはならない。
                var proof = self
                do {
                    try ArchiveStageDiagnostics.measure(.splitDisposeProof) { try proof.validateHashes(in: parent) }
                }
                catch { return .kept(directory.url) }
            }
            do { try VolumePublishRemoval.remove(area.rawValue, from: staging, operations: operations) }
            catch is SimulatedCrash { throw SimulatedCrash() }
            catch { return .kept(directory.url) }
            try staging.sync(full: true)
            return .removed
        }
        if area == .old, record.oldVolumeDisposal == .remove { return try removeProvenVolumes() }
        let trashed: URL
        do { trashed = try operations.trash(directory.url) }
        catch { return try removeProvenVolumes() }
        try staging.sync(full: true)
        return .trashed(trashed)
    }
    func discardPrepared() throws -> VolumeDisposal {
        // 呼び出し元が pre-S5 または prepared の無移動を証明した領域。旧巻の変更は無関係。
        let ownership = try stagingLock ?? VolumePublishLock.stagingLock(staging.url.lastPathComponent, directory: index.stagingLocksURL)
        defer { withExtendedLifetime(ownership) {} }
        try discardStaging()
        try parent.sync(full: true)
        try index.removeCompleted(indexedURL ?? staging.url)
        try ownership.removeIfResolved(staging.url.lastPathComponent, parent: parent, index: index)
        return .removed
    }
    func removeEmptyStaging(hook: (VolumePublishStep) throws -> Void = { _ in }) throws {
        let ownership = try stagingLock ?? VolumePublishLock.stagingLock(staging.url.lastPathComponent, directory: index.stagingLocksURL)
        defer { withExtendedLifetime(ownership) {} }
        for area in [VolumePublishArea.old, .new, .abandoned] {
            if let directory = try optionalDirectory(area) {
                guard try area.volumeNames(in: record).allSatisfy({ try directory.info($0) == nil }) else { throw VolumePublishError.unsafePath(directory.url.path) }
            }
        }
        if let work = try optionalDirectory(.work), let info = try work.info(record.workName) {
            guard info.isRegularFile, info.st_size == 0, info.st_nlink == 1 else { throw VolumePublishError.unsafePath(record.workName) }
        }
        try staging.verifyPath(); try journal.verifyPath(staging)
        try index.authorizeCleanup(indexedURL ?? staging.url)
        try discardStaging()
        try parent.sync(full: true)
        try hook(.stagingRemoved)
        try index.removeCompleted(indexedURL ?? staging.url)
        try hook(.indexRemoved)
        try ownership.removeIfResolved(staging.url.lastPathComponent, parent: parent, index: index)
    }

    private func discardStaging() throws {
        try journal.verifyPath(staging)
        journal.release() // SMB は開いている journal を含むディレクトリの rename を拒むことがある。
        try VolumePublishRemoval.discard(staging, parent: parent, operations: operations, isNetworkVolume: isNetworkVolume)
    }
}
