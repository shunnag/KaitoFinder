import Foundation
import GyoshukuKit
import KaitoKit
import XCTest
@testable import KaitoFinder

/// ArchiveOutputProjection の照合結果（合格か、失敗ならその値）を、期待と実際の一覧を乱数で崩しながら、
/// 多重集合だけで照合していた実装の写し（Reference）と比べる。順序まで照合する `.update` は対象外。
nonisolated final class OutputProjectionFastPathTests: XCTestCase {
    /// 順序どおりの照合を加える前の `validationFailure(entries:)`。
    private enum Reference {
        struct Shape: Hashable {
            let key: String
            let kind: EntryKind
            init(name: String, kind: EntryKind) { key = ArchiveEditPlan.key(name); self.kind = kind }
        }
        struct Sized: Hashable { let shape: Shape; let size: UInt64? }

        static func failure(_ projection: ArchiveOutputProjection, _ actual: [ArchiveEntry]) -> ArchiveVerificationFailure? {
            sevenZipFailure(projection, actual) ?? multisetFailure(projection, actual)
        }

        static func sevenZipFailure(_ projection: ArchiveOutputProjection, _ actual: [ArchiveEntry]) -> ArchiveVerificationFailure? {
            guard let encryption = projection.sevenZipEncryption else { return nil }
            for entry in actual {
                let encrypted = entry.formatSpecific["emptyStream"] == "false" && encryption
                guard entry.isEncrypted == encrypted else {
                    return .encryption(index: entry.index, expected: encrypted ? "7z AES" : "none",
                                       actual: entry.formatSpecific["encryption"], isEncrypted: entry.isEncrypted)
                }
            }
            return nil
        }

        static func multisetFailure(_ projection: ArchiveOutputProjection, _ actual: [ArchiveEntry]) -> ArchiveVerificationFailure? {
            let entries = projection.entries
            var carried: [Sized: Int] = [:], added: [Shape: Int] = [:]
            for entry in entries {
                let shape = Shape(name: entry.name, kind: entry.kind)
                if entry.isAddition { added[shape, default: 0] += 1 }
                else { carried[Sized(shape: shape, size: entry.size), default: 0] += 1 }
            }
            func firstRemaining(key: String? = nil) -> ArchiveVerificationFailure.Entry? {
                for (index, entry) in entries.enumerated() {
                    let shape = Shape(name: entry.name, kind: entry.kind)
                    if let key, shape.key != key { continue }
                    if entry.isAddition ? added[shape] != nil : carried[Sized(shape: shape, size: entry.size)] != nil {
                        return .init(index: index, name: entry.name, kind: String(describing: entry.kind), size: entry.size)
                    }
                }
                return nil
            }
            for entry in actual {
                if let zipEncryption = projection.zipEncryption {
                    let expected: ArchiveOutputProjection.ExpectedZipEncryption = entry.kind == .file ? zipEncryption : .none
                    guard entry.isEncrypted == (expected != .none), entry.formatSpecific["encryption"] == expected.rawValue else {
                        return .encryption(index: entry.index, expected: expected.rawValue,
                            actual: entry.formatSpecific["encryption"], isEncrypted: entry.isEncrypted)
                    }
                }
                let shape = Shape(name: entry.name, kind: entry.kind)
                let sized = Sized(shape: shape, size: entry.uncompressedSize)
                if let count = carried[sized] {
                    if count == 1 { carried.removeValue(forKey: sized) } else { carried[sized] = count - 1 }
                } else if let count = added[shape] {
                    if count == 1 { added.removeValue(forKey: shape) } else { added[shape] = count - 1 }
                } else {
                    return .projection(expected: firstRemaining(key: shape.key) ?? firstRemaining(),
                        actual: .init(index: entry.index, name: entry.name, kind: String(describing: entry.kind), size: entry.uncompressedSize))
                }
            }
            guard carried.isEmpty, added.isEmpty else { return .projection(expected: firstRemaining(), actual: nil) }
            return nil
        }
    }

    private enum Protection: CaseIterable { case unchecked, none, zipCrypto, aes256, sevenZipOff, sevenZipOn }
    private enum Change: CaseIterable {
        case equal, reordered, renamed, equivalentName, sizeChanged, sizeUnknown, kindChanged, encryptionChanged, dropped, appended, duplicated
    }

    private struct Random {
        var state: UInt64
        mutating func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(max(1, bound)))
        }
        mutating func pick<Element>(_ values: [Element]) -> Element { values[next(values.count)] }
    }

    private struct Item {
        var name: String
        var kind: EntryKind
        var size: UInt64?
        var encrypted = false
        var method: String?
        var emptyStream = "true"
    }

    /// 同じ表示名になる綴り（先頭の ./、末尾の /、NFC と NFD）を混ぜ、同名項目も作る。
    private static let names = ["a", "./a", "b", "b/", "dir/", "dir/x", "./dir/x", "caf\u{E9}", "cafe\u{301}", "日本語/項目.txt", "z"]
    private static let kinds: [EntryKind] = [.file, .file, .file, .directory, .symlink, .hardlink, .other]

    private func protect(_ item: Item, _ protection: Protection) -> Item {
        var item = item
        switch protection {
        case .unchecked: break
        case .none: item.method = "none"
        case .zipCrypto, .aes256:
            item.encrypted = item.kind == .file
            item.method = item.kind == .file ? protection == .zipCrypto ? "ZipCrypto" : "AES-256" : "none"
        case .sevenZipOff, .sevenZipOn:
            item.emptyStream = item.kind == .file && item.size != 0 ? "false" : "true"
            item.encrypted = protection == .sevenZipOn && item.emptyStream == "false"
            item.method = item.encrypted ? "AES-256" : nil
        }
        return item
    }

    private func entry(_ item: Item, index: Int) -> ArchiveEntry {
        var metadata = ["emptyStream": item.emptyStream]
        metadata["encryption"] = item.method
        return archiveColumnEntry(item.name, index: index, kind: item.kind, size: item.size, encrypted: item.encrypted,
                                  pathComponents: ArchivePath.components(item.name), formatSpecific: metadata)
    }

    private func projection(_ random: inout Random, _ protection: Protection) -> ArchiveOutputProjection {
        let existing = (0..<random.next(9)).map { index in
            entry(Item(name: random.pick(Self.names), kind: random.pick(Self.kinds), size: random.pick([0, 1, 2, nil])), index: index)
        }
        let additions = (0..<random.next(5)).map { _ in
            ArchiveOutputProjection.Entry(adding: random.pick(Self.names), kind: random.pick([.file, .file, .directory, .symlink]))
        }
        let removing = existing.indices.filter { _ in random.next(6) == 0 }
        let mode = random.pick([ArchiveCapabilities.Mode.inPlace, .rewrite(.zip), .rewrite(.tar), .rewrite(.sevenZip)])
        let zip: ArchiveOutputProjection.ExpectedZipEncryption? = switch protection {
        case .none: ArchiveOutputProjection.ExpectedZipEncryption.none
        case .zipCrypto: .zipCrypto
        case .aes256: .aes256
        case .unchecked, .sevenZipOff, .sevenZipOn: nil
        }
        let sevenZip: Bool? = switch protection { case .sevenZipOff: false; case .sevenZipOn: true; default: nil }
        return ArchiveOutputProjection(existing: existing, removing: Array(removing), additions: additions, mode: mode,
                                       zipEncryption: zip, sevenZipEncryption: sevenZip)
    }

    private func apply(_ change: Change, to items: inout [Item], _ random: inout Random) {
        if change == .appended { items.insert(Item(name: random.pick(Self.names), kind: .file, size: 1), at: random.next(items.count + 1)); return }
        guard !items.isEmpty else { return }
        let index = random.next(items.count)
        switch change {
        case .equal, .appended: break
        case .reordered: items.swapAt(index, random.next(items.count))
        case .renamed: items[index].name += "-renamed"
        case .equivalentName:
            let name = items[index].name
            items[index].name = random.pick(["./" + name, name.hasSuffix("/") ? String(name.dropLast()) : name + "/",
                                             name.decomposedStringWithCanonicalMapping, name.precomposedStringWithCanonicalMapping])
        case .sizeChanged: items[index].size = (items[index].size ?? 0) + 1
        case .sizeUnknown: items[index].size = nil
        case .kindChanged: items[index].kind = random.pick(Self.kinds)
        case .encryptionChanged:
            if random.next(2) == 0 { items[index].encrypted.toggle() } else { items[index].method = random.pick(["AES-256", "ZipCrypto", "none", nil]) }
        case .dropped: items.remove(at: index)
        case .duplicated: items.insert(items[index], at: random.next(items.count + 1))
        }
    }

    func testRandomizedListsMatchMultisetValidationIncludingFailureValues() {
        var random = Random(state: 2026_12_22), passed = 0, projections = 0, encryptions = 0
        for round in 0..<600 {
            for protection in Protection.allCases {
                let projection = projection(&random, protection)
                for change in Change.allCases {
                    var items = projection.entries.map { expected in
                        // 追加はサイズを問わない。
                        protect(Item(name: expected.name, kind: expected.kind,
                                     size: expected.isAddition ? random.pick([0, 1, 7, nil]) : expected.size), protection)
                    }
                    for _ in 0...random.next(3) { apply(change, to: &items, &random) }
                    let actual = items.enumerated().map { entry($0.element, index: $0.offset) }
                    let result = projection.validationFailure(entries: actual)
                    XCTAssertEqual(result, Reference.failure(projection, actual), "\(round) \(protection) \(change)")
                    XCTAssertEqual(result, Reference.sevenZipFailure(projection, actual) ?? projection.multisetValidationFailure(actual),
                                   "\(round) \(protection) \(change)")
                    if change == .equal { XCTAssertNil(result, "\(round) \(protection)") }
                    switch result {
                    case nil: passed += 1
                    case .projection: projections += 1
                    case .encryption: encryptions += 1
                    default: XCTFail("Unexpected failure: \(String(describing: result))")
                    }
                }
            }
        }
        // 三つの結果がどれも十分に現れる乱数列であることも確かめる。
        XCTAssertGreaterThan(passed, 1_000)
        XCTAssertGreaterThan(projections, 1_000)
        XCTAssertGreaterThan(encryptions, 1_000)
    }

    #if DEBUG
    func testOnlyListsMatchingInOrderSkipNameKeys() {
        let existing = (0..<100).map { archiveColumnEntry("dir/file\($0)", index: $0, size: UInt64($0)) }
        let projection = ArchiveOutputProjection(existing: existing, additions: [.init(adding: "added", kind: .file)], mode: .inPlace)
        let matching = existing + [archiveColumnEntry("added", index: 100, size: 7)]
        func keys(_ actual: [ArchiveEntry]) -> Int {
            let counter = ArchiveTestCounter()
            ArchiveTestCounters.editPlanKeys.withValue(counter) { XCTAssertNil(projection.validationFailure(entries: actual)) }
            return counter.value
        }
        XCTAssertEqual(keys(matching), 0)
        XCTAssertGreaterThan(keys(Array(matching.reversed())), 0)
        XCTAssertGreaterThan(keys(existing + [archiveColumnEntry("./added", index: 100, size: 7)]), 0)
    }
    #endif

    func testAdditionsAndCarriedItemsWithTheSameNameMatchInEitherOrder() {
        let carried = archiveColumnEntry("same", index: 0, size: 5)
        let projection = ArchiveOutputProjection(existing: [carried], additions: [.init(adding: "same", kind: .file)], mode: .inPlace)
        for (sizes, passes): ([UInt64], Bool) in [([5, 9], true), ([9, 5], true), ([5, 5], true), ([9, 9], false), ([5], false), ([5, 9, 5], false)] {
            let actual = sizes.enumerated().map { archiveColumnEntry("same", index: $0.offset, size: $0.element) }
            let result = projection.validationFailure(entries: actual)
            XCTAssertEqual(result, Reference.failure(projection, actual), "\(sizes)")
            XCTAssertEqual(result == nil, passes, "\(sizes)")
        }
    }
}
