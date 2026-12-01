import AppKit
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// Finder などで開いている書庫が名称変更・移動されたときの追従を、ArchiveDocument と ArchiveSession で確かめる。
/// 変更の入口が追従中に二重に走らないこと、通知が予約の最中に届いても終了後に追従すること、
/// NSDocument の fileURL が古い間に別のファイルへ差し替えないことを見る。
nonisolated final class ArchiveDocumentMoveFollowTests: XCTestCase {
    @MainActor private func document(_ behavior: ArchivePreferences.SaveBehavior)
        throws -> (ArchiveTestDirectory, ArchiveDocument, URL) {
        let directory = try ArchiveTestDirectory()
        let archive = directory.url.appendingPathComponent("original.zip")
        let writer = try ArchiveWriter.create(url: archive, format: .zip)
        try writer.add(data: Data("first".utf8), as: "a.txt")
        try writer.finish()
        let defaults = try ArchivePreferencesTestDefaults()
        let store = ArchivePreferencesStore(defaults: defaults.defaults)
        store.preferences.saveBehavior = behavior
        let document = ArchiveDocument(undoStack: ArchiveUndoStack(), preferencesStore: store)
        try document.read(from: archive, ofType: "public.zip-archive")
        document.fileURL = archive
        closeDocumentAfterTest(document, controller: nil, retaining: (directory, defaults))
        return (directory, document, archive)
    }

    private func names(_ archive: URL) throws -> [String] {
        try ArchiveReader.open(url: archive).entries.map(\.name)
    }

    @MainActor func testMutationClaimsInFlightGuardBeforeFollowingMovedArchive() async throws {
        let (directory, document, archive) = try document(.immediate)
        let session = try XCTUnwrap(document.session)
        let moved = directory.url.appendingPathComponent("moved.zip")
        try FileManager.default.moveItem(at: archive, to: moved)
        // 移動の通知が届く前に、NSDocument の fileURL だけが移動先を指している。
        document.fileURL = moved
        let gate = AsyncGate(), follows = Mutex(0)
        document.willFollowDeferredMoveForTesting = {
            let first = follows.withLock { count in
                count += 1
                return count == 1
            }
            if first { await gate.waitIgnoringCancellation() }
        }
        let first = Task { try await document.createFolder(in: "", baseName: "first", progress: Progress()) }
        try await waitUntil("最初の変更が移動先への追従に入ること") { follows.withLock { $0 } == 1 }
        // 追従を待つ間も変更中として扱い、取り消しと二つ目の変更を締め出す。
        XCTAssertTrue(document.hasWorkInFlight)
        XCTAssertEqual((document.undoManager as? ArchiveUndoManager)?.isSuspended, true)
        do {
            _ = try await document.createFolder(in: "", baseName: "second", progress: Progress())
            XCTFail("追従中の二つ目の変更は断る")
        } catch ExtractionFailure.refused(let reason) {
            XCTAssertEqual(reason, String(localized: "アーカイブを変更しています。"))
        }
        XCTAssertEqual(follows.withLock { $0 }, 1, "断った変更は追従に進まない")
        await gate.release()
        let result = try await first.value
        XCTAssertFalse(result.addedPaths.isEmpty)
        XCTAssertEqual(session.sourceURL, moved)
        let entries = try names(moved)
        XCTAssertTrue(entries.contains { $0.hasPrefix("first") }, "\(entries)")
        XCTAssertFalse(entries.contains { $0.hasPrefix("second") }, "\(entries)")
        XCTAssertFalse(document.hasWorkInFlight)
    }

    @MainActor func testStaleFileURLAfterFollowedMoveKeepsSessionAndNeverSwapsInAnotherFile() async throws {
        let (directory, document, archive) = try document(.immediate)
        let session = try XCTUnwrap(document.session)
        let moved = directory.url.appendingPathComponent("moved.zip")
        try FileManager.default.moveItem(at: archive, to: moved)
        // presentedItemDidMove と同じく、通知された移動先を直接渡して追従させる。
        try await document.synchronizeDeferredLocation(to: moved)
        XCTAssertEqual(session.sourceURL, moved)
        // NSDocument が fileURL を更新する前に、元の場所へ別の書庫が現れる。
        let impostor = try ArchiveWriter.create(url: archive, format: .zip)
        try impostor.add(data: Data("other".utf8), as: "other.txt")
        try impostor.finish()
        let impostorBytes = try Data(contentsOf: archive)
        document.fileURL = archive
        try await document.synchronizeDeferredLocation()
        XCTAssertEqual(session.sourceURL, moved, "古い fileURL へ戻らず、別のファイルにも差し替えない")
        let created = try await document.createFolder(in: "", baseName: "after-move", progress: Progress())
        XCTAssertFalse(created.addedPaths.isEmpty)
        XCTAssertTrue(try names(moved).contains { $0.hasPrefix("after-move") })
        XCTAssertEqual(try Data(contentsOf: archive), impostorBytes)
        // 記録した場所の書庫も変わっていれば、追従済みとはみなさず外部の変更として断る。
        let handle = try FileHandle(forWritingTo: moved)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        do {
            try await document.synchronizeDeferredLocation()
            XCTFail("移動先も元の場所も記録と違えば追従しない")
        } catch {
            XCTAssertEqual(error as? ArchiveEditError, .archiveChanged)
        }
        XCTAssertEqual(session.sourceURL, moved)
        XCTAssertEqual(try Data(contentsOf: archive), impostorBytes)
    }

    @MainActor func testMoveReportedDuringReservationIsFollowedWhenReservationEnds() async throws {
        let (directory, document, archive) = try document(.onSave)
        await document.waitForDeferredPreparationForTesting()
        let session = try XCTUnwrap(document.session)
        let incoming = directory.url.appendingPathComponent("incoming", isDirectory: true)
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: false)
        let source = incoming.appendingPathComponent("a.txt")
        try Data("incoming".utf8).write(to: source)
        let moved = directory.url.appendingPathComponent("renamed.zip")
        var asked = 0
        let result = try await document.append(urls: [source], to: "", progress: Progress(), resolveConflict: { _ in
            asked += 1
            // 同じ inode の別名を移動先にする。予約の照合を保ったまま、通知だけを予約の最中に届ける。
            XCTAssertEqual(link(archive.path, moved.path), 0)
            await document.noteReportedMove(to: moved)
            XCTAssertEqual(session.sourceURL, archive, "予約の最中は追従しない")
            return .init(choice: .skip)
        })
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(result.addedPaths.isEmpty)
        // 予約が終わった時点で、捨てずに残した移動先へ追従する。
        try await waitUntil("予約の終了後に移動先へ追従すること") { session.sourceURL == moved }
        try await session.verifyDeferredIdentity()
    }

    @MainActor func testWindowBecomingKeyRetriesAReportedMoveThatCouldNotBeFollowedYet() async throws {
        let (directory, document, archive) = try document(.immediate)
        let session = try XCTUnwrap(document.session)
        let moved = directory.url.appendingPathComponent("renamed.zip")
        // 元の場所にも移動先にも書庫が見えない間に届いた通知の追従は失敗し、移動先を残しておく。
        let inFlight = directory.url.appendingPathComponent(".in-flight.zip")
        try FileManager.default.moveItem(at: archive, to: inFlight)
        await document.noteReportedMove(to: moved)
        XCTAssertEqual(session.sourceURL, archive)
        XCTAssertEqual(document.reportedMoveURLForTesting, moved)
        try FileManager.default.moveItem(at: inFlight, to: moved)
        // 即時モードでも、ウインドウが key になった時点で追従をやり直す。
        document.archiveWindowDidBecomeKey()
        try await waitUntil("key になった時点で移動先へ追従すること") { session.sourceURL == moved }
        try await waitUntil("追従した移動の記録を消すこと") { document.reportedMoveURLForTesting == nil }
    }

    @MainActor func testReportedMoveNeverFollowsADifferentFile() async throws {
        let (directory, document, archive) = try document(.immediate)
        let session = try XCTUnwrap(document.session)
        // 通知された場所にあるのが別の書庫なら、名前が届いても差し替えない。
        let other = directory.url.appendingPathComponent("other.zip")
        let writer = try ArchiveWriter.create(url: other, format: .zip)
        try writer.add(data: Data("other".utf8), as: "other.txt")
        try writer.finish()
        await document.noteReportedMove(to: other)
        XCTAssertEqual(session.sourceURL, archive)
        // 元の場所の書庫が同じ内容のまま残るので、追従できないことが確定する。以後はやり直さない。
        XCTAssertNil(document.reportedMoveURLForTesting)
        document.archiveWindowDidBecomeKey()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(session.sourceURL, archive)
        XCTAssertEqual(try names(archive), ["a.txt"])
    }
}
