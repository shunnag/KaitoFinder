import Darwin
import Foundation
import Synchronization
import XCTest
@testable import KaitoFinder

/// 予約した file の退避物が、clone でも読み書きの複製でも同じ属性（xattr・mode・時刻・flag）を持つことを確かめる。
nonisolated final class StagingSnapshotCloneTests: XCTestCase {
    private struct Attributes: Equatable {
        let mode: UInt16
        let flags: UInt32
        let accessed: [Int]
        let modified: [Int]
        let xattrs: [String: Data]

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw ExtractionFailure.system(errno) }
            mode = info.st_mode & 0o7777
            flags = info.st_flags
            accessed = [info.st_atimespec.tv_sec, info.st_atimespec.tv_nsec]
            modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
            xattrs = try StagingSnapshotCloneTests.extendedAttributes(url)
        }
    }

    private static func extendedAttributes(_ url: URL) throws -> [String: Data] {
        let size = listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
        guard size >= 0 else { throw ExtractionFailure.system(errno) }
        var names = [CChar](repeating: 0, count: size)
        let count = names.withUnsafeMutableBufferPointer { listxattr(url.path, $0.baseAddress, $0.count, XATTR_NOFOLLOW) }
        guard count >= 0 else { throw ExtractionFailure.system(errno) }
        var result: [String: Data] = [:]
        for bytes in names.prefix(count).split(separator: 0) {
            let name = String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            // 作成したプロセスに応じて kernel が付ける印。複製の経路とは関係がない。
            if name == "com.apple.provenance" { continue }
            let size = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
            guard size >= 0 else { throw ExtractionFailure.system(errno) }
            var value = Data(count: size)
            let count = value.withUnsafeMutableBytes { getxattr(url.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
            guard count >= 0 else { throw ExtractionFailure.system(errno) }
            result[name] = Data(value.prefix(count))
        }
        return result
    }

    private static let quarantine = Data("0081;12345678;StagingSnapshotCloneTests;".utf8)

    private func attributes(quarantined: Bool) throws -> [String: Data] {
        var values = [
            "com.apple.metadata:_kMDItemUserTags": try PropertyListSerialization.data(fromPropertyList: ["Blue\n4"], format: .binary, options: 0),
            "com.apple.FinderInfo": Data([0x54, 0x45, 0x58, 0x54] + [UInt8](repeating: 0, count: 28)),
            "com.apple.ResourceFork": Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }),
            "com.example.kaitofinder.empty": Data(),
            "com.example.kaitofinder.binary": Data([0, 1, 0xff, 0])
        ]
        if quarantined { values[ExtractionQuarantine.name] = Self.quarantine }
        return values
    }

    private func set(_ values: [String: Data], on url: URL) throws {
        for (name, value) in values {
            let status = value.withUnsafeBytes { setxattr(url.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
            guard status == 0 else { throw ExtractionFailure.system(errno) }
        }
    }

    private func setTimes(_ url: URL) throws {
        var times = [timespec(tv_sec: 1_700_000_100, tv_nsec: 987_654_321), timespec(tv_sec: 1_700_000_000, tv_nsec: 123_456_789)]
        guard utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW) == 0 else { throw ExtractionFailure.system(errno) }
    }

    /// 退避して属性を読む。読み出しで進む atime を揃えるため、時刻は毎回付け直す。
    private func stage(_ source: URL, in directory: URL, allowsClone: Bool) throws -> (url: URL, attributes: Attributes) {
        try setTimes(source)
        let target = directory.appendingPathComponent(UUID().uuidString), copied = Mutex(0)
        try StagingRegistry.copySnapshot(from: source, to: target, isDirectory: false, allowsClone: allowsClone,
                                         didCopy: { count in copied.withLock { $0 += count } })
        if allowsClone, copied.withLock({ $0 }) > 0 { throw XCTSkip("この volume は clone に対応しない") }
        if !allowsClone { XCTAssertGreaterThan(copied.withLock { $0 }, 0) }
        return (target, try Attributes(target))
    }

    func testClonedFileHasSameAttributesAsCopiedFile() throws {
        let directory = try ArchiveTestDirectory(), contents = Data("payload".utf8)
        for mode: mode_t in [0o600, 0o644, 0o751, 0o4755, 0o2755, 0o6711] {
            for quarantined in [false, true] {
                for values in [[:], try attributes(quarantined: quarantined)] {
                    let source = directory.url.appendingPathComponent(UUID().uuidString)
                    try contents.write(to: source)
                    try set(values, on: source)
                    XCTAssertEqual(chmod(source.path, mode), 0)
                    let cloned = try stage(source, in: directory.url, allowsClone: true)
                    let copied = try stage(source, in: directory.url, allowsClone: false)
                    let context = String(mode, radix: 8) + " \(values.count)"
                    XCTAssertEqual(cloned.attributes, copied.attributes, context)
                    XCTAssertEqual(cloned.attributes.mode, UInt16(mode), context)
                    XCTAssertEqual(cloned.attributes.flags, 0, context)
                    XCTAssertEqual(cloned.attributes.accessed, [1_700_000_100, 987_654_321], context)
                    XCTAssertEqual(cloned.attributes.modified, [1_700_000_000, 123_456_789], context)
                    XCTAssertEqual(cloned.attributes.xattrs, try Self.extendedAttributes(source), context)
                    XCTAssertEqual(Set(cloned.attributes.xattrs.keys), Set(values.keys), context)
                    XCTAssertEqual(try Data(contentsOf: cloned.url), contents)
                    XCTAssertEqual(try Data(contentsOf: copied.url), contents)
                }
            }
        }
    }

    private func assertReadOnlyFileKeepsAttributes(quarantined: Bool) throws {
        let directory = try ArchiveTestDirectory(), source = directory.url.appendingPathComponent("read-only")
        let values = try attributes(quarantined: quarantined)
        try Data("payload".utf8).write(to: source)
        try set(values, on: source)
        XCTAssertEqual(chmod(source.path, 0o444), 0)
        for allowsClone in [true, false] {
            let staged = try stage(source, in: directory.url, allowsClone: allowsClone).attributes
            XCTAssertEqual(staged.mode, 0o444, "clone=\(allowsClone)")
            XCTAssertEqual(staged.xattrs, values, "clone=\(allowsClone)")
        }
    }

    func testReadOnlyFileKeepsExtendedAttributesInBothRoutes() throws {
        try assertReadOnlyFileKeepsAttributes(quarantined: false)
    }

    /// clone へ quarantine を付け直すと、書き込みを許さない mode では EACCES になり、予約全体が失敗していた。
    func testReadOnlyQuarantinedFileIsStagedInBothRoutes() throws {
        try assertReadOnlyFileKeepsAttributes(quarantined: true)
    }

    func testFoldersAndSymlinksStillReceiveExtendedAttributes() throws {
        let directory = try ArchiveTestDirectory(), folder = directory.url.appendingPathComponent("folder")
        let link = directory.url.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "folder")
        let values = ["com.example.kaitofinder.binary": Data([0, 1, 0xff, 0])]
        for (source, isDirectory) in [(folder, true), (link, false)] {
            try set(values, on: source)
            try setTimes(source)
            let target = directory.url.appendingPathComponent(UUID().uuidString)
            try StagingRegistry.copySnapshot(from: source, to: target, isDirectory: isDirectory)
            let staged = try Attributes(target)
            XCTAssertEqual(staged.xattrs, values)
            XCTAssertEqual(staged.modified, [1_700_000_000, 123_456_789])
        }
    }
}
