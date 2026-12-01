import Darwin
import Foundation
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

nonisolated final class ExtractionOutputBudgetTests: XCTestCase {
    func testConcurrentWritesShareVolumeHeadroomAndUseCurrentFreeSpace() throws {
        let dir = try ArchiveTestDirectory()
        let fd = open(dir.url.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd); withExtendedLifetime(dir) {} }
        let free = Mutex<UInt64>(100)
        let budget = ExtractionOutputBudget(archiveLimit: 500, available: { _ in free.withLock { $0 } }, maximum: { _ in nil })
        XCTAssertEqual(try budget.usableCapacity(on: fd), 95)
        var first = try budget.begin(on: fd, declared: 95, isStaged: false)
        var second = try budget.begin(on: fd, declared: 0, isStaged: false)
        XCTAssertThrowsError(try budget.begin(on: fd, declared: 96, isStaged: false))
        try budget.writing(80, on: fd, file: &first) {
            XCTAssertThrowsError(try budget.writing(16, on: fd, file: &second) {})
            try budget.writing(15, on: fd, file: &second) {}
        }
        free.withLock { $0 = 5 }
        XCTAssertThrowsError(try budget.writing(1, on: fd, file: &first) {})
    }

    func testEmptyDestinationRejectsCombinedSizeAndFailedWriteRemovesFile() throws {
        let fixture = try ScenarioFixture(script: """
        with zipfile.ZipFile(p, 'w') as z:
            z.writestr('first', b'abc')
            z.writestr('second', b'def')
        """, suffix: "zip")
        let reader = try ArchiveReader.open(url: fixture.archive)
        let root = fixture.root.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let free = Mutex<UInt64>(5)
        let budget = ExtractionOutputBudget(archiveLimit: 100, available: { _ in free.withLock { $0 } }, maximum: { _ in 100 })
        let output = try ExtractionDestination(url: root, quarantine: nil, budget: budget)
        XCTAssertThrowsError(try output.preflight(reader.entries, mapping: .init(scope: .archive, syntax: .portable)) {})
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let existing = root.appendingPathComponent("second")
        try Data([9]).write(to: existing)
        try output.preflight(reader.entries, mapping: .init(scope: .archive, syntax: .portable)) {}
        var buffer = [UInt8](repeating: 0, count: 1)
        var checks = 0
        let first = reader.entries[0]
        XCTAssertThrowsError(try output.file(["first"], entry: first, stream: reader.stream(first), buffer: &buffer) {
            checks += 1
            if checks == 3 { free.withLock { $0 = 0 } }
        })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["second"])
        XCTAssertEqual(try Data(contentsOf: existing), Data([9]))
    }

    func testUnknownSizesEnforceFileAndOperationLimitsIncludingStagedFiles() throws {
        let dir = try ArchiveTestDirectory()
        let fd = open(dir.url.path, O_RDONLY | O_DIRECTORY)
        defer { close(fd); withExtendedLifetime(dir) {} }
        let budget = ExtractionOutputBudget(archiveLimit: 6, totalLimit: 9, available: { _ in 100 }, maximum: { _ in 4 })
        XCTAssertThrowsError(try budget.begin(on: fd, declared: 5, isStaged: false))
        var a = try budget.begin(on: fd, declared: 0, isStaged: false)
        var b = try budget.begin(on: fd, declared: 0, isStaged: false)
        try budget.writing(4, on: fd, file: &a) {}
        XCTAssertThrowsError(try budget.writing(1, on: fd, file: &a) {})
        XCTAssertThrowsError(try budget.writing(3, on: fd, file: &b) {})
        try budget.writing(2, on: fd, file: &b) {}
        var staged = try budget.begin(on: fd, declared: 3, isStaged: true)
        try budget.writing(3, on: fd, file: &staged) {}
        XCTAssertThrowsError(try budget.writing(1, on: fd, file: &staged) {})
    }

    func testManyTinyAndEmptyFilesCannotConsumeVolumeReserve() throws {
        let dir = try ArchiveTestDirectory()
        let fd = open(dir.url.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd); withExtendedLifetime(dir) {} }
        // 空き容量に余裕のある大きなボリュームでも、作成したファイルの数だけ空き容量を照会する。
        // 割り当ての単位とメタデータで、1 ファイルごとに中身の大きさとは無関係に空き容量が減る状況を模す。
        let initialFree: UInt64 = 2 << 30
        let reserve = min(UInt64(1) << 30, initialFree / 20)
        let perFile: UInt64 = 1 << 20
        let free = Mutex<UInt64>(initialFree)
        let queries = Mutex(0)
        let budget = ExtractionOutputBudget(archiveLimit: 1 << 40, available: { _ in
            queries.withLock { $0 += 1 }
            return free.withLock { $0 }
        }, maximum: { _ in nil })
        var begins = 0, created = 0
        var refusal: (any Error)?
        // 空ファイル（writing を呼ばない）と 1 バイトのファイルを交互に作る。
        while begins < 4096 {
            let declared: UInt64 = begins.isMultiple(of: 2) ? 0 : 1
            do {
                begins += 1
                var file = try budget.begin(on: fd, declared: declared, isStaged: false)
                free.withLock { $0 -= min($0, perFile) }
                if declared > 0 { try budget.writing(1, on: fd, file: &file) {} }
                created += 1
            } catch {
                refusal = error
                break
            }
        }
        guard case ExtractionFailure.system(let code)? = refusal as? ExtractionFailure else {
            return XCTFail("予約を消費する前に ENOSPC で止まること: \(String(describing: refusal))")
        }
        XCTAssertEqual(code, ENOSPC)
        XCTAssertGreaterThan(created, 0)
        XCTAssertGreaterThanOrEqual(queries.withLock { $0 }, begins, "作成するファイルごとに空き容量を照会する")
        // 予約を下回るのは、最後に許可したファイル 1 個分の割り当てまで。
        XCTAssertGreaterThanOrEqual(free.withLock { $0 } + perFile, reserve)
    }
}
