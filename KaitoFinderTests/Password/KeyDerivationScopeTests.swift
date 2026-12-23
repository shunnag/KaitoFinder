import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

#if DEBUG
/// 7z・RAR5 の鍵を reader の間で使い回しても、パスワードの採否と、展開・編集・再読込の結果が変わらないことを確かめる。
nonisolated final class KeyDerivationScopeTests: XCTestCase {
    private static let contents = Dictionary(uniqueKeysWithValues: (0..<6).map { index in
        ("folder\(index % 2)/file\(index).bin", Data((0..<(3_000 + index)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ index) }))
    })

    /// 項目ごとに独立した folder を持つ、AES の 7z。
    private func sevenZip(in directory: ArchiveTestDirectory, password: String = "secret", headers: Bool = false) throws -> URL {
        let url = directory.url.appendingPathComponent("archive.7z")
        let writer = try ArchiveWriter.create(url: url, format: .sevenZip,
                                              options: .init(password: password, encryptsSevenZipHeaders: headers))
        for name in Self.contents.keys.sorted() { try writer.add(data: Self.contents[name]!, as: name) }
        try writer.finish()
        return url
    }

    /// 全項目を新しいフォルダへ展開し、相対パスごとの内容を返す。
    private func extract(_ session: ArchiveSession, in directory: ArchiveTestDirectory) async throws -> [String: Data] {
        let output = directory.url.appendingPathComponent("out-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let entries = await session.entries()
        let result = try await ExtractionService.extract(ExtractionSelection(entries: entries), from: session, to: output)
        XCTAssertEqual(result.failures.map(\.reason), [])
        XCTAssertFalse(result.cancelled)
        return try Dictionary(uniqueKeysWithValues: entries.filter { $0.kind == .file }.map { entry -> (String, Data) in
            let url = output.appendingPathComponent(entry.name)
            // RAR5 の fixture は mode 0 を記録しているので、読む前に所有者の権限を戻す。
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return (entry.name, try Data(contentsOf: url))
        })
    }

    private func prompting(_ passwords: [String]) -> (prompt: ArchiveSession.PasswordPrompt, asked: CallCounter) {
        let asked = CallCounter()
        return ({ _ in
            let index = asked.next()
            guard passwords.indices.contains(index) else {
                XCTFail("Unexpected password prompt")
                throw CancellationError()
            }
            return passwords[index]
        }, asked)
    }

    func testWrongAttemptsThenCorrectPasswordExtractRepeatedly() async throws {
        for execution in [ArchivePasswordVerification.Execution.serial, .parallel] {
            let directory = try ArchiveTestDirectory(), session = try ArchiveSession(url: sevenZip(in: directory))
            let (prompt, asked) = prompting(["wrong", "also wrong", "secret"])
            session.setPasswordPrompt(prompt)
            try await ArchivePasswordVerification.execution.withValue(execution) {
                for _ in 0..<2 {
                    let extracted = try await extract(session, in: directory)
                    XCTAssertEqual(extracted, Self.contents)
                }
            }
            XCTAssertEqual(asked.count, 3)
            await session.close()
        }
    }

    func testExtractionSurvivesReloadEditsAndPasswordChanges() async throws {
        for (adopts, headers) in [(true, false), (false, false), (true, true), (false, true)] {
            let directory = try ArchiveTestDirectory(), url = try sevenZip(in: directory, headers: headers)
            let session = try ArchiveSession(url: url, password: "secret")
            session.setPasswordPrompt(PasswordPrompts.refusing("The known password must be reused"))
            let label = "adopts=\(adopts) headers=\(headers)", events = Mutex<[ArchiveReaderAdoption]>([])
            var expected = Self.contents
            func check(_ stage: String) async throws {
                let extracted = try await extract(session, in: directory)
                XCTAssertEqual(extracted, expected, label + " " + stage)
            }
            try await check("opened")
            try await session.reloadAfterMutation()
            try await check("reloaded")
            let added = directory.url.appendingPathComponent("added.bin")
            try Data("added".utf8).write(to: added)
            try await ArchiveSession.readerAdoptionObserverForTesting.withValue({ event in events.withLock { $0.append(event) } }) {
                try await ArchiveSession.willAdoptReaderForTesting.withValue({ output in
                    if !adopts { output.verificationPassword = "mismatched" }
                }) {
                    let appended = try await session.append(urls: [added], to: "", progress: Progress())
                    XCTAssertNil(appended.reloadFailure)
                    expected["added.bin"] = Data("added".utf8)
                    try await check("appended")
                    let entries = await session.entries(), removed = try XCTUnwrap(entries.first)
                    let edited = try await session.remove([.init(path: removed.name, isDirectory: false, entries: [removed])], progress: Progress())
                    XCTAssertNil(edited.reloadFailure)
                    expected[removed.name] = nil
                    try await check("removed")
                    let changed = try await session.updatePassword(.change, settings: .init(password: "changed", encryptsSevenZipHeaders: headers),
                                                                   progress: Progress())
                    XCTAssertNil(changed.reloadFailure)
                    try await check("changed")
                }
            }
            XCTAssertEqual(events.withLock { $0 }, Array(repeating: adopts ? .adopted : .fallback(.password), count: 3), label)
            await session.close()
            // 公開した書庫は、新しいパスワードだけで開ける。
            let reopened = try ArchiveSession(url: url, password: "changed")
            let final = try await extract(reopened, in: directory)
            XCTAssertEqual(final, expected, label)
            await reopened.close()
        }
    }

    func testExtractionSurvivesMovingASplitSet() async throws {
        let directory = try ArchiveTestDirectory(), whole = try sevenZip(in: directory)
        let parent = directory.url.appendingPathComponent("parts", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let bytes = try Data(contentsOf: whole)
        for (index, offset) in stride(from: 0, to: bytes.count, by: 512).enumerated() {
            try bytes.subdata(in: offset..<min(offset + 512, bytes.count))
                .write(to: parent.appendingPathComponent(String(format: "archive.7z.%03d", index + 1)))
        }
        let session = try ArchiveSession(url: parent.appendingPathComponent("archive.7z.001"), password: "secret", allowsSplitSave: true)
        XCTAssertNotNil(session.volumeLayout)
        let before = try await extract(session, in: directory)
        XCTAssertEqual(before, Self.contents)
        let destination = directory.url.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.moveItem(at: parent, to: destination)
        let moved = try await session.followDeferredMove(to: destination.appendingPathComponent("archive.7z.001"))
        XCTAssertTrue(moved)
        let after = try await extract(session, in: directory)
        XCTAssertEqual(after, Self.contents)
        await session.close()
    }

    /// 項目ごとに salt が違い、KaitoKit の二通りのパスワードの候補（先頭 127 scalar と全体）を要する RAR5。
    func testRAR5WithDistinctSaltsExtractsAfterAWrongAttempt() async throws {
        let directory = try ArchiveTestDirectory(), url = directory.url.appendingPathComponent("archive.rar")
        try XCTUnwrap(Data(base64Encoded: """
            UmFyIRoHAQDFGjMyAwEAAEhqP9ZIAgMxMAQrAAAHl/YAAQlmaWxlMC50eHQwAQABAAEBAQEBAQEB
            AQEBAQEBAQEKCgoKCgoKCgoKCgoKCgoKPn51F5XPTEPIZxkwiyKSLb+UDvrlIefhWIUaIhbbm5iU
            pYbrN2NkXx9B+6DXZkPb5ZXMntP6DBPFmVjkXCV62EgCAzEwBCsAAAeX9gABCWZpbGUxLnR4dDAB
            AAEAAgICAgICAgICAgICAgICAgsLCwsLCwsLCwsLCwsLCwuDiMIobpXXf4tX+Dtclu2JCTHyIofi
            fxy2Huq4Kyh0EqniijMwhN/v65Eu+F6KYmrvKWasBuIqVaEMGQYZsjo1AwUAAA==
            """, options: .ignoreUnknownCharacters)).write(to: url)
        let session = try ArchiveSession(url: url)
        let (prompt, asked) = prompting(["wrong", String(repeating: "e\u{301}", count: 65)])
        session.setPasswordPrompt(prompt)
        let plaintext = Data("KaitoKit full UTF-8 password compatibility\n".utf8)
        for _ in 0..<2 {
            let extracted = try await extract(session, in: directory)
            XCTAssertEqual(extracted, ["file0.txt": plaintext, "file1.txt": plaintext])
        }
        XCTAssertEqual(asked.count, 2)
        await session.close()
    }

    /// session が独立した open をする場面。どれも、それまでの scope を引き継がない。
    private enum Lineage: CaseIterable { case opened, unlocked, reloaded, adopted, notAdopted, moved }

    /// 指定した場面まで進める。budget は、そこで作られた scope に許す導出の回数で、それより前の scope には一回ずつ許す。
    private func advance(to lineage: Lineage, budget: UInt64, directory: ArchiveTestDirectory, recorder: ScopeRecorder) async throws -> ArchiveSession {
        let whole = try sevenZip(in: directory), parts = directory.url.appendingPathComponent("parts", isDirectory: true)
        if lineage == .moved {
            let bytes = try Data(contentsOf: whole)
            try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: false)
            for (index, offset) in stride(from: 0, to: bytes.count, by: 512).enumerated() {
                try bytes.subdata(in: offset..<min(offset + 512, bytes.count))
                    .write(to: parts.appendingPathComponent(String(format: "archive.7z.%03d", index + 1)))
            }
        }
        recorder.budget = lineage == .opened ? budget : 1
        let session = try ArchiveSession(url: lineage == .moved ? parts.appendingPathComponent("archive.7z.001") : whole,
                                         password: lineage == .unlocked ? nil : "secret", allowsSplitSave: lineage == .moved)
        recorder.budget = lineage == .notAdopted ? 1 : budget
        switch lineage {
        case .opened: break
        case .unlocked: session.setPasswordPrompt(PasswordPrompts.fixed("secret"))
        case .reloaded: try await session.reloadAfterMutation()
        case .adopted, .notAdopted:
            let events = Mutex<[ArchiveReaderAdoption]>([])
            try await ArchiveSession.readerAdoptionObserverForTesting.withValue({ event in events.withLock { $0.append(event) } }) {
                try await ArchiveSession.willAdoptReaderForTesting.withValue({ output in
                    guard lineage == .notAdopted else { return }
                    output.verificationPassword = "mismatched"
                    recorder.budget = budget
                }) {
                    let created = try await session.createFolder(in: "", baseName: "new", progress: Progress())
                    XCTAssertNil(created.reloadFailure)
                }
            }
            XCTAssertEqual(events.withLock { $0 }, [lineage == .adopted ? .adopted : .fallback(.password)])
        case .moved:
            let destination = directory.url.appendingPathComponent("moved", isDirectory: true)
            try FileManager.default.moveItem(at: parts, to: destination)
            let moved = try await session.followDeferredMove(to: destination.appendingPathComponent("archive.7z.001"))
            XCTAssertTrue(moved)
        }
        return session
    }

    /// どの場面の reader も、並列の検証と二度の展開を一回の導出で済ませる。導出を許さない対照は必ず失敗するので、
    /// 一回で済むのは scope を共有しているからだと分かる。
    func testEachReaderLineageSharesOneDerivationInItsOwnScope() async throws {
        for lineage in Lineage.allCases {
            for budget: UInt64 in [1, 0] {
                let directory = try ArchiveTestDirectory(), recorder = ScopeRecorder(), label = "\(lineage) budget \(budget)"
                try await ArchiveKeyDerivationScope.makeForTesting.withValue({ recorder.make() }) {
                    try await ArchivePasswordVerification.execution.withValue(.parallel) {
                        let session = try await advance(to: lineage, budget: budget, directory: directory, recorder: recorder)
                        if budget == 0 {
                            let reason = await refusal(session, in: directory)
                            XCTAssertTrue(reason.contains("7z book KDF work"), "\(label): \(reason)")
                        } else {
                            for _ in 0..<2 {
                                let extracted = try await extract(session, in: directory)
                                XCTAssertEqual(extracted, Self.contents, label)
                            }
                            XCTAssertEqual(recorder.count, [.opened: 1, .notAdopted: 3][lineage] ?? 2, label)
                        }
                        await session.close()
                    }
                }
                // 閉じた後は、使い終えた reader とともに鍵も解放する。
                try await recorder.waitUntilReleased(label)
            }
        }
    }

    /// 間違ったパスワードの導出は、採用した reader の scope を消費しない。
    func testWrongAttemptsDoNotSpendTheAdoptedScope() async throws {
        let directory = try ArchiveTestDirectory(), recorder = ScopeRecorder(), url = try sevenZip(in: directory)
        try await ArchiveKeyDerivationScope.makeForTesting.withValue({ recorder.make() }) {
            let session = try ArchiveSession(url: url)
            let (prompt, asked) = prompting(["wrong", "also wrong", "secret"])
            session.setPasswordPrompt(prompt)
            for _ in 0..<2 {
                let extracted = try await extract(session, in: directory)
                XCTAssertEqual(extracted, Self.contents)
            }
            XCTAssertEqual(asked.count, 3)
            XCTAssertEqual(recorder.count, 4, "The first open and each candidate have their own scope")
            try await recorder.waitUntilReleased("candidates", except: [3])
            await session.close()
        }
        try await recorder.waitUntilReleased("closed")
    }

    /// 展開できなかった理由。操作全体の失敗と、項目ごとの失敗のどちらでもよい。
    private func refusal(_ session: ArchiveSession, in directory: ArchiveTestDirectory) async -> String {
        let output = directory.url.appendingPathComponent("refused", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            let entries = await session.entries()
            let result = try await ExtractionService.extract(ExtractionSelection(entries: entries), from: session, to: output)
            return result.failures.map(\.reason).joined(separator: "\n")
        } catch { return String(describing: error) }
    }

    /// 鍵の控え（64 個）に収まらない数の salt を持つ 7z。検証と展開はそれぞれ一つの reader の上限（2^28 round）を
    /// ちょうど使い切る。合計は上限を超えるが、数えるのは reader ごとなので、検証も全展開も成功する。
    func testMoreDistinctSaltsThanTheKeyCacheVerifyAndExtractInOneOperation() async throws {
        let count = 128, fixture = try distinctSalts(count, power: 21)
        let session = try ArchiveSession(url: fixture.archive, password: "p")
        let entries = await session.entries()
        XCTAssertEqual(entries.count, count)
        XCTAssertTrue(entries.allSatisfy(\.isEncrypted))
        let extracted = try await extract(session, in: fixture.directory)
        XCTAssertEqual(Set(extracted.values.map(\.count)), [16])
        XCTAssertEqual(session.entryVerification?.indices, Set(0..<count))
        await session.close()
    }

    /// 一つの reader が導出できる量は、scope を渡しても変わらない。超えたときの項目と理由も同じになる。
    func testReaderLocalLimitRefusesTheSameEntryWithAndWithoutScope() throws {
        let fixture = try distinctSalts(100, power: 8)
        func firstRefusal(_ scope: ArchiveKeyDerivationScope?) throws -> (index: Int, reason: String)? {
            var options = ReaderOptions.kaitoFinder(password: "p", keyDerivationScope: scope)
            options.limits.maxSevenZipEntryKDFWork = 80 << 8
            let reader = try ArchiveReader.openForFinder(url: fixture.archive, options: options)
            for entry in reader.entries {
                do { _ = try reader.read(entry) } catch KaitoError.limitExceeded(let reason) { return (entry.index, reason) }
            }
            return nil
        }
        for scope in [nil, ArchiveKeyDerivationScope.kaitoFinder()] {
            let refusal = try XCTUnwrap(firstRefusal(scope))
            XCTAssertEqual(refusal.index, 80)
            XCTAssertEqual(refusal.reason, "7z entry KDF work")
        }
    }

    /// folder ごとに違う salt を持つ 7z。中身は CRC を記録しない任意の暗号文なので、作るときに鍵を導出しない。
    private func distinctSalts(_ count: Int, power: UInt8) throws -> ScenarioFixture {
        try ScenarioFixture(script: """
            import zlib
            count, power = int(sys.argv[2]), int(sys.argv[3])
            def number(value):
                for extra in range(8):
                    if value < 1 << (7 + 7 * extra):
                        return bytes([(0xff << (8 - extra) & 0xff) | (value >> (8 * extra))]) + value.to_bytes(8, 'little')[:extra]
            coders, names = b'', bytes(1)
            for index in range(count):
                coders += bytes([1, 0x24, 6, 0xf1, 7, 1, 18, 0x80 | power, 0xf0]) + index.to_bytes(16, 'little')
                names += ('f%03d' % index + chr(0)).encode('utf-16le')
            header = bytes([1, 4, 6, 0]) + number(count) + bytes([9]) + number(16) * count + bytes([0])
            header += bytes([7, 11]) + number(count) + bytes([0]) + coders + bytes([12]) + number(16) * count
            header += bytes([0, 0, 5]) + number(count) + bytes([17]) + number(len(names)) + names + bytes([0, 0])
            packed = bytes(16 * count)
            start = struct.pack('<QQI', len(packed), len(header), zlib.crc32(header))
            open(p, 'wb').write(b'7z' + bytes([0xbc, 0xaf, 0x27, 0x1c, 0, 4]) + struct.pack('<I', zlib.crc32(start)) + start + packed + header)
            """, suffix: "7z", arguments: [String(count), String(power)])
    }
}

/// session が作った scope を順に弱参照で覚える。budget は、次に作る scope が許す 7z の導出の回数。
nonisolated private final class ScopeRecorder: Sendable {
    private struct Scope { weak var value: ArchiveKeyDerivationScope? }
    private struct State {
        var budget: UInt64 = 1
        var scopes: [Scope] = []
    }
    private let state = Mutex(State())
    var budget: UInt64 {
        get { state.withLock { $0.budget } }
        set { state.withLock { $0.budget = newValue } }
    }
    var count: Int { state.withLock { $0.scopes.count } }

    func make() -> ArchiveKeyDerivationScope {
        state.withLock { state in
            // GyoshukuKit の 7z は cycles = 19。
            let scope = ArchiveKeyDerivationScope(limits: ReadLimits(maxSevenZipEntryKDFWork: state.budget << 19))
            state.scopes.append(.init(value: scope))
            return scope
        }
    }

    /// 並列の検証・展開の worker が reader を手放すのを待つ。
    func waitUntilReleased(_ label: String, except kept: Set<Int> = [], file: StaticString = #filePath, line: UInt = #line) async throws {
        func alive() -> Set<Int> { state.withLock { state in Set(state.scopes.indices.filter { state.scopes[$0].value != nil }) } }
        let deadline = ContinuousClock.now + .seconds(10)
        while alive() != kept, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(alive(), kept, label, file: file, line: line)
    }
}

/// 呼ばれた回数を、@Sendable な closure と test の両方から見る。
nonisolated private final class CallCounter: Sendable {
    private let value = Mutex(0)
    var count: Int { value.withLock { $0 } }
    func next() -> Int { value.withLock { defer { $0 += 1 }; return $0 } }
}
#endif
