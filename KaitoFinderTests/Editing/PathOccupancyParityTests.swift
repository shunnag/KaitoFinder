import Foundation
import GyoshukuKit
import KaitoKit
import XCTest
@testable import KaitoFinder

/// KaitoFinder の予約（`ArchivePathOccupancy`）と GyoshukuKit の editor が、同じ操作列を同じところで断ることを確かめる。
/// GyoshukuKit 側の対は Sources/GyoshukuKit/Editing/EditPathReservations.swift で、公開されていない。
/// 追加の検査は ArchiveWriter.reserveEntryName、大きい ZIP の検査は LiveNameCheck が別に持つので、公開 API の editor を通して比べる。
nonisolated final class PathOccupancyParityTests: XCTestCase {
    private enum Operation: CustomStringConvertible {
        case remove([Int])
        case rename(Int, to: String)
        case add(String, directory: Bool)

        var description: String {
            switch self {
            case .remove(let indices): "remove \(indices)"
            case .rename(let index, let path): "rename \(index) → \(path.debugDescription)"
            case .add(let path, let directory): "add \(directory ? "directory" : "file") \(path.debugDescription)"
            }
        }
    }

    /// 編集する書庫と、それを開く editor。format は名前を検査する出力形式。
    private struct Subject {
        let name: String
        let format: GyoshukuKit.ArchiveFormat
        let archive: URL
        let paths: [String]
        let open: (URL) throws -> any ArchiveEditing
    }

    private struct Generator {
        var state: UInt64
        mutating func next(_ upper: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int((state >> 32) % UInt64(upper))
        }
        mutating func element<T>(_ values: [T]) -> T { values[next(values.count)] }
    }

    /// 編集前の検証（`ArchiveEditPlan.validateChanges`）と同じ規則: 旧名を外し、衝突しなければ新名を予約する。
    /// 開いた書庫の索引に差分を重ねる `Overlay` も、同じ答えになることを確かめる。
    private struct Reservations {
        let format: GyoshukuKit.ArchiveFormat
        let directories: [Bool]
        private(set) var names: [Int: String] = [:]
        private var occupancy = ArchivePathOccupancy()
        private var overlay: ArchivePathOccupancy.Overlay

        init(_ entries: [ArchiveEntry], format: GyoshukuKit.ArchiveFormat) {
            self.format = format
            directories = entries.map { $0.kind == .directory }
            for entry in entries {
                let key = ArchiveEditPlan.key(entry.name)
                names[entry.index] = key
                occupancy.insert(key, directory: entry.kind == .directory)
            }
            overlay = .init(occupancy)
        }

        /// 断る操作では何も変えない。
        mutating func accept(_ operation: Operation) -> Bool {
            var next = self
            switch operation {
            case .remove(let indices):
                for index in indices { next.release(index) }
            case .rename(let index, let path):
                next.release(index)
                guard let key = next.reserve(path, directory: directories[index]) else { return false }
                next.names[index] = key
            case .add(let path, let directory):
                guard next.reserve(path, directory: directory) != nil else { return false }
            }
            self = next
            return true
        }

        private mutating func release(_ index: Int) {
            let key = names.removeValue(forKey: index)!
            occupancy.remove(key, directory: directories[index])
            overlay.remove(key, directory: directories[index])
        }

        private mutating func reserve(_ path: String, directory: Bool) -> String? {
            guard let normalized = try? ArchiveEditPlan.normalizedPath(path, directory: directory, format: format) else { return nil }
            let key = ArchiveEditPlan.key(normalized), collides = occupancy.collides(key, directory: directory)
            XCTAssertEqual(overlay.collides(key, directory: directory), collides, key.debugDescription)
            guard !collides else { return nil }
            occupancy.insert(key, directory: directory)
            overlay.insert(key, directory: directory)
            return key
        }
    }

    // NFC と NFD の濁点は LHA の CP932 でも表せる。
    private static let paths = ["a", "a/b", "a/b/c", "a/bc", "ab", "d", "d/x", "n", "n/m", "n/m/x", "new", "new/deep/leaf",
                                "が", "か\u{3099}", "が/x", "か\u{3099}/x", "が/x/y", "top"]
    /// CP932 にない文字と、/ の直後の結合文字。
    private static let unicodePaths = ["caf\u{e9}", "cafe\u{301}", "caf\u{e9}/1", "cafe\u{301}/1", "a/\u{301}b", "a/\u{301}b/c"]
    private static let initial = ["a/b/c", "a/bc", "d/", "d/x", "n/m/x", "か\u{3099}/x", "top"]

    private func operation(_ reservations: Reservations, paths: [String], using random: inout Generator) -> Operation {
        // 末尾の / はディレクトリでは任意、ファイルでは名前の規則で断られる。
        func path(directory: Bool) -> String { random.element(paths) + (random.next(directory ? 2 : 12) == 0 ? "/" : "") }
        let live = reservations.names.keys.sorted()
        let choice = random.next(live.isEmpty ? 3 : 8)
        if choice < 3 {
            let directory = random.next(2) == 0
            return .add(path(directory: directory), directory: directory)
        }
        let index = random.element(live)
        if choice < 7 { return .rename(index, to: path(directory: reservations.directories[index])) }
        return .remove(Array(Set([index, random.element(live)])).sorted())
    }

    /// 受理なら true、名前による拒否なら false。ほかの失敗を拒否として数えない。
    private func apply(_ operation: Operation, to editor: any ArchiveEditing, source: URL) throws -> Bool {
        do {
            switch operation {
            case .remove(let indices): try editor.remove(entriesAt: indices)
            case .rename(let index, let path): try editor.rename(entryAt: index, to: path)
            case .add(let path, let directory):
                try editor.add([.init(path: path, source: directory ? .directory(modificationDate: nil) : .contents(of: source))], events: nil)
            }
            return true
        } catch {
            switch (error as? ArchiveAdditionError)?.underlying ?? error {
            case WriterError.duplicatePath, WriterError.invalidPath: return false
            default: throw error
            }
        }
    }

    private func check(_ subject: Subject, in directory: ArchiveTestDirectory, sequences: Int = 24, steps: Int = 12) throws {
        let source = directory.url.appendingPathComponent("source.txt")
        try Data("added".utf8).write(to: source)
        let entries = try ArchiveReader.open(url: subject.archive, options: .kaitoFinder()).entries
        var accepted = 0, refused = 0
        func editor(replaying operations: [Operation]) throws -> any ArchiveEditing {
            let editor = try subject.open(directory.url.appendingPathComponent("output-" + UUID().uuidString))
            XCTAssertTrue(editor.entryNames.elementsEqual(entries.map(\.name)) { $0.utf8.elementsEqual($1.utf8) }, subject.name)
            for operation in operations {
                XCTAssertTrue(try apply(operation, to: editor, source: source), "\(subject.name): \(operation)")
            }
            return editor
        }
        for sequence in 0..<sequences {
            var random = Generator(state: 0x942D &+ UInt64(sequence))
            var reservations = Reservations(entries, format: subject.format), history: [Operation] = []
            var current = try editor(replaying: [])
            for _ in 0..<steps {
                let next = operation(reservations, paths: subject.paths, using: &random)
                let expected = reservations.accept(next), actual = try apply(next, to: current, source: source)
                XCTAssertEqual(actual, expected, "\(subject.name) sequence \(sequence): \(history) then \(next)")
                // 状態が食い違った後の比較は意味を持たない。
                guard actual == expected else { break }
                if actual {
                    history.append(next)
                    accepted += 1
                } else {
                    // 断った editor は使えない。受理した操作だけを新しい editor で繰り返して続ける。
                    current = try editor(replaying: history)
                    refused += 1
                }
            }
        }
        XCTAssertGreaterThan(accepted, sequences, subject.name)
        XCTAssertGreaterThan(refused, sequences, subject.name)
    }

    // MARK: 書庫

    /// GyoshukuKit の writer は名前を NFC にそろえるので、外の道具が書く NFD の名前は Python で書く。
    private func zip(_ names: [String], in directory: ArchiveTestDirectory, filler: Int = 0) throws -> URL {
        let url = directory.url.appendingPathComponent("original.zip")
        // 引数の文字列は Foundation が正規化し得るので、名前は byte 列を 16 進で渡す。
        try directory.run(ExternalTool.python3, ["-W", "ignore", "-c", """
        import sys, zipfile
        with zipfile.ZipFile(sys.argv[1], 'w') as z:
            for name in sys.argv[3:]:
                z.writestr(bytes.fromhex(name).decode(), b'')
            for i in range(int(sys.argv[2])):
                z.writestr('filler/%d' % i, b'')
        """, url.path, String(filler)] + names.map { $0.utf8.map { String(format: "%02x", $0) }.joined() })
        return url
    }

    private func tar(_ names: [String], in directory: ArchiveTestDirectory) throws -> URL {
        let members = names.map { name in
            TarUpdateFixture.member(name, type: name.hasSuffix("/") ? 53 : 48, body: Data())
        }
        return try TarUpdateFixture.archive(directory.url, bytes: members.reduce(Data(), +) + Data(count: 1024))
    }

    private func written(_ format: GyoshukuKit.ArchiveFormat, in directory: ArchiveTestDirectory) throws -> URL {
        let url = directory.url.appendingPathComponent("original." + ArchiveCreationPlan.filenameExtension(for: format))
        let writer = try ArchiveWriter.create(url: url, format: format)
        for name in Self.initial {
            if name.hasSuffix("/") { try writer.addDirectory(name) } else { try writer.add(data: Data(name.utf8), as: name) }
        }
        try writer.finish()
        return url
    }

    private func assertKeepsDecomposedName(_ archive: URL) throws {
        XCTAssertTrue(try ArchiveReader.open(url: archive).entries.contains { $0.name.utf8.elementsEqual("か\u{3099}/x".utf8) })
    }

    // MARK: editor

    /// ZIP は同じ名前と正準等価の名前の項目を複数持てる。片方を消しても、もう片方がその場所を占める。
    func testZIPUpdaterIncludingDuplicateNames() throws {
        let directory = try ArchiveTestDirectory()
        let archive = try zip(Self.initial + ["cafe\u{301}/1", "same", "same", "だ", "た\u{3099}"], in: directory)
        try assertKeepsDecomposedName(archive)
        try check(.init(name: "zip", format: .zip, archive: archive,
                        paths: Self.paths + Self.unicodePaths + ["same", "same/x", "だ", "た\u{3099}/x"]) {
            try ArchiveUpdater.open(url: archive, output: $0)
        }, in: directory)
    }

    /// 2,048 項目以上の ZIP は、最初の数回だけ予約の木を作らずに全名を走査する。
    func testLargeZIPUpdater() throws {
        let directory = try ArchiveTestDirectory()
        let archive = try zip(Self.initial + ["cafe\u{301}/1", "same", "same"], in: directory, filler: 2_100)
        try check(.init(name: "large zip", format: .zip, archive: archive,
                        paths: Self.paths + Self.unicodePaths + ["same", "same/x", "filler", "filler/7", "filler/7/x"]) {
            try ArchiveUpdater.open(url: archive, output: $0)
        }, in: directory, sequences: 12, steps: 8)
    }

    func testTarUpdater() throws {
        let directory = try ArchiveTestDirectory(), archive = try tar(Self.initial + ["cafe\u{301}/1"], in: directory)
        try assertKeepsDecomposedName(archive)
        try check(.init(name: "tar", format: .tar, archive: archive, paths: Self.paths + Self.unicodePaths) {
            try TarUpdater.open(url: archive, output: $0)
        }, in: directory)
    }

    func testCompressedTarUpdater() throws {
        let directory = try ArchiveTestDirectory(), plain = try tar(Self.initial + ["cafe\u{301}/1"], in: directory)
        let archive = try CompressedTarFixture.compress(Data(contentsOf: plain), in: directory, format: .tarGzip)
        try assertKeepsDecomposedName(archive)
        try check(.init(name: "tar.gz", format: .tarGzip, archive: archive, paths: Self.paths + Self.unicodePaths) {
            try CompressedTarUpdater.open(reader: CompressedTarFixture.open(archive), output: $0, format: .tarGzip)
        }, in: directory)
    }

    func testSevenZipUpdater() throws {
        let directory = try ArchiveTestDirectory(), archive = try written(.sevenZip, in: directory)
        try check(.init(name: "7z", format: .sevenZip, archive: archive, paths: Self.paths + Self.unicodePaths) {
            try SevenZipUpdater.open(url: archive, output: $0)
        }, in: directory)
    }

    func testLHAUpdater() throws {
        let directory = try ArchiveTestDirectory(), archive = try written(.lha, in: directory)
        try check(.init(name: "lha", format: .lha, archive: archive, paths: Self.paths) {
            try LHAUpdater.open(url: archive, output: $0)
        }, in: directory)
    }

    /// 末尾への追加は commit まで書かずに予約し、先頭への追加は writer がその場で書く。
    func testRewriterWithBothPlacements() throws {
        for placement: AdditionPlacement in [.end, .beginning] {
            let directory = try ArchiveTestDirectory(), archive = try tar(Self.initial + ["cafe\u{301}/1"], in: directory)
            for format: GyoshukuKit.ArchiveFormat in [.tar, .zip] {
                try check(.init(name: "rewriter \(format) \(placement)", format: format, archive: archive,
                                paths: Self.paths + Self.unicodePaths) {
                    try ArchiveRewriter.open(url: archive, output: $0, format: format, options: .init(additionPlacement: placement))
                }, in: directory)
            }
        }
    }
}
