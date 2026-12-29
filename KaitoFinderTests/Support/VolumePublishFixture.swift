import AppKit
import CryptoKit
import Darwin
import Foundation
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

/// Foundation は解決後にも /private を省くことがある。NOFOLLOW の試験には POSIX の実パスを渡す。
nonisolated func volumePublishTestURL(_ url: URL) throws -> URL {
    guard let path = realpath(url.path, nil) else { throw VolumePublishError.system(errno) }
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path), isDirectory: true)
}

/// hdiutil で作って mount する検査用のボリューム。hdiutil の失敗はアサーションにせず、
/// ディスク作成が許可されない環境ではテストを XCTSkip にする。
nonisolated final class VolumePublishTestDisk: Sendable {
    let directory: ArchiveTestDirectory
    let image: URL
    private let mountLocation: Mutex<URL>
    var mount: URL { mountLocation.withLock { $0 } }
    let fileSystem: String
    private let attached = Mutex(false)

    /// `size` は hdiutil create -size の値。APFS と HFS+ には各利用者の .Trashes も用意する。
    init(_ fileSystem: String, size: String = "128m") throws {
        directory = try ArchiveTestDirectory()
        let base = try volumePublishTestURL(directory.url)
        image = base.appendingPathComponent("volume.dmg")
        mountLocation = Mutex(base.appendingPathComponent("mount"))
        self.fileSystem = fileSystem
        let create = ["create", "-size", size, "-fs", fileSystem, "-volname", "KFPUBLISH", image.path]
        // 直前に解放された device の番号を使い回すと、newfs_* が /dev/rdisk を開いたまま進まず、create が終わらないことがある。
        // 一度だけ作り直す。
        if try !finishes(create) {
            try? FileManager.default.removeItem(at: image)
            try command(create)
        }
        try attach()
        do {
            if fileSystem == "APFS" || fileSystem == "HFS+" {
                let trash = mount.appendingPathComponent(".Trashes", isDirectory: true)
                try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
                guard chmod(trash.path, 0o1777) == 0 else { throw VolumePublishError.system(errno) }
                try FileManager.default.createDirectory(at: trash.appendingPathComponent(String(geteuid())),
                    withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
        } catch { try? detach(); throw error }
    }
    /// hdiutil の一回の実行を待つ上限。
    private static let timeLimit = DispatchTimeInterval.seconds(60)
    private func command(_ arguments: [String]) throws {
        guard try finishes(arguments) else { throw XCTSkip("hdiutil \(arguments.first ?? "") が終わらないので止めました") }
    }
    /// hdiutil を実行する。`timeLimit` までに終わらなければ、止めて false を返す。
    private func finishes(_ arguments: [String]) throws -> Bool {
        let process = Process(), finished = DispatchSemaphore(value: 0)
        // 出力は file で受ける。pipe を読みながらでは、終わるまで main run loop を回せない。
        let log = directory.url.appendingPathComponent("hdiutil.log")
        try Data().write(to: log)
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        process.executableURL = URL(fileURLWithPath: ExternalTool.hdiutil)
        process.arguments = arguments
        process.standardOutput = output; process.standardError = output
        // deinit からも呼ばれるので、self を捕まえない。
        process.terminationHandler = { _ in finished.signal() }
        let started = ContinuousClock.now
        defer { reportDuration(of: arguments.first ?? "", since: started) }
        do { try process.run() } catch { throw XCTSkip("hdiutil を起動できません: \(error)") }
        guard Self.wait(for: finished, answeringUnmountApproval: arguments.first == "detach") else {
            Self.stop(process, finished)
            return false
        }
        guard process.terminationStatus == 0 else {
            let message = String(decoding: try Data(contentsOf: log), as: UTF8.self)
            throw XCTSkip("hdiutil \(arguments.first ?? "") を実行できません: \(message)")
        }
        return true
    }
    /// 終わらない hdiutil と、その子孫（diskimages-helper・newfs_*）だけを止める。newfs_* は別の process group で動き、
    /// diskimages-helper は SIGTERM を無視するので、親がいるうちに親子関係でたどって SIGKILL を送る。
    private static func stop(_ process: Process, _ finished: DispatchSemaphore) {
        guard process.isRunning else { return }
        for pid in descendants(of: process.processIdentifier) + [process.processIdentifier] { kill(pid, SIGKILL) }
        _ = finished.wait(timeout: .now() + .seconds(5))
    }
    private static func descendants(of pid: pid_t) -> [pid_t] {
        var children = [pid_t](repeating: 0, count: 64)
        proc_listchildpids(pid, &children, Int32(MemoryLayout<pid_t>.stride * children.count))
        return children.filter { $0 > 0 }.flatMap { descendants(of: $0) + [$0] }
    }
    /// hdiutil の終了を `timeLimit` まで待ち、終わったかを返す。`answersApproval` なら、main thread で待つ間は main run loop を回す。
    ///
    /// main thread を止めて待つと、diskarbitrationd が unmount の承認への返事を待ち、detach のたびに 10 秒かかる（実測）。
    /// main run loop を回せば待たされない。AppDelegate が NSWorkspace の通知を観測するので、AppKit が main run loop に
    /// DiskArbitration の session を持つためと考えられる。それ以外の thread で待つ間は、main run loop が自分で答える。
    ///
    /// session の source は common mode にある。回すのは eventTracking にして、default mode だけの timer や要求は進めない。
    /// main queue に溜まった仕事は、同期のテストでは進む。main actor の async なテストでは、main queue の仕事の中で待つので進まない。
    private static func wait(for finished: DispatchSemaphore, answeringUnmountApproval answersApproval: Bool) -> Bool {
        let deadline = DispatchTime.now() + timeLimit
        guard answersApproval, Thread.isMainThread else { return finished.wait(timeout: deadline) == .success }
        let mode = CFRunLoopMode(rawValue: RunLoop.Mode.eventTracking.rawValue as CFString)
        while finished.wait(timeout: .now() + .milliseconds(5)) == .timedOut {
            guard DispatchTime.now() < deadline else { return false }
            CFRunLoopRunInMode(mode, 0.02, true)
        }
        return true
    }
    /// KAITOFINDER_PROBE_DISK=1 のとき、hdiutil の呼び出しごとに（失敗しても）
    /// `PROBE-DISK create|attach|detach <ファイルシステム> <ミリ秒>` を 1 行出す。ファイルシステムの名前は空白を含みうる。
    private func reportDuration(of command: String, since started: ContinuousClock.Instant) {
        guard ProcessInfo.processInfo.environment["KAITOFINDER_PROBE_DISK"] == "1" else { return }
        let elapsed = started.duration(to: .now).components
        let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
        let line = "PROBE-DISK \(command) \(fileSystem) "
            + String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), milliseconds) + "\n"
        // stdio のバッファを介さず、テストの開始・終了の行との順序を保つ。
        try? FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
    }
    func attach(at location: URL? = nil, readOnly: Bool = false) throws {
        try attached.withLock { attached in
            let destination = location ?? mount
            try command(["attach", "-nobrowse", "-mountpoint", destination.path] + (readOnly ? ["-readonly"] : []) + [image.path])
            mountLocation.withLock { $0 = destination }
            attached = true
        }
    }
    func detach() throws {
        try attached.withLock { attached in
            guard attached else { return }
            try command(["detach", "-force", mount.path])
            attached = false
        }
    }
    func disableTrash() throws {
        let url = mount.appendingPathComponent(".Trashes")
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try Data("Trash deliberately unavailable in this test".utf8).write(to: url)
    }
    deinit { try? detach() }
}

extension XCTestCase {
    /// `fileSystem` のボリュームを作って mount し、teardown で detach する。
    nonisolated func attachedTestDisk(_ fileSystem: String) throws -> VolumePublishTestDisk {
        let disk = try VolumePublishTestDisk(fileSystem)
        addTeardownBlock { try disk.detach() }
        return disk
    }
}

/// テストが注入する失敗。値そのものは検査しない。
nonisolated enum VolumePublishTestFault: Error { case io }

extension VolumePublishOperations {
    /// Trash への移動を常に `error` で失敗させる操作。
    nonisolated static func refusingTrash(_ error: any Error = VolumePublishTestFault.io) -> Self {
        var operations = VolumePublishOperations()
        operations.trash = { _ in throw error }
        return operations
    }
}

nonisolated final class VolumePublishFixture: Sendable {
    let directory: ArchiveTestDirectory
    let root: URL
    let index: RecoverableWorkIndex
    let oldBytes: Data
    let newBytes: Data
    let oldParts: [Data]
    let layout: ArchiveVolumeLayout?
    let expected: ArchiveSetIdentity?
    let plan: VolumePlan
    let newContents: Data
    let scheme: ArchiveVolumeSet.Scheme
    let readerOptions: ReaderOptions
    var gate: URL { root.appendingPathComponent(scheme.fileName(forVolumeAt: 0, count: 1)) }

    init(parent: URL? = nil, oldCount: Int = 3, newCount: Int = 5, compressed: Bool = false, encrypted: Bool = false) throws {
        let stem = encrypted ? "archive.7z" : (compressed ? "archive.tar.gz" : "archive.tar")
        readerOptions = .kaitoFinder(password: encrypted ? "round2-secret" : nil)
        scheme = .numbered(stem: stem, width: 3)
        let directory = try ArchiveTestDirectory()
        self.directory = directory
        let base = try volumePublishTestURL(parent ?? directory.url)
        let rootURL = base.appendingPathComponent("publish-" + UUID().uuidString, isDirectory: true)
        root = rootURL
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: false)
        index = RecoverableWorkIndex(fileURL: try volumePublishTestURL(directory.url).appendingPathComponent("support/index.json"))
        let source = directory.url.appendingPathComponent(stem)
        func archive(_ byte: UInt8) throws -> Data {
            try? FileManager.default.removeItem(at: source)
            let writer = try ArchiveWriter.create(url: source, format: encrypted ? .sevenZip : (compressed ? .tarGzip : .tar),
                options: WriterOptions(password: encrypted ? "round2-secret" : nil, encryptsSevenZipHeaders: encrypted))
            try writer.add(data: Data(repeating: byte, count: 24 * 1024), as: "payload.bin")
            try writer.finish()
            return try Data(contentsOf: source)
        }
        oldBytes = try archive(0x31)
        newBytes = try archive(0x79)
        newContents = Data(repeating: 0x79, count: 24 * 1024)
        plan = try VolumePlan(totalLength: UInt64(newBytes.count), schedule: .uniform(size: UInt64((newBytes.count + newCount - 1) / newCount)), scheme: scheme)
        var parts: [Data] = []
        if oldCount > 0 {
            let oldPlan = try VolumePlan(totalLength: UInt64(oldBytes.count),
                schedule: .uniform(size: UInt64((oldBytes.count + oldCount - 1) / oldCount)), scheme: scheme)
            for volume in oldPlan.volumes {
                let data = oldBytes.subdata(in: Int(volume.offset)..<Int(volume.offset + volume.length))
                try data.write(to: rootURL.appendingPathComponent(volume.name))
                parts.append(data)
            }
            let oldLayout = ArchiveVolumeLayout(scheme: scheme, volumes: oldPlan.volumes.map {
                .init(url: rootURL.appendingPathComponent($0.name), length: $0.length)
            }, openedVolumeIndex: 0)
            layout = oldLayout
            expected = try ArchiveSetIdentity.capture(layout: oldLayout)
        } else { layout = nil; expected = nil }
        oldParts = parts
    }

    func target(consent: Bool = false) -> VolumeSetTarget {
        if let layout, let expected {
            return VolumeSetTarget(parent: root, layout: layout, expected: expected,
                schedule: .uniform(size: plan.largestVolume), allowHazardousVolume: consent)
        }
        return VolumeSetTarget(parent: root, newSetScheme: scheme, schedule: .uniform(size: plan.largestVolume), allowHazardousVolume: consent)
    }

    func begin(consent: Bool = false, operations: VolumePublishOperations = .init(), fault: @escaping @Sendable (VolumePublishStep) throws -> Void = { _ in }) throws -> VolumeSetPublication {
        let publication = try VolumeSetPublication.begin(target(consent: consent), estimatedOutputLength: UInt64(newBytes.count),
                                                        index: index, options: readerOptions, operations: operations, fault: fault)
        try newBytes.write(to: publication.workURL)
        return publication
    }

    /// coordinator を通さず、実際の分割・検証・改名の primitive で、新しい巻を staging に揃えて検証し prepared を
    /// 記録した状態（S4）の transaction を作る。`placed` なら続けて旧巻を退避して新巻を置き、S9 で SimulatedCrash を
    /// 投げる（journal の所有者が巻き戻さずに抜けた状態）。`consent` と `operations` は公開の開始にも渡す。
    func stagedTransaction(placed: Bool = false, consent: Bool = false,
                           operations: VolumePublishOperations = .init()) throws -> VolumePublishTransaction {
        var publication: VolumeSetPublication? = try begin(consent: consent, operations: operations)
        let url = publication!.stagingURL, work = publication!.workURL
        publication = nil
        let parent = try VolumePublishDirectory(root), staging = try parent.directory(url.lastPathComponent)
        let journal = try VolumePublishJournal(staging: staging, create: false)
        var record = try journal.read()
        record.newVolumes = try VolumeSplitter.split(workURL: work, into: staging.directory("new"), plan: plan, oldLayout: layout)
        record.totalLength = plan.totalLength
        var transaction = VolumePublishTransaction(parent: parent, staging: staging, journal: journal,
            renamer: .init(usesFallback: false), index: index, record: record, operations: operations)
        try transaction.validateNew(in: staging.directory("new"), options: readerOptions)
        try transaction.phase(.prepared)
        if placed {
            try transaction.proveOldBeforeRetiring()
            try transaction.retireOld(hook: { _ in })
            _ = try transaction.placeNew { if $0 == .s9 { throw SimulatedCrash() } }
        }
        return transaction
    }

    var steps: [VolumePublishStep] {
        [.s5, .s6] + oldParts.indices.dropFirst().map { .retiredVolume($0) } + [.s7]
            + plan.volumes.indices.dropFirst().map { .placedVolume($0) } + [.s8, .s9, .s10, .s11]
    }

    func assertNoOrphans(expectedCount: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        let expected = Set((0..<expectedCount).map { scheme.fileName(forVolumeAt: $0, count: max(1, expectedCount)) })
        let actual = Set(try VolumePublishDirectory(root).names().filter {
            guard case .numbered(let stem, _) = scheme,
                  let parsed = ArchiveVolumeSet.parse(fileName: $0),
                  case .numbered(let foundStem, _) = parsed.scheme else { return false }
            return foundStem == stem
        })
        XCTAssertEqual(actual, expected, "Unexpected/orphan numbered volumes", file: file, line: line)
    }

    func assertOld(file: StaticString = #filePath, line: UInt = #line) throws {
        try assertNoOrphans(expectedCount: oldParts.count, file: file, line: line)
        for (i, bytes) in oldParts.enumerated() {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(scheme.fileName(forVolumeAt: i, count: oldParts.count))),
                           bytes, file: file, line: line)
        }
        XCTAssertNil(try VolumePublishDirectory(root).info(scheme.fileName(forVolumeAt: oldParts.count, count: oldParts.count + 1)), file: file, line: line)
    }

    func assertNew(file: StaticString = #filePath, line: UInt = #line) throws {
        try assertNoOrphans(expectedCount: plan.volumes.count, file: file, line: line)
        let reader = try ArchiveReader.open(url: gate)
        XCTAssertEqual(reader.volumeSet?.volumes.count ?? 1, plan.volumes.count, file: file, line: line)
        XCTAssertEqual(reader.entries.map(\.name), ["payload.bin"], file: file, line: line)
        XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.first)), newContents, file: file, line: line)
        var joined = Data()
        for volume in plan.volumes {
            let data = try Data(contentsOf: root.appendingPathComponent(volume.name))
            XCTAssertEqual(UInt64(data.count), volume.length, file: file, line: line)
            joined.append(data)
        }
        XCTAssertEqual(joined, newBytes, file: file, line: line)
        XCTAssertNil(try VolumePublishDirectory(root).info(plan.nextVolumeName), file: file, line: line)
    }

    func assertGateIsComplete(allowAbsent: Bool, file: StaticString = #filePath, line: UInt = #line) throws {
        let parent = try VolumePublishDirectory(root)
        if try parent.info(gate.lastPathComponent) == nil {
            XCTAssertTrue(allowAbsent || oldParts.isEmpty, file: file, line: line)
            if !allowAbsent { try assertNoOrphans(expectedCount: 0, file: file, line: line) }
            return
        }
        var bytes = Data()
        for i in 0...128 {
            let name = scheme.fileName(forVolumeAt: i, count: 129)
            guard try parent.info(name) != nil else { break }
            bytes.append(try Data(contentsOf: root.appendingPathComponent(name)))
        }
        if !allowAbsent { try assertNoOrphans(expectedCount: bytes == oldBytes ? oldParts.count : plan.volumes.count, file: file, line: line) }
        XCTAssertTrue(bytes == oldBytes || bytes == newBytes, "gate から新旧混在の byte が見えました", file: file, line: line)
    }

    func assertRemoved(_ staging: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path), file: file, line: line)
        XCTAssertTrue(try index.entries().isEmpty, file: file, line: line)
        XCTAssertFalse(try VolumePublishDirectory(root).names().contains { $0.hasPrefix(VolumePublishFS.stagingPrefix) }, file: file, line: line)
    }

    static func snapshot(_ root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let directory = try VolumePublishDirectory(root)
        for name in try directory.names() {
            let info = try XCTUnwrap(directory.info(name))
            if info.st_mode & S_IFMT == S_IFDIR {
                result[name + "/"] = Data()
                for (path, data) in try snapshot(root.appendingPathComponent(name)) { result[name + "/" + path] = data }
            } else if info.st_mode & S_IFMT == S_IFREG {
                result[name] = try Data(contentsOf: root.appendingPathComponent(name))
            } else { result[name] = Data("nonregular".utf8) }
        }
        return result
    }
}
