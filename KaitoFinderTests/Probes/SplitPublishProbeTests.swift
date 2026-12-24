import Darwin
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// 多数の巻からなる分割セットの公開と回復で、全文 hash の証明・退避と配置・ファイル協調の待ちが占める時間を測る。
/// KAITOFINDER_PERFORMANCE_PROBES=1 に加えて書庫の大きさを渡したときだけ動く。
/// - KAITOFINDER_PROBE_SPLIT_PUBLISH_MIB: 書庫の内容の大きさ（MiB）
/// - KAITOFINDER_PROBE_SPLIT_PUBLISH_VOLUMES: 巻の数（既定 100、2〜128）
/// - KAITOFINDER_PROBE_SPLIT_PUBLISH_TARGETS: 公開先。カンマか空白で区切る（既定 apfs,exfat）。
///   apfs は一時フォルダのある volume、apfs-image と exfat は hdiutil で作るディスクイメージ
/// - KAITOFINDER_PROBE_ITERATIONS: 繰り返す回数（既定 3）。先頭に、旧巻の無い公開を暖機として 1 回（iteration 0）足す
///
/// 空き容量は一時フォルダの volume に、書庫のほか、apfs で書庫の 2 倍、イメージで 3 倍 + 512 MiB が要る（公開先は一つずつ使う）。
/// 出力は `PROBE-SPLIT-PUBLISH` の行。share_pct は同じ公開（または回復）の total に対する割合で、
/// 段階に含めない処理（journal・同期・索引・後片付け）があるので、合計は 100 にならない。
nonisolated final class SplitPublishProbeTests: XCTestCase {
    #if DEBUG
    private enum Target: String { case apfs, apfsImage = "apfs-image", exfat }

    private struct Configuration {
        let payloadMiB: Int
        let volumes: Int
        let targets: [Target]
        let iterations: Int

        init(environment: [String: String] = ProcessInfo.processInfo.environment) throws {
            let prefix = "KAITOFINDER_PROBE_SPLIT_PUBLISH_"
            guard TestEnvironment.isEnabled(.performanceProbes, in: environment), let size = environment[prefix + "MIB"] else {
                throw XCTSkip("Set KAITOFINDER_PERFORMANCE_PROBES=1 and \(prefix)MIB to run this probe")
            }
            func number(_ text: String, _ range: ClosedRange<Int>) throws -> Int {
                guard let value = Int(text), range.contains(value) else { throw SplitPublishProbeTests.failure("\(text) is not in \(range)") }
                return value
            }
            payloadMiB = try number(size, 1...1_048_576)
            volumes = try number(environment[prefix + "VOLUMES"] ?? "100", 2...128)
            iterations = try number(environment["KAITOFINDER_PROBE_ITERATIONS"] ?? "3", 1...1_000)
            targets = try (environment[prefix + "TARGETS"] ?? "apfs,exfat").split { $0 == "," || $0.isWhitespace }.map {
                guard let target = Target(rawValue: String($0)) else { throw SplitPublishProbeTests.failure("Unknown target: \($0)") }
                return target
            }
        }
    }

    private final class Stages: Sendable {
        private let measured = Mutex<[ArchiveStageDiagnostics.Stage: (calls: Int, duration: Duration)]>([:])

        func record(_ event: ArchiveStageDiagnostics.Event) {
            guard case .ended(_, let stage, let duration) = event else { return }
            measured.withLock { $0[stage] = (($0[stage]?.calls ?? 0) + 1, ($0[stage]?.duration ?? .zero) + duration) }
        }

        func print(_ prefix: [String], required: [ArchiveStageDiagnostics.Stage]) {
            let measured = self.measured.withLock { $0 }
            for stage in required where measured[stage] == nil { XCTFail("Missing stage: \(stage.rawValue)") }
            let total = measured[.total].map { SplitPublishProbeTests.milliseconds($0.duration) } ?? 0
            for (stage, value) in measured.sorted(by: { $0.value.duration > $1.value.duration }) {
                let duration = SplitPublishProbeTests.milliseconds(value.duration)
                ArchiveProbeTrace.line((["PROBE-SPLIT-PUBLISH", "1"] + prefix + [stage.rawValue, String(value.calls),
                    SplitPublishProbeTests.decimal(duration, digits: 3),
                    SplitPublishProbeTests.decimal(total > 0 ? duration / total * 100 : 0, digits: 1)]).joined(separator: "\t"))
            }
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "SplitPublishProbeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
    private static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000 + Double(duration.components.attoseconds) / 1e15
    }
    private static func decimal(_ value: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    /// 同じ書庫を繰り返し公開する。セットの中身は毎回同じだが、巻は毎回新しいファイルになる。
    private struct Publisher {
        let target: Target
        let root: URL
        let fileSystem: String
        let archive: URL
        let length: UInt64
        let schedule: VolumePlan.Schedule
        let index: RecoverableWorkIndex
        let metadata: ArchiveVolumeMetadataStore
        var current: (layout: ArchiveVolumeLayout, identity: ArchiveSetIdentity)?

        func begin(fault: @escaping @Sendable (VolumePublishStep) throws -> Void = { _ in }) throws -> VolumeSetPublication {
            var target = if let current {
                VolumeSetTarget(parent: root, layout: current.layout, expected: current.identity, schedule: schedule, allowHazardousVolume: true)
            } else {
                VolumeSetTarget(parent: root, newSetScheme: .numbered(stem: "probe.tar", width: 3), schedule: schedule, allowHazardousVolume: true)
            }
            // 旧巻を消す公開は、消す直前にも配置した新巻の全文 hash を取り直す（split_dispose_proof）。
            target.oldVolumeDisposal = .remove
            target.writesVolumeMetadata = true
            let publication = try VolumeSetPublication.begin(target, estimatedOutputLength: length, index: index,
                                                             metadataStore: metadata, fault: fault)
            try Data(contentsOf: archive, options: .alwaysMapped).write(to: publication.workURL)
            return publication
        }

        func measure<Value>(_ operation: String, iteration: Int, required: [ArchiveStageDiagnostics.Stage],
                            _ body: () throws -> Value) throws -> Value {
            let stages = Stages()
            let value = try ArchiveStageDiagnostics.observer.withValue({ stages.record($0) }) {
                try ArchiveStageDiagnostics.measure(.total) { try body() }
            }
            stages.print([target.rawValue, fileSystem, operation, String(iteration), String(current?.layout.volumes.count ?? 0),
                          String(length)], required: required + [.total])
            return value
        }

        mutating func publish(iteration: Int) throws {
            let publication = try begin(), replaces = current != nil
            defer { publication.cancel() }
            let published = try measure(replaces ? "replace" : "create", iteration: iteration,
                required: [.splitCopy, .splitStagedProof, .splitCoordinationWait, .splitRetirePlace, .splitPlacedProof]
                    + (replaces ? [.splitDisposeProof] : [])) {
                try publication.publish(progress: Progress()) { XCTAssertEqual($0.entries.count, SplitPublishProbeTests.entryCount) }
            }
            XCTAssertNil(published.cleanupFailure)
            XCTAssertEqual(published.oldVolumesDisposal, replaces ? .removed : .none)
            current = (published.layout, published.identity)
        }

        /// 旧巻をすべて退避したところで抜けた公開を回復する。回復もファイル協調を取ってから新巻を配置する。
        func recover(iteration: Int) throws {
            var publication: VolumeSetPublication? = try begin { if $0 == .s7 { throw SimulatedCrash() } }
            let staging = publication!.stagingURL
            XCTAssertThrowsError(try publication!.publish(progress: Progress())) { XCTAssertTrue($0 is SimulatedCrash, "\($0)") }
            publication = nil
            let result = try measure("recover", iteration: iteration, required: [.splitRecoveryCoordinationWait]) {
                VolumePublishRecovery(index: index, metadataStore: metadata).recover(staging: staging)
            }
            guard case .recovered(_, .forward, .removed) = result else { throw SplitPublishProbeTests.failure("\(result)") }
        }
    }

    private static let entryCount = 64

    private static func makeArchive(payloadMiB: Int, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("source.tar"), size = payloadMiB * 1_048_576 / entryCount
        let writer = try ArchiveWriter.create(url: url, format: .tar)
        for index in 0..<entryCount {
            try autoreleasepool {
                try writer.add(data: ArchiveProbePayload.data(file: index, size: size), as: ArchiveProbeFixture.payloadPath(index))
            }
        }
        try writer.finish()
        return url
    }

    private func measure(_ target: Target, configuration: Configuration, archive: URL, length: UInt64) throws {
        let support = try ArchiveTestDirectory(), base = try volumePublishTestURL(support.url)
        let disk: VolumePublishTestDisk?
        if target == .apfs { disk = nil } else {
            // 旧巻・作業書庫・新巻が同時に並ぶ分と、管理領域の余裕。
            disk = try VolumePublishTestDisk(target == .exfat ? "ExFAT" : "APFS", size: "\(length * 3 / 1_048_576 + 512)m")
        }
        defer { try? disk?.detach() }
        let root = (disk?.mount ?? base).appendingPathComponent("set", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let fileSystem = try VolumePublishFS.volumeInfo(VolumePublishDirectory(root)).fileSystem
        var publisher = Publisher(target: target, root: root, fileSystem: fileSystem, archive: archive, length: length,
            schedule: .uniform(size: (length + UInt64(configuration.volumes) - 1) / UInt64(configuration.volumes)),
            index: RecoverableWorkIndex(fileURL: base.appendingPathComponent("support/index.json")),
            metadata: ArchiveVolumeMetadataStore(fileURL: base.appendingPathComponent("support/metadata.json")))
        for iteration in 0...configuration.iterations { try publisher.publish(iteration: iteration) }
        XCTAssertEqual(publisher.current?.layout.volumes.count, configuration.volumes)
        // 回復した後のセットは識別子が変わるので、回復は最後に一度だけ測る。
        try publisher.recover(iteration: 1)
        XCTAssertTrue(try publisher.index.entries().isEmpty)
    }
    #endif

    func testSplitPublicationWhenEnabled() throws {
        #if DEBUG
        let configuration = try Configuration(), directory = try ArchiveTestDirectory()
        let archive = try Self.makeArchive(payloadMiB: configuration.payloadMiB, in: directory.url)
        let length = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber).uint64Value
        ArchiveProbeTrace.line("PROBE-SPLIT-PUBLISH-HEADER\tversion\ttarget\tfilesystem\toperation\titeration\told_volumes\tarchive_bytes\tstage\tcalls\tduration_ms\tshare_pct")
        for target in configuration.targets { try measure(target, configuration: configuration, archive: archive, length: length) }
        #else
        throw XCTSkip("Stage probes require DEBUG")
        #endif
    }
}
