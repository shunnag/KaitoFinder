import CryptoKit
import Darwin
import Foundation
import KaitoKit
import XCTest
@testable import KaitoFinder

/// 巻を塊ごとに読む三つの処理（全文 hash・巻の切り出し・入力の連結）の結果を、一つの部品にまとめる前のループと比べる。
/// digest と書いた byte だけでなく、取消しの確認と通知の順番、途中で止めたときに残るファイルと error も同じことを確かめる。
/// 部品（VolumePublishFS.forEachChunk）は、塊の位置・バッファの使い回し・足りない読み取りも直接確かめる。
nonisolated final class VolumeChunkIOTests: XCTestCase {
    /// まとめる前のループの写し。製品の読み書きの部品（VolumePublishFS）は使わない。
    private enum Reference {
        static let chunk: UInt64 = 1 << 20

        static func open(_ url: URL, _ flags: Int32) throws -> Int32 {
            let fd = Darwin.open(url.path, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw VolumePublishError.system(errno) }
            return fd
        }

        static func length(of fd: Int32) throws -> UInt64 {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw VolumePublishError.system(errno) }
            return UInt64(info.st_size)
        }

        static func read(_ fd: Int32, length: Int, offset: UInt64) throws -> Data {
            var data = Data(count: length)
            try data.withUnsafeMutableBytes { buffer in
                var readCount = 0
                while readCount < length {
                    let count = pread(fd, buffer.baseAddress!.advanced(by: readCount), length - readCount,
                                      off_t(offset) + off_t(readCount))
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw VolumePublishError.system(count < 0 ? errno : EIO) }
                    readCount += count
                }
            }
            return data
        }

        static func write(_ fd: Int32, data: Data, offset: UInt64) throws {
            try data.withUnsafeBytes { buffer in
                var written = 0
                while written < buffer.count {
                    let count = pwrite(fd, buffer.baseAddress!.advanced(by: written), buffer.count - written,
                                       off_t(offset) + off_t(written))
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw VolumePublishError.system(count < 0 ? errno : EIO) }
                    written += count
                }
            }
        }

        static func hex(_ digest: some Sequence<UInt8>) -> String { digest.map { String(format: "%02x", $0) }.joined() }

        /// 三つのループに共通する形。
        static func forEachChunk(_ fd: Int32, offset: UInt64, length: UInt64, chunk: UInt64, checkCancellation: () throws -> Void,
                                 _ body: (Data, UInt64) throws -> Void) throws {
            var done: UInt64 = 0
            while done < length {
                try checkCancellation()
                let data = try read(fd, length: Int(min(chunk, length - done)), offset: offset + done)
                try body(data, done)
                done += UInt64(data.count)
            }
        }

        /// 全文 hash（VolumePublishFS.hash）のループ。
        static func hash(_ url: URL, checkCancellation: () throws -> Void) throws -> String {
            let fd = try open(url, O_RDONLY)
            defer { close(fd) }
            let size = try length(of: fd)
            var hash = SHA256(), offset: UInt64 = 0
            while offset < size {
                try checkCancellation()
                let data = try read(fd, length: Int(min(chunk, size - offset)), offset: offset)
                hash.update(data: data)
                offset += UInt64(data.count)
            }
            return hex(hash.finalize())
        }

        /// 巻の切り出し（VolumeSplitter.split）のループ。末尾の巻から切り出し、そのたびに作業書庫を縮める。
        static func split(_ workURL: URL, into directory: URL, plan: VolumePlan, checkCancellation: () throws -> Void) throws -> [String] {
            let fd = try open(workURL, O_RDWR)
            defer { close(fd) }
            var digests: [String] = []
            for volume in plan.volumes.reversed() {
                try checkCancellation()
                let output = try open(directory.appendingPathComponent(volume.name), O_WRONLY | O_CREAT | O_EXCL)
                defer { close(output) }
                var hash = SHA256(), copied: UInt64 = 0
                while copied < volume.length {
                    try checkCancellation()
                    let data = try read(fd, length: Int(min(chunk, volume.length - copied)), offset: volume.offset + copied)
                    try write(output, data: data, offset: copied)
                    hash.update(data: data)
                    copied += UInt64(data.count)
                }
                digests.append(hex(hash.finalize()))
                guard ftruncate(fd, off_t(volume.offset)) == 0 else { throw VolumePublishError.system(errno) }
            }
            return digests.reversed()
        }

        /// 入力の連結（ArchiveVolumeInput.copy）のループ。digest を渡した巻だけを hash と比べる。
        static func copy(_ volumes: [(url: URL, sha256: String?)], to workURL: URL, checkCancellation: () throws -> Void,
                         didRead: (Int) -> Void) throws {
            let output = try open(workURL, O_WRONLY | O_CREAT | O_EXCL)
            defer { close(output) }
            var offset: UInt64 = 0
            for volume in volumes {
                try checkCancellation()
                let fd = try open(volume.url, O_RDONLY)
                defer { close(fd) }
                let size = try length(of: fd)
                var hash: SHA256? = volume.sha256 == nil ? nil : SHA256(), copied: UInt64 = 0
                while copied < size {
                    try checkCancellation()
                    let data = try read(fd, length: Int(min(chunk, size - copied)), offset: copied)
                    hash?.update(data: data)
                    try write(output, data: data, offset: offset + copied)
                    copied += UInt64(data.count)
                    didRead(data.count)
                }
                try checkCancellation()
                guard hash.map({ hex($0.finalize()) }) == volume.sha256 else { throw VolumePublishError.setChanged }
                offset += copied
            }
        }
    }

    private enum Implementation { case reference, product }
    private enum Failure: Error { case body }

    /// 一回の実行で外から見えるものすべて。`trace` は確認・通知のたびに見えたファイルの長さ、`files` は終わった後に残ったファイル。
    private struct Outcome: Equatable {
        var trace: [String] = []
        var digests: [String] = []
        var files: [String: String] = [:]
        var error: String?
    }

    private static let chunk = Int(Reference.chunk)
    /// 0 byte と、塊の境目の前後、複数の塊。
    private static let sizes = [0, 1, chunk - 1, chunk, chunk + 1, 2 * chunk + chunk / 2 + 7, 3 * chunk]
    /// 長い巻の後に短い巻を読む順番も、その逆も含む並び。
    private static let lengths = [chunk + 1, 2 * chunk + chunk / 2 + 7, 1, chunk - 1, chunk]
    private static let scheme = ArchiveVolumeSet.Scheme.numbered(stem: "archive.tar", width: 3)

    /// 塊の長さと公約数の無い周期で並べ、塊の取り違えや前の塊の残りが必ず別の byte になるようにする。
    private static func bytes(_ count: Int) -> Data {
        let pattern = Data((0..<251).map { UInt8($0) })
        var data = Data(capacity: count + pattern.count)
        while data.count < count { data.append(pattern) }
        return Data(data.prefix(count))
    }
    private static func chunks(_ size: Int) -> Int { (size + chunk - 1) / chunk }
    private static func digest(_ data: Data) -> String { Reference.hex(SHA256.hash(data: data)) }
    private static func size(_ url: URL) throws -> Int {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw VolumePublishError.system(errno) }
        return Int(info.st_size)
    }
    private static func contents(_ urls: [URL]) throws -> [String: String] {
        try Dictionary(uniqueKeysWithValues: urls.map {
            let data = try Data(contentsOf: $0)
            return ($0.lastPathComponent, "\(data.count) \(digest(data))")
        })
    }
    private static func files(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: 塊を読む部品

    /// `offset` から `length` byte を読む。`fileLength` を渡すと、その長さで終わるファイルを読む。
    private func runChunks(_ implementation: Implementation, offset: Int, length: Int, bufferLength: Int, fileLength: Int? = nil,
                           onCheck: (Int) throws -> Void = { _ in }, onChunk: (Int) throws -> Void = { _ in }) throws -> Outcome {
        let fixture = try ArchiveTestDirectory()
        defer { withExtendedLifetime(fixture) {} }
        let url = fixture.url.appendingPathComponent("file")
        try Self.bytes(fileLength ?? offset + length).write(to: url)
        let fd = try Reference.open(url, O_RDONLY)
        defer { close(fd) }
        var checks = 0, chunks = 0, outcome = Outcome(), trace: [String] = []
        func checkCancellation() throws {
            trace.append("check")
            defer { checks += 1 }
            try onCheck(checks)
        }
        func received(_ data: Data, at position: UInt64) throws {
            trace.append("\(position) \(data.count) \(Self.digest(data))")
            defer { chunks += 1 }
            try onChunk(chunks)
        }
        do {
            switch implementation {
            case .reference:
                try Reference.forEachChunk(fd, offset: UInt64(offset), length: UInt64(length), chunk: UInt64(bufferLength),
                                           checkCancellation: checkCancellation) { try received($0, at: $1) }
            case .product:
                let buffer = VolumePublishFS.allocateChunkBuffer()
                defer { buffer.deallocate() }
                XCTAssertEqual(buffer.count, Self.chunk)
                XCTAssertEqual(Int(bitPattern: buffer.baseAddress) % Int(getpagesize()), 0)
                // 前の内容が残っていても、渡される塊には出てこない。
                buffer.initializeMemory(as: UInt8.self, repeating: 0xff)
                try VolumePublishFS.forEachChunk(fd, offset: UInt64(offset), length: UInt64(length),
                                                 buffer: UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(bufferLength)),
                                                 checkCancellation: checkCancellation) { chunk, position in
                    XCTAssertEqual(chunk.baseAddress, UnsafeRawPointer(buffer.baseAddress), "毎回同じバッファを使う")
                    try received(Data(chunk), at: position)
                }
            }
        } catch { outcome.error = String(describing: error) }
        outcome.trace = trace
        return outcome
    }

    func testChunksMatchTheReplacedLoopAtAnyOffsetAndBufferLength() throws {
        var cases = [(5, 0, 16), (5, 15, 16), (5, 16, 16), (5, 17, 16), (0, 40, 1)]
        for size in Self.sizes { cases += [(0, size, Self.chunk), (Self.chunk + 13, size, Self.chunk)] }
        for (offset, length, bufferLength) in cases {
            let outcome = try runChunks(.product, offset: offset, length: length, bufferLength: bufferLength)
            XCTAssertEqual(outcome, try runChunks(.reference, offset: offset, length: length, bufferLength: bufferLength),
                           "\(offset) \(length) \(bufferLength)")
            XCTAssertNil(outcome.error, "\(offset) \(length) \(bufferLength)")
            XCTAssertEqual(outcome.trace.count, 2 * ((length + bufferLength - 1) / bufferLength), "\(offset) \(length) \(bufferLength)")
        }
    }

    func testChunksStopAtEveryCheckAndBodyFailureOfTheReplacedLoop() throws {
        for stop in 0..<3 {
            func cancel(_ check: Int) throws { if check == stop { throw CancellationError() } }
            func fail(_ chunk: Int) throws { if chunk == stop { throw Failure.body } }
            let cancelled = try runChunks(.product, offset: 3, length: 40, bufferLength: 16, onCheck: cancel)
            XCTAssertEqual(cancelled, try runChunks(.reference, offset: 3, length: 40, bufferLength: 16, onCheck: cancel), "\(stop)")
            XCTAssertEqual(cancelled.error, "CancellationError()", "\(stop)")
            XCTAssertEqual(cancelled.trace.count, 2 * stop + 1, "\(stop)")
            let failed = try runChunks(.product, offset: 3, length: 40, bufferLength: 16, onChunk: fail)
            XCTAssertEqual(failed, try runChunks(.reference, offset: 3, length: 40, bufferLength: 16, onChunk: fail), "\(stop)")
            XCTAssertEqual(failed.error, String(describing: Failure.body), "\(stop)")
            XCTAssertEqual(failed.trace.count, 2 * stop + 2, "\(stop)")
        }
    }

    /// 足りない塊は一部も渡さない。
    func testChunksNeverDeliverAShortChunk() throws {
        for fileLength in [16, 20, 31] {
            let outcome = try runChunks(.product, offset: 0, length: 40, bufferLength: 16, fileLength: fileLength)
            XCTAssertEqual(outcome, try runChunks(.reference, offset: 0, length: 40, bufferLength: 16, fileLength: fileLength), "\(fileLength)")
            XCTAssertEqual(outcome.error, String(describing: VolumePublishError.system(EIO)), "\(fileLength)")
            XCTAssertEqual(outcome.trace.count, 3, "\(fileLength)")
        }
    }

    // MARK: 全文 hash

    private func runHash(_ implementation: Implementation, size: Int, onCheck: (Int, URL) throws -> Void = { _, _ in }) throws -> Outcome {
        let fixture = try ArchiveTestDirectory()
        defer { withExtendedLifetime(fixture) {} }
        let directory = try VolumePublishDirectory(volumePublishTestURL(fixture.url)), url = directory.url.appendingPathComponent("volume")
        try Self.bytes(size).write(to: url)
        var trace: [String] = [], outcome = Outcome()
        func checkCancellation() throws {
            trace.append("check")
            try onCheck(trace.count - 1, url)
        }
        do {
            let digest = switch implementation {
            case .reference: try Reference.hash(url, checkCancellation: checkCancellation)
            case .product: try VolumePublishFS.hash(directory, "volume", checkCancellation: checkCancellation)
            }
            outcome.digests = [digest]
        } catch { outcome.error = String(describing: error) }
        outcome.trace = trace
        outcome.files = try Self.contents([url])
        return outcome
    }

    func testHashMatchesTheReplacedLoop() throws {
        XCTAssertEqual(VolumePublishFS.hashChunkSize, Reference.chunk)
        for size in Self.sizes {
            let outcome = try runHash(.product, size: size)
            XCTAssertEqual(outcome, try runHash(.reference, size: size), "\(size)")
            XCTAssertEqual(outcome.digests, [Self.digest(Self.bytes(size))], "\(size)")
            XCTAssertEqual(outcome.trace.count, Self.chunks(size), "\(size)")
        }
    }

    func testHashStopsAtEveryCancellationCheckOfTheReplacedLoop() throws {
        for size in Self.sizes {
            for stop in 0..<Self.chunks(size) {
                func cancel(_ check: Int, _: URL) throws { if check == stop { throw CancellationError() } }
                let outcome = try runHash(.product, size: size, onCheck: cancel)
                XCTAssertEqual(outcome, try runHash(.reference, size: size, onCheck: cancel), "\(size) \(stop)")
                XCTAssertEqual(outcome.trace.count, stop + 1, "\(size) \(stop)")
                XCTAssertEqual(outcome.error, "CancellationError()", "\(size) \(stop)")
            }
        }
    }

    /// 確認の中で縮めたファイルは、その後に読む塊が足りずに EIO になる。塊は確認の前に読まれていない。
    func testHashReportsAShortReadLikeTheReplacedLoop() throws {
        let size = 2 * Self.chunk + 100
        for length in [2 * Self.chunk, 2 * Self.chunk + 5] {
            func shrink(_ check: Int, _ url: URL) throws { if check == 2 { XCTAssertEqual(truncate(url.path, off_t(length)), 0) } }
            let outcome = try runHash(.product, size: size, onCheck: shrink)
            XCTAssertEqual(outcome, try runHash(.reference, size: size, onCheck: shrink), "\(length)")
            XCTAssertEqual(outcome.error, String(describing: VolumePublishError.system(EIO)), "\(length)")
            XCTAssertEqual(outcome.trace.count, 3, "\(length)")
        }
    }

    // MARK: 巻の切り出し

    private func runSplit(_ implementation: Implementation, lengths: [Int], onCheck: (Int, URL) throws -> Void = { _, _ in }) throws -> Outcome {
        let fixture = try ArchiveTestDirectory()
        defer { withExtendedLifetime(fixture) {} }
        let staging = try VolumePublishDirectory(volumePublishTestURL(fixture.url))
            .directory(VolumePublishFS.stagingPrefix + UUID().uuidString, create: true)
        let work = try staging.directory("work", create: true), new = try staging.directory("new", create: true)
        let url = work.url.appendingPathComponent("archive.tar"), bytes = Self.bytes(lengths.reduce(0, +))
        try bytes.write(to: url)
        let plan = try VolumePlan(totalLength: UInt64(bytes.count), schedule: .explicit(lengths.map(UInt64.init)), scheme: Self.scheme)
        XCTAssertEqual(plan.volumes.map(\.length), lengths.map(UInt64.init))
        var trace: [String] = [], outcome = Outcome()
        func checkCancellation() throws {
            let sizes = try ([url] + Self.files(in: new.url)).map { file in
                let size = try Self.size(file)
                return "\(file.lastPathComponent)=\(size)"
            }
            trace.append(sizes.joined(separator: " "))
            try onCheck(trace.count - 1, url)
        }
        do {
            outcome.digests = switch implementation {
            case .reference: try Reference.split(url, into: new.url, plan: plan, checkCancellation: checkCancellation)
            case .product: try VolumeSplitter.split(workURL: url, into: new, plan: plan, oldLayout: nil,
                                                    checkCancellation: checkCancellation).map(\.sha256)
            }
        } catch { outcome.error = String(describing: error) }
        outcome.trace = trace
        outcome.files = try Self.contents([url] + Self.files(in: new.url))
        return outcome
    }

    func testSplitMatchesTheReplacedLoop() throws {
        // 予定表は 0 byte の巻を作れないので、最も短い巻は 1 byte。
        for lengths in Self.sizes.dropFirst().map({ [$0] }) + [Self.lengths, Self.lengths.reversed()] {
            let outcome = try runSplit(.product, lengths: lengths), bytes = Self.bytes(lengths.reduce(0, +))
            XCTAssertEqual(outcome, try runSplit(.reference, lengths: lengths), "\(lengths)")
            XCTAssertNil(outcome.error, "\(lengths)")
            var offset = 0, expected = ["archive.tar": "0 " + Self.digest(Data())]
            for (index, length) in lengths.enumerated() {
                let digest = Self.digest(bytes.subdata(in: offset..<offset + length))
                XCTAssertEqual(outcome.digests[index], digest, "\(lengths) \(index)")
                expected[Self.scheme.fileName(forVolumeAt: index, count: lengths.count)] = "\(length) \(digest)"
                offset += length
            }
            XCTAssertEqual(outcome.files, expected, "\(lengths)")
            // 巻ごとに一回と、塊ごとに一回。
            XCTAssertEqual(outcome.trace.count, lengths.count + lengths.map(Self.chunks).reduce(0, +), "\(lengths)")
        }
    }

    func testSplitStopsAtEveryCancellationCheckOfTheReplacedLoop() throws {
        let lengths = Self.lengths
        for stop in 0..<lengths.count + lengths.map(Self.chunks).reduce(0, +) {
            func cancel(_ check: Int, _: URL) throws { if check == stop { throw CancellationError() } }
            let outcome = try runSplit(.product, lengths: lengths, onCheck: cancel)
            XCTAssertEqual(outcome, try runSplit(.reference, lengths: lengths, onCheck: cancel), "\(stop)")
            XCTAssertEqual(outcome.trace.count, stop + 1, "\(stop)")
            XCTAssertEqual(outcome.error, "CancellationError()", "\(stop)")
        }
    }

    func testSplitReportsAShortReadLikeTheReplacedLoop() throws {
        // 0 は巻の始め、1 と 2 が塊の前の確認。二つ目の塊の途中までしか無い作業書庫にする。
        func shrink(_ check: Int, _ url: URL) throws { if check == 2 { XCTAssertEqual(truncate(url.path, off_t(Self.chunk + 5)), 0) } }
        let outcome = try runSplit(.product, lengths: [2 * Self.chunk], onCheck: shrink)
        XCTAssertEqual(outcome, try runSplit(.reference, lengths: [2 * Self.chunk], onCheck: shrink))
        XCTAssertEqual(outcome.error, String(describing: VolumePublishError.system(EIO)))
        XCTAssertEqual(outcome.files["archive.tar.001"], "\(Self.chunk) \(Self.digest(Self.bytes(Self.chunk)))")
    }

    // MARK: 入力の連結

    private func runCopy(_ implementation: Implementation, lengths: [Int], hashes: Bool, wrongDigest: Int? = nil,
                         onRead: (Int, Progress, [URL]) -> Void = { _, _, _ in }) throws -> Outcome {
        let fixture = try ArchiveTestDirectory()
        defer { withExtendedLifetime(fixture) {} }
        let root = try volumePublishTestURL(fixture.url), bytes = Self.bytes(lengths.reduce(0, +))
        var volumes: [ArchiveVolumeLayout.Volume] = [], digests: [String?] = [], offset = 0
        for (index, length) in lengths.enumerated() {
            let url = root.appendingPathComponent(Self.scheme.fileName(forVolumeAt: index, count: lengths.count))
            let data = bytes.subdata(in: offset..<offset + length)
            try data.write(to: url)
            volumes.append(.init(url: url, length: UInt64(length)))
            digests.append(hashes ? Self.digest(index == wrongDigest ? Data() : data) : nil)
            offset += length
        }
        let work = root.appendingPathComponent("work"), progress = Progress(), urls = volumes.map(\.url)
        var trace: [String] = [], outcome = Outcome()
        func didRead(_ count: Int) {
            trace.append("\(count) work=\((try? Self.size(work)) ?? -1)")
            onRead(trace.count - 1, progress, urls)
        }
        do {
            switch implementation {
            case .reference:
                try Reference.copy(Array(zip(urls, digests)).map { (url: $0.0, sha256: $0.1) }, to: work,
                                   checkCancellation: { try progress.checkCancellation() }, didRead: didRead)
            case .product:
                let layout = ArchiveVolumeLayout(scheme: Self.scheme, volumes: volumes, openedVolumeIndex: 0)
                let expected = try ArchiveSetIdentity.capture(layout: layout)
                try ArchiveVolumeInput(layout: layout, expected: expected,
                    oldVolumes: zip(expected.volumes, digests).map { .init($0, sha256: $1) }, usesHashes: hashes)
                    .copy(to: work, progress: progress, didRead: didRead)
            }
        } catch { outcome.error = String(describing: error) }
        outcome.trace = trace
        outcome.files = try Self.contents(urls + [work])
        return outcome
    }

    func testInputCopyMatchesTheReplacedLoop() throws {
        for lengths in Self.sizes.map({ [$0] }) + [Self.lengths, Self.lengths.reversed(), [Self.chunk + 1, 0, 1]] {
            let bytes = Self.bytes(lengths.reduce(0, +))
            for hashes in [false, true] {
                let outcome = try runCopy(.product, lengths: lengths, hashes: hashes)
                XCTAssertEqual(outcome, try runCopy(.reference, lengths: lengths, hashes: hashes), "\(lengths) \(hashes)")
                XCTAssertNil(outcome.error, "\(lengths) \(hashes)")
                XCTAssertEqual(outcome.files["work"], "\(bytes.count) \(Self.digest(bytes))", "\(lengths) \(hashes)")
                XCTAssertEqual(outcome.trace.count, lengths.map(Self.chunks).reduce(0, +), "\(lengths) \(hashes)")
            }
        }
    }

    /// 通知の中で取り消すと、次の塊を読む前に止まる。最後の塊の後の確認も残っている。
    func testInputCopyStopsAfterEveryReadLikeTheReplacedLoop() throws {
        let lengths = Self.lengths
        for hashes in [false, true] {
            for stop in 0..<lengths.map(Self.chunks).reduce(0, +) {
                func cancel(_ read: Int, _ progress: Progress, _: [URL]) { if read == stop { progress.cancel() } }
                let outcome = try runCopy(.product, lengths: lengths, hashes: hashes, onRead: cancel)
                XCTAssertEqual(outcome, try runCopy(.reference, lengths: lengths, hashes: hashes, onRead: cancel), "\(hashes) \(stop)")
                XCTAssertEqual(outcome.trace.count, stop + 1, "\(hashes) \(stop)")
                XCTAssertEqual(outcome.error, "CancellationError()", "\(hashes) \(stop)")
            }
        }
    }

    func testInputCopyRejectsAWrongDigestAfterReadingThatVolume() throws {
        let lengths = Self.lengths
        for index in lengths.indices {
            let outcome = try runCopy(.product, lengths: lengths, hashes: true, wrongDigest: index)
            XCTAssertEqual(outcome, try runCopy(.reference, lengths: lengths, hashes: true, wrongDigest: index), "\(index)")
            XCTAssertEqual(outcome.error, String(describing: VolumePublishError.setChanged), "\(index)")
            XCTAssertEqual(outcome.trace.count, lengths.prefix(index + 1).map(Self.chunks).reduce(0, +), "\(index)")
        }
    }

    func testInputCopyReportsAShortReadLikeTheReplacedLoop() throws {
        func shrink(_ read: Int, _: Progress, _ urls: [URL]) {
            if read == 0 { XCTAssertEqual(truncate(urls[0].path, off_t(Self.chunk + 5)), 0) }
        }
        for hashes in [false, true] {
            let outcome = try runCopy(.product, lengths: [2 * Self.chunk, 1], hashes: hashes, onRead: shrink)
            XCTAssertEqual(outcome, try runCopy(.reference, lengths: [2 * Self.chunk, 1], hashes: hashes, onRead: shrink), "\(hashes)")
            XCTAssertEqual(outcome.error, String(describing: VolumePublishError.system(EIO)), "\(hashes)")
            XCTAssertEqual(outcome.trace, ["\(Self.chunk) work=\(Self.chunk)"], "\(hashes)")
        }
    }
}
