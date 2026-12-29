import CryptoKit
import Darwin
import Foundation
import KaitoKit

/// 出力の名前・予定表・公開先に依存しない入力セット。置き換え（`ArchiveSession.savePendingSplit`）では
/// `VolumeSetPublication.input` が journal の旧巻記録から作り、別名保存と新規作成では `ArchiveSplitWorkProducer.produce(existing:…)` が作る。
nonisolated struct ArchiveVolumeInput: Sendable {
    let layout: ArchiveVolumeLayout
    let expected: ArchiveSetIdentity
    let oldVolumes: [VolumePublishJournalRecord.OldVolume]
    let usesHashes: Bool

    init(layout: ArchiveVolumeLayout, expected: ArchiveSetIdentity) throws {
        let layout = try layout.publicationLayout()
        self.layout = layout; self.expected = expected; usesHashes = false
        // 別名保存には hash すべき rollback の基準が無い。fd を照合しながら一度だけ読む、変わらない snapshot を取る。
        oldVolumes = expected.volumes.map { .init($0, sha256: nil) }
        try verify(nil, requiresAssembledSet: false)
    }

    init(layout: ArchiveVolumeLayout, expected: ArchiveSetIdentity,
         oldVolumes: [VolumePublishJournalRecord.OldVolume], usesHashes: Bool) {
        self.layout = layout; self.expected = expected; self.oldVolumes = oldVolumes; self.usesHashes = usesHashes
    }

    /// rewriter が URL から組み立てたセットが入力と同じことを確かめる。組み立てたセットが無くてよいのは、一巻だけの入力のとき。
    static func verifyAssembledSet(_ set: ArchiveVolumeSet?, matches expected: ArchiveSetIdentity) throws {
        if let set {
            guard ArchiveSetIdentity(volumeSet: set) == expected else { throw VolumePublishError.setChanged }
        } else if expected.volumes.count != 1 { throw VolumePublishError.setChanged }
    }

    func verify(_ set: ArchiveVolumeSet?, requiresAssembledSet: Bool = true,
                checkCancellation: () throws -> Void = {}, hashes: Bool = true) throws {
        try checkCancellation()
        if set != nil || requiresAssembledSet { try Self.verifyAssembledSet(set, matches: expected) }
        guard try ArchiveSetIdentity.capture(layout: layout) == expected else { throw VolumePublishError.setChanged }
        let parent = try VolumePublishDirectory(layout.gateURL.deletingLastPathComponent())
        for volume in oldVolumes {
            guard try volume.matches(in: parent, useHash: hashes && usesHashes, checkCancellation: checkCancellation) else { throw VolumePublishError.setChanged }
        }
    }

    /// 各巻の前後で fd とパスを照合しながら流し込む。差し替えられた symlink は辿らない。
    func copy(to workURL: URL, progress: Progress, didRead: (Int) -> Void = { _ in }) throws {
        #if DEBUG
        let span = ArchiveStageDiagnostics.begin(.splitInputCopy)
        defer { span?.end() }
        #endif
        func checkCancellation() throws { try ArchiveImportPlan.checkCancellation(progress) }
        try verify(nil, requiresAssembledSet: false, checkCancellation: checkCancellation, hashes: false)
        let parent = try VolumePublishDirectory(layout.gateURL.deletingLastPathComponent())
        let work = try VolumePublishDirectory(VolumePublishFS.canonicalParent(of: workURL))
        let output = try work.openFile(workURL.lastPathComponent, flags: O_WRONLY | O_CREAT | O_EXCL)
        defer { close(output) }
        let buffer = VolumePublishFS.allocateChunkBuffer()
        defer { buffer.deallocate() }
        var offset: UInt64 = 0
        for volume in oldVolumes {
            try checkCancellation()
            guard try volume.matches(in: parent, useHash: false) else { throw VolumePublishError.setChanged }
            let fd = try parent.openFile(volume.name)
            defer { close(fd) }
            var before = stat(), after = stat()
            guard fstat(fd, &before) == 0, let path = try parent.info(volume.name),
                  VolumePublishFS.sameFile(before, path) else { throw VolumePublishError.setChanged }
            // hash と比べない入力でも、fd・path・stamp の前後の照合は必ず残す。
            var hash: SHA256? = usesHashes ? SHA256() : nil
            #if DEBUG
            if usesHashes { ArchiveTestCounters.splitInputHashes.get()?.increment() }
            #endif
            try VolumePublishFS.forEachChunk(fd, offset: 0, length: volume.size, buffer: buffer,
                                             checkCancellation: checkCancellation) { chunk, position in
                hash?.update(bufferPointer: chunk)
                try VolumePublishFS.write(output, bytes: chunk, offset: offset + position)
                didRead(chunk.count)
            }
            try checkCancellation()
            let digest = hash.map { VolumePublishFS.hex($0.finalize()) }
            guard !usesHashes || digest == volume.sha256,
                  fstat(fd, &after) == 0, VolumeFileStamp(before) == VolumeFileStamp(after),
                  let pathAfter = try parent.info(volume.name),
                  VolumeFileStamp(after) == VolumeFileStamp(pathAfter),
                  try volume.matches(in: parent, useHash: false) else { throw VolumePublishError.setChanged }
            offset += volume.size
        }
        try verify(nil, requiresAssembledSet: false, checkCancellation: checkCancellation, hashes: false)
        try VolumePublishFS.sync(output)
    }
}
