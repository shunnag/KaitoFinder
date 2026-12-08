import CryptoKit
import Foundation
import GyoshukuKit
import KaitoKit
import XCTest
@testable import KaitoFinder

/// KaitoKit が読める圧縮方式と形式（Zstandard・XZ・PPMd の ZIP、LZ4、DMG・UDF・WIM・CHM・ARJ・MacBinary など）の項目を
/// プレビューして開けること、読めない項目は理由つきで断ることを EntryReadCapability・ArchiveCapabilities・EntryMaterializer で
/// 確かめる。書庫は KaitoKit の Fixtures（TestPaths.kaitoKitFixtures）と、ArchiveTestDirectory・ScenarioFixture で作る。
nonisolated final class CompressionCapabilityTests: XCTestCase {
    private var fixtures: URL {
        TestPaths.kaitoKitFixtures
    }

    private func fixtureData(_ fixture: String) throws -> Data {
        let encoded = try Data(contentsOf: fixtures.appendingPathComponent(fixture + ".b64"))
        let bytes = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
        // 大きなイメージは KaitoKit 側の規約どおり gzip + base64 で収録されている。
        guard fixture.hasSuffix(".gz") else { return bytes }
        let gzip = try ArchiveReader.open(data: bytes, options: .kaitoFinder())
        XCTAssertEqual(gzip.format, .gzip)
        return try gzip.read(XCTUnwrap(gzip.entries.first))
    }

    @MainActor private func assertPreview(_ fixture: String, method: String, digest: String,
                                         password: String? = nil, entryName: String? = nil, archiveName: String? = nil,
                                         format: KaitoKit.ArchiveFormat? = nil) async throws {
        let directory = try ArchiveTestDirectory()
        let fixtureURL = URL(fileURLWithPath: fixture)
        let name = fixture.hasSuffix(".gz") ? fixtureURL.deletingPathExtension().lastPathComponent : fixtureURL.lastPathComponent
        let archive = directory.url.appendingPathComponent(archiveName ?? name)
        try fixtureData(fixture).write(to: archive)
        let session = try ArchiveSession(url: archive, password: password)
        if let format { XCTAssertEqual(session.format, format, fixture) }
        let snapshot = await session.snapshot()
        let entry = try XCTUnwrap(snapshot.entries.first { entryName == nil || $0.name == entryName })
        XCTAssertTrue(entry.methodDescription == method || entry.methodDescription.split(separator: "+").contains(Substring(method)),
                      "Expected \(method) in \(entry.methodDescription)")
        let capability = EntryReadCapability(entry: entry, isDirectory: false, format: session.format)
        XCTAssertTrue(capability.canPreview, capability.reason ?? fixture)
        XCTAssertTrue(capability.canOpen, capability.reason ?? fixture)
        let materializer = EntryMaterializer(session: session,
            temporaryDirectory: ExtractionTemporaryDirectory(root: directory.url.appendingPathComponent("preview")))
        let payload = ArchiveEntryPayload(archiveURL: archive, generation: snapshot.generation,
            entryIndex: entry.index, path: entry.name, isDirectory: false)
        do {
            let url = try await materializer.materialize(payload, progress: Progress(totalUnitCount: 1))
            let bytes = try Data(contentsOf: url)
            XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), digest,
                           "参照ツールで確認済みの fixture の内容を、プレビューと同じ経路で取り出す")
            await materializer.close()
        } catch {
            await materializer.close()
            throw error
        }
        withExtendedLifetime(directory) {}
    }

    @MainActor func testZstandardZIPCanBePreviewedAndOpened() async throws {
        try await assertPreview("zstd/method93.zip", method: "zstd",
            digest: "0284b818713e7c725b754b952234b7b33bc6c77e782fee475778989fb80ae78d")
    }

    @MainActor func testXZZIPCanBePreviewedAndOpened() async throws {
        try await assertPreview("zip-modern/xz.zip", method: "xz",
            digest: "16f3e0211c947966c0e1e379ac87c947174a6b227df976fe95373940be9449b4")
    }

    @MainActor func testLegacyZstandardZIPCanBePreviewedAndOpened() async throws {
        try await assertPreview("zip-modern/zstd20.zip", method: "zstd",
            digest: "16f3e0211c947966c0e1e379ac87c947174a6b227df976fe95373940be9449b4")
    }

    @MainActor func testEncryptedXZAndLegacyZstandardZIPCanBePreviewedAfterUnlocking() async throws {
        for fixture in ["xz-aes.zip", "xz-zipcrypto.zip", "zstd-aes20.zip"] {
            try await assertPreview("zip-modern/" + fixture,
                method: fixture.hasPrefix("xz") ? "xz" : "zstd",
                digest: "16f3e0211c947966c0e1e379ac87c947174a6b227df976fe95373940be9449b4",
                password: "KaitoFixture")
        }
    }

    @MainActor func testModernZIPDocumentBatchEditsAndUndoPreserveArchiveBytes() async throws {
        for fixture in ["xz.zip", "xz-aes.zip", "xz-zipcrypto.zip", "zstd20.zip", "zstd-aes20.zip"] {
            let directory = try ArchiveTestDirectory()
            let archive = directory.url.appendingPathComponent(fixture)
            let encoded = try Data(contentsOf: fixtures.appendingPathComponent("zip-modern/" + fixture + ".b64"))
            try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)).write(to: archive)
            let document = ArchiveDocument(undoStack: ArchiveUndoStack())
            try document.read(from: archive, ofType: "archive")
            addTeardownBlock { @MainActor in
                document.close()
                await document.undoCleanup?.value
                await document.materializationCleanup?.value
                await document.sessionCleanup?.value
                withExtendedLifetime(directory) {}
            }
            let session = try XCTUnwrap(document.session)
            session.setPasswordPrompt(PasswordPrompts.fixed("KaitoFixture"))
            _ = try await session.preparedPassword()
            XCTAssertEqual(session.capabilities.mode, .inPlace)
            var states = [try Data(contentsOf: archive)]
            let first = directory.url.appendingPathComponent("first.txt")
            let second = directory.url.appendingPathComponent("second.txt")
            try Data("first".utf8).write(to: first)
            try Data("second".utf8).write(to: second)
            let added = try await document.append(urls: [first, second], to: "", progress: Progress())
            XCTAssertEqual(Set(added.addedPaths), ["first.txt", "second.txt"])
            XCTAssertTrue(added.failures.isEmpty)
            XCTAssertNil(added.reloadFailure)
            states.append(try Data(contentsOf: archive))

            let root = EntryNode.tree(from: await session.entries())
            let original = try XCTUnwrap(root.children.first { $0.path == "payload.txt" })
            let renamed = try await document.rename(original, to: "改名.txt", progress: Progress())
            XCTAssertEqual(renamed.renamedPaths, ["改名.txt"])
            XCTAssertNil(renamed.reloadFailure)
            states.append(try Data(contentsOf: archive))

            let current = EntryNode.tree(from: await session.entries())
            let secondNode = try XCTUnwrap(current.children.first { $0.path == "second.txt" })
            let removed = try await document.remove([secondNode], progress: Progress())
            XCTAssertEqual(removed.removedPaths, ["second.txt"])
            XCTAssertNil(removed.reloadFailure)
            let edited = try Data(contentsOf: archive)
            let reader = try ArchiveReader.open(url: archive, options: ReaderOptions(password: "KaitoFixture"))
            XCTAssertEqual(Set(reader.entries.map(\.name)), ["改名.txt", "first.txt"])
            let entry = try XCTUnwrap(reader.entries.first { $0.name == "改名.txt" })
            XCTAssertEqual(entry.methodDescription, fixture.hasPrefix("xz") ? "xz" : "zstd")
            XCTAssertEqual(SHA256.hash(data: try reader.read(entry)).map { String(format: "%02x", $0) }.joined(),
                "16f3e0211c947966c0e1e379ac87c947174a6b227df976fe95373940be9449b4")

            let manager = try XCTUnwrap(document.undoManager)
            for bytes in states.reversed() {
                XCTAssertTrue(manager.canUndo)
                manager.undo()
                await document.undoTask?.value
                XCTAssertNil(document.undoFailure)
                XCTAssertEqual(try Data(contentsOf: archive), bytes, fixture)
            }
            XCTAssertFalse(manager.canUndo)
            for _ in states {
                XCTAssertTrue(manager.canRedo)
                manager.redo()
                await document.undoTask?.value
                XCTAssertNil(document.undoFailure)
            }
            XCTAssertEqual(try Data(contentsOf: archive), edited, fixture)
        }
    }

    @MainActor func testPPMdZIPCanBePreviewedAndOpened() async throws {
        try await assertPreview("zip-ppmd/text-o8-default.zip", method: "ppmd",
            digest: "2ff68d77335ddd5b329c258fd9d49904a79e473515f7b115b2103b395bc64fde")
    }

    @MainActor func testSwapFilteredSolidSevenZipCanBePreviewedAndOpened() async throws {
        for width in [2, 4] {
            for protection in ["plain", "aes"] {
                for (name, digest) in [
                    ("first.bin", "a078b4e0753e13ab07561237b0d9507f9446982a7ae013b8285a713d26bb29d9"),
                    ("second.bin", "318e252cf75fc244620e81039294bf77f79a5b5c24edcc51fa8dc9b9bed6a311")
                ] {
                    try await assertPreview("sevenzip-swap/swap\(width)-\(protection).7z", method: "Swap\(width)",
                                            digest: digest, password: "KaitoFixture", entryName: name)
                }
            }
        }
    }

    @MainActor func testSwapFilteredSevenZipBatchAppendAndUndoPreserveContentsAndEncryption() async throws {
        for width in [2, 4] {
            for protection in ["plain", "aes"] {
                let directory = try ArchiveTestDirectory()
                let fixture = "swap\(width)-\(protection).7z"
                let archive = directory.url.appendingPathComponent(fixture)
                let encoded = try Data(contentsOf: fixtures.appendingPathComponent("sevenzip-swap/" + fixture + ".b64"))
                let original = try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
                try original.write(to: archive)
                let document = ArchiveDocument(undoStack: ArchiveUndoStack())
                try document.read(from: archive, ofType: "archive")
                addTeardownBlock { @MainActor in
                    document.close()
                    await document.undoCleanup?.value
                    await document.materializationCleanup?.value
                    await document.sessionCleanup?.value
                    withExtendedLifetime(directory) {}
                }
                XCTAssertEqual(document.isPasswordLocked, protection == "aes")
                if document.isPasswordLocked { try await document.unlock(password: "KaitoFixture") }
                let session = try XCTUnwrap(document.session)
                session.setPasswordPrompt(PasswordPrompts.fixed("KaitoFixture"))
                _ = try await session.preparedPassword()
                XCTAssertEqual(session.capabilities.mode, .update(.sevenZip))
                let additions = ["added-a.txt", "added-b.txt"].map { directory.url.appendingPathComponent($0) }
                for url in additions { try Data(url.lastPathComponent.utf8).write(to: url) }
                let result = try await document.append(urls: additions, to: "", progress: Progress())
                XCTAssertEqual(Set(result.addedPaths), Set(additions.map(\.lastPathComponent)))
                XCTAssertTrue(result.failures.isEmpty)
                XCTAssertNil(result.reloadFailure)
                let edited = try Data(contentsOf: archive)
                let reader = try ArchiveReader.open(url: archive, options: ReaderOptions(password: "KaitoFixture"))
                XCTAssertEqual(Set(reader.entries.map(\.name)), ["first.bin", "second.bin", "empty", "added-a.txt", "added-b.txt"])
                for (name, digest) in [
                    ("first.bin", "a078b4e0753e13ab07561237b0d9507f9446982a7ae013b8285a713d26bb29d9"),
                    ("second.bin", "318e252cf75fc244620e81039294bf77f79a5b5c24edcc51fa8dc9b9bed6a311")
                ] {
                    let entry = try XCTUnwrap(reader.entries.first { $0.name == name })
                    XCTAssertEqual(entry.isEncrypted, protection == "aes")
                    XCTAssertEqual(SHA256.hash(data: try reader.read(entry)).map { String(format: "%02x", $0) }.joined(), digest)
                }
                for url in additions {
                    let entry = try XCTUnwrap(reader.entries.first { $0.name == url.lastPathComponent })
                    XCTAssertEqual(entry.isEncrypted, protection == "aes")
                    XCTAssertEqual(try reader.read(entry), Data(url.lastPathComponent.utf8))
                }
                let manager = try XCTUnwrap(document.undoManager)
                XCTAssertTrue(manager.canUndo)
                manager.undo()
                await document.undoTask?.value
                XCTAssertNil(document.undoFailure)
                XCTAssertEqual(try Data(contentsOf: archive), original)
                XCTAssertFalse(manager.canUndo, "A multi-file drop creates one undo operation")
                manager.redo()
                await document.undoTask?.value
                XCTAssertNil(document.undoFailure)
                XCTAssertEqual(try Data(contentsOf: archive), edited)
                _ = try directory.run(ExternalTool.sevenZip, ["t", "-bd", "-pKaitoFixture", archive.path])
            }
        }
    }

    @MainActor func testLZ4SingleFileAndCompressedTarCanBePreviewedAndOpened() async throws {
        try await assertPreview("lz4-frame/tiny.lz4", method: "LZ4",
            digest: "e28a99eda349e29dde69fe63be0ce3fa1c3d0d14591e289ea4d5fa18d7808108")
        let digest = SHA256.hash(data: Data("LZ4 frame fixture\n".utf8)).map { String(format: "%02x", $0) }.joined()
        try await assertPreview("lz4-frame/tar-linked.lz4", method: "tar (stored)", digest: digest,
            entryName: "note.txt", archiveName: "bundle.tar.lz4")
    }

    @MainActor func testLegacyLZ4SingleFileAndCompressedTarCanBePreviewedAndOpened() async throws {
        try await assertPreview("lz4-frame/legacy-tiny.lz4", method: "LZ4",
            digest: "e28a99eda349e29dde69fe63be0ce3fa1c3d0d14591e289ea4d5fa18d7808108")
        let digest = SHA256.hash(data: Data("LZ4 frame fixture\n".utf8)).map { String(format: "%02x", $0) }.joined()
        try await assertPreview("lz4-frame/legacy-tar.lz4", method: "tar (stored)", digest: digest,
            entryName: "note.txt", archiveName: "legacy.tar.lz4")
    }

    func testLZ4TarWithLeadingSkippableFrameSupportsRewriteAndConvertsItsWholeSuffix() throws {
        for fixture in ["tar-linked", "legacy-tar"] {
            try assertLZ4TarRewrite(fixture)
        }
    }

    private func assertLZ4TarRewrite(_ fixture: String) throws {
        let directory = try ArchiveTestDirectory()
        let archive = directory.url.appendingPathComponent("archive.TAR.LZ4")
        let encoded = try Data(contentsOf: fixtures.appendingPathComponent("lz4-frame/" + fixture + ".lz4.b64"))
        let bytes = Data([0x50, 0x2a, 0x4d, 0x18, 0, 0, 0, 0])
            + (try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)))
        try bytes.write(to: archive)
        XCTAssertEqual(try ArchiveReader.open(url: archive).format, .tar)
        let capability = ArchiveCapabilities.inspect(url: archive, format: .tar)
        XCTAssertNil(capability.refusal)
        XCTAssertEqual(capability.mode, .rewrite(.tarLZ4))
        XCTAssertEqual(try Data(contentsOf: archive), bytes)
        XCTAssertEqual(ArchiveCreationPlan.conversionName(for: archive, format: .zip), "archive.zip")
    }

    @MainActor func testLZXCabinetCanBePreviewedAndOpened() async throws {
        try await assertPreview("cab-lzx/repeated-offsets.cab", method: "cab (LZX)",
            digest: "d0dd5cef8544d91daf6d6c95eef8f291822e0b6c91050bedca706e72977d1023")
    }

    @MainActor func testQuantumCabinetCanBePreviewedAndOpened() async throws {
        // second.txt starts with a match into the preceding Quantum frame.
        try await assertPreview("container/cab-quantum.cab", method: "cab (Quantum)",
            digest: "5e01d7a18db038714fcbb6de5708f3f3c36ef61c206c72ce5dd91c149ecc910c",
            entryName: "second.txt", format: .cab)
    }

    func testZstandardTarWithLeadingSkippableFrameSupportsCompressedRewrite() throws {
        let directory = try ArchiveTestDirectory()
        let archive = directory.url.appendingPathComponent("archive.tar.zst")
        let encoded = try Data(contentsOf: fixtures.appendingPathComponent("zstd/bundle.tar.zst.b64"))
        // RFC 8878: 空の skippable frame のあとに通常の frame が続く。
        let bytes = Data([0x50, 0x2a, 0x4d, 0x18, 0, 0, 0, 0])
            + (try XCTUnwrap(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters)))
        try bytes.write(to: archive)
        XCTAssertEqual(try ArchiveReader.open(url: archive).format, .tar)
        let capability = ArchiveCapabilities.inspect(url: archive, format: .tar)
        XCTAssertNil(capability.refusal)
        XCTAssertEqual(capability.mode, .rewrite(.tarZstd))
        XCTAssertEqual(try Data(contentsOf: archive), bytes)
    }

    func testLZMATarWithNondefaultPropertiesSupportsRewrite() throws {
        let directory = try ArchiveTestDirectory()
        let archive = directory.url.appendingPathComponent("archive.tar.lzma")
        try directory.run(ExternalTool.python3, ["-c", """
        import io, lzma, sys, tarfile
        tar = io.BytesIO()
        with tarfile.open(fileobj=tar, mode='w') as writer:
            entry = tarfile.TarInfo('file.txt'); entry.size = 7
            writer.addfile(entry, io.BytesIO(b'payload'))
        filters = [{'id': lzma.FILTER_LZMA1, 'dict_size': 1 << 20, 'lc': 4, 'lp': 0, 'pb': 2}]
        open(sys.argv[1], 'wb').write(lzma.compress(tar.getvalue(), format=lzma.FORMAT_ALONE, filters=filters))
        """, archive.path])
        let bytes = try Data(contentsOf: archive)
        XCTAssertNotEqual(bytes.first, 0x5d)
        XCTAssertEqual(try ArchiveReader.open(url: archive).format, .tar)
        let capability = ArchiveCapabilities.inspect(url: archive, format: .tar)
        XCTAssertNil(capability.refusal)
        XCTAssertEqual(capability.mode, .rewrite(.tarLZMA))
        XCTAssertEqual(try Data(contentsOf: archive), bytes)
    }

    func testPlainTarMemberNameDoesNotMasqueradeAsBzip2Header() throws {
        let fixture = try ScenarioFixture(script: """
        with tarfile.open(p, 'w') as writer:
            entry = tarfile.TarInfo('BZh9-report.txt'); entry.size = 7
            writer.addfile(entry, io.BytesIO(b'payload'))
        """, suffix: "tar")
        XCTAssertEqual(try ArchiveReader.open(url: fixture.archive).format, .tar)
        XCTAssertEqual(ArchiveCapabilities.inspect(url: fixture.archive, format: .tar).mode, .update(.tar))
    }

    // 新形式の期待 SHA-256 は各 fixture ディレクトリの manifest.json に記録された原文の値。
    @MainActor func testDMGCanBePreviewedAndOpened() async throws {
        try await assertPreview("dmg/hfs-zlib.dmg.gz", method: "HFS+ (stored)",
            digest: "c6ced9f772ab08b591a1d3a1057bf4fd267ab64b1536d170f61722afb16677de",
            entryName: "readme.txt", format: .dmg)
    }

    @MainActor func testUDFCanBePreviewedAndOpened() async throws {
        try await assertPreview("udf/pure150.iso.gz", method: "UDF (stored)",
            digest: "efe110a6cc29d1711091a93ff160466004e53f7a835209094e1131983276f25e",
            entryName: "readme.txt", format: .udf)
    }

    @MainActor func testWIMCanBePreviewedAndOpened() async throws {
        try await assertPreview("wim/xpress.wim", method: "WIM XPRESS",
            digest: "7c6166813b80b8a0c8aafd5e02490ce4629e5d54c145f55999fe75367b755b67",
            entryName: "text.txt", format: .wim)
    }

    @MainActor func testCompoundFileCanBePreviewedAndOpened() async throws {
        try await assertPreview("cfb/v3.cfb.gz", method: "stored",
            digest: "47c2c0b99b7e5fd62dbf785e2fb8355ef4e9f1c332dcdb02f410efe459ea5ff9",
            entryName: "small.txt", format: .compoundFile)
    }

    @MainActor func testCHMCanBePreviewedAndOpened() async throws {
        try await assertPreview("chm/basic.chm.gz", method: "LZX",
            digest: "c7cd97f68797d2214ddb7985a4c5d301f416084675db287770eed28548f21a06",
            entryName: "index.htm", format: .chm)
    }

    @MainActor func testARJCanBePreviewedAndOpened() async throws {
        try await assertPreview("arj/basic.arj", method: "compressed most",
            digest: "8d1126c536d13946d9fd277a295e1fe7ff3941edb04f94b99c2b3fb5999a029a",
            entryName: "README.TXT", format: .arj)
    }

    @MainActor func testARJNoDataEntryRemainsReadable() async throws {
        try await assertPreview("arj/nodata.arj", method: "no data",
            digest: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            entryName: "NODATA.TXT", format: .arj)
    }

    @MainActor func testMacBinaryCanBePreviewedAndOpened() async throws {
        try await assertPreview("macwrappers/readme.txt.bin", method: "MacBinary (stored)",
            digest: "483eebef2b901614fc93bfe3e6fc37940531f239e82da48b01cc22d099c95b82",
            entryName: "readme.txt", format: .macBinary)
    }

    @MainActor func testAppleSingleCanBePreviewedAndOpened() async throws {
        try await assertPreview("macwrappers/readme.txt.as", method: "AppleSingle (stored)",
            digest: "483eebef2b901614fc93bfe3e6fc37940531f239e82da48b01cc22d099c95b82",
            entryName: "readme.txt", format: .appleSingle)
    }

    @MainActor func testBinHexCanBePreviewedAndOpened() async throws {
        try await assertPreview("macwrappers/readme.txt.hqx", method: "BinHex 4.0 (RLE90)",
            digest: "483eebef2b901614fc93bfe3e6fc37940531f239e82da48b01cc22d099c95b82",
            entryName: "readme.txt", format: .binHex)
    }

    @MainActor func testLzipCanBePreviewedAndOpened() async throws {
        try await assertPreview("lzip/text.lz", method: "LZMA (lzip)",
            digest: "2328a6109a2eb7c2fdbd3fbb3bd400825b7658776e398b50851ce5e99ace96cd",
            format: .lzip)
    }

    @MainActor func testBrotliCanBePreviewedAndOpened() async throws {
        try await assertPreview("brotli/text-q1.br", method: "Brotli",
            digest: "3f4ba7886f4fa4c399481673e0b68d053664e54187bacde11120180d757923fc",
            format: .brotli)
    }

    @MainActor func testPbzxCanBePreviewedAndOpened() async throws {
        try await assertPreview("pbzx/text.pbzx", method: "XZ (pbzx)",
            digest: "8e8a292e72021881fda5869caf746eadd14ed2254b20fac34fbef5ae043dbbfd",
            format: .pbzx)
    }

    @MainActor func testLegacyZIPMethodsCanBePreviewedAndOpened() async throws {
        for (fixture, method) in [
            ("shrink.zip", "shrink"), ("reduce1.zip", "reduce1"), ("reduce2.zip", "reduce2"),
            ("reduce3.zip", "reduce3"), ("reduce4.zip", "reduce4"),
            ("implode-4k-2trees.zip", "implode"), ("implode-4k-3trees.zip", "implode"),
            ("implode-8k-2trees.zip", "implode"), ("implode-8k-3trees.zip", "implode")
        ] {
            try await assertPreview("zip-legacy/" + fixture, method: method,
                digest: "5a3bb49b57d40193fbe5ad5869b029c01f2bdfe046f8a4368438178b923f1c10",
                entryName: "text.txt", format: .zip)
        }
    }

    @MainActor func testZstandardSevenZipCanBePreviewedAndOpened() async throws {
        for level in [1, 19] {
            for (entry, digest) in [
                ("first.bin", "a078b4e0753e13ab07561237b0d9507f9446982a7ae013b8285a713d26bb29d9"),
                ("second.bin", "318e252cf75fc244620e81039294bf77f79a5b5c24edcc51fa8dc9b9bed6a311")
            ] {
                try await assertPreview("sevenzip-zstd/zstd-l\(level).7z", method: "Zstandard",
                    digest: digest, entryName: entry, format: .sevenZip)
            }
        }
    }

    @MainActor func testLzipAndBrotliTarCanBePreviewedAndRewritten() async throws {
        for (fixture, suffix, digest) in [
            ("lzip/bundle.tar.lz", "tar.lz", "04485277f59bc95822b5b056ed79d194907df73273c3337fc621e3531f668ba7"),
            // Brotli の tar 内の値は、既存 debug kaito の sha でも照合した。
            ("brotli/bundle.tar.br", "tar.br", "5f48ac112b3f166a6a6e1a51871cee0d69cc97854f5a5d831be57bc2885c80a1")
        ] {
            try await assertPreview(fixture, method: "tar (stored)", digest: digest,
                                    entryName: "a.txt", format: .tar)
            let directory = try ArchiveTestDirectory()
            let archive = directory.url.appendingPathComponent("bundle." + suffix)
            let original = try fixtureData(fixture)
            try original.write(to: archive)
            let reader = try ArchiveReader.open(url: archive, options: .kaitoFinder())
            XCTAssertEqual(reader.format, .tar)
            let capability = ArchiveCapabilities.inspect(reader: reader, url: archive)
            XCTAssertEqual(capability.mode, .rewrite(suffix == "tar.lz" ? .tarLzip : .tarBrotli))
            XCTAssertNil(capability.refusal)
            XCTAssertEqual(try Data(contentsOf: archive), original)
        }
    }

    @MainActor func testFinderZIPExposesSidecarsAndDeletesOnlyTheSelectedEntry() async throws {
        let directory = try ArchiveTestDirectory()
        let archive = directory.url.appendingPathComponent("finder.zip")
        try fixtureData("appledouble/finder.zip").write(to: archive)
        let document = ArchiveDocument(undoStack: ArchiveUndoStack())
        try document.read(from: archive, ofType: "archive")
        addTeardownBlock { @MainActor in
            document.close()
            await document.undoCleanup?.value
            await document.materializationCleanup?.value
            await document.sessionCleanup?.value
            withExtendedLifetime(directory) {}
        }
        let session = try XCTUnwrap(document.session)
        let entries = await session.entries()
        let reader = try ArchiveReader.open(url: archive, options: .kaitoFinder())
        let exposed = try ArchiveReader.open(url: archive, options: ReaderOptions(appleDoublePolicy: .expose))
        XCTAssertEqual(entries, exposed.entries, "表示と編集に渡す一覧・index を一致させる")
        XCTAssertTrue(entries.contains { $0.name == "__MACOSX/folder/._rsrc.txt" })
        XCTAssertFalse(entries.contains { $0.name.contains("..namedfork") })
        let capabilities = ArchiveCapabilities.inspect(reader: reader, url: archive)
        XCTAssertEqual(capabilities.mode, .inPlace)
        XCTAssertNil(capabilities.refusal)
        XCTAssertEqual(session.capabilities.mode, .inPlace)
        XCTAssertNil(session.capabilities.refusal)
        let originalContents = try Dictionary(uniqueKeysWithValues: exposed.entries.filter { $0.kind == .file }.map {
            ($0.name, try exposed.read($0))
        })
        let root = EntryNode.tree(from: entries)
        let folder = try XCTUnwrap(root.children.first { $0.path == "folder" })
        let selected = try XCTUnwrap(folder.children.first { $0.path == "folder/plain.txt" })
        let result = try await document.remove([selected], progress: Progress())
        XCTAssertEqual(result.removedPaths, ["folder/plain.txt"])
        XCTAssertNil(result.reloadFailure)
        // remove は編集を原本へ保存する。別の .expose reader で保存後の全項目と内容を照合する。
        let saved = try ArchiveReader.open(url: archive, options: ReaderOptions(appleDoublePolicy: .expose))
        XCTAssertEqual(saved.entries.map(\.name), entries.filter { $0.name != "folder/plain.txt" }.map(\.name))
        XCTAssertTrue(saved.entries.contains { $0.name == "__MACOSX/folder/._rsrc.txt" })
        XCTAssertFalse(saved.entries.contains { $0.name.contains("..namedfork") })
        for entry in saved.entries where entry.kind == .file {
            XCTAssertEqual(try saved.read(entry), originalContents[entry.name], entry.name)
        }
    }

    /// 収録 fixture の指定フィールドだけを変え、reader が公開する実際の一覧で判定する。
    private func mutatedFixture(_ fixture: String, script: String) throws -> Data {
        let directory = try ArchiveTestDirectory()
        let archive = directory.url.appendingPathComponent("fixture")
        try fixtureData(fixture).write(to: archive)
        try directory.run(ExternalTool.python3, ["-c", """
        import sys, struct, zlib, binascii
        p = sys.argv[1]
        d = bytearray(open(p, 'rb').read())
        \(script)
        open(p, 'wb').write(d)
        """, archive.path])
        return try Data(contentsOf: archive)
    }

    @discardableResult private func assertListedButUnreadable(_ bytes: Data, format: KaitoKit.ArchiveFormat,
                                                               entryName: String, reason: String) throws -> ArchiveEntry {
        let reader = try ArchiveReader.open(data: bytes, options: .kaitoFinder())
        XCTAssertEqual(reader.format, format)
        let entry = try XCTUnwrap(reader.entries.first { $0.name == entryName })
        XCTAssertEqual(entry.kind, .file)
        XCTAssertFalse(entry.isIncomplete)
        let capability = EntryReadCapability(entry: entry, isDirectory: false, format: reader.format)
        XCTAssertEqual(capability.refusal, .unsupportedMethod(entry.methodDescription))
        XCTAssertFalse(capability.canPreview)
        XCTAssertFalse(capability.canOpen)
        XCTAssertFalse(capability.needsUnlocking)
        if format == .iso || format == .udf {
            // DMGReader は inner.entries をそのまま公開する。同じ実 entry で委譲時の拒否も検査する。
            let inDiskImage = EntryReadCapability(entry: entry, isDirectory: false, format: .dmg)
            XCTAssertEqual(inDiskImage.refusal, capability.refusal)
            XCTAssertFalse(inDiskImage.canPreview)
            XCTAssertFalse(inDiskImage.canOpen)
        }
        // 能力判定そのものは stream を開かず、その後にエンジンの拒否理由との一致を検査する。
        XCTAssertThrowsError(try reader.read(entry)) {
            guard case .unsupportedMethod(let message) = $0 as? KaitoError else {
                return XCTFail("未対応方式として拒否されませんでした: \($0)")
            }
            XCTAssertTrue(message.contains(reason), message)
        }
        return entry
    }

    func testARJGarbledMethod4AndVolumeContinuationsCannotBePreviewed() throws {
        let garbled = try assertListedButUnreadable(fixtureData("arj/garbled.arj"), format: .arj,
                                                    entryName: "README.TXT", reason: "garbled")
        XCTAssertTrue(garbled.isEncrypted)
        for (mutation, reason, key) in [
            ("header[5] = 4", "method 4", ""),
            ("header[4] |= 0x04", "multi-volume", "continuesInNextVolume"),
            ("header[4] |= 0x08\nheader[0] = 34\nheader[30:30] = struct.pack('<I', 123)", "multi-volume", "extendedFilePosition")
        ] {
            let bytes = try mutatedFixture("arj/basic.arj", script: """
            start = d.index(b'README.TXT\\x00') - 30
            size = struct.unpack_from('<H', d, start - 2)[0]
            header = d[start:start + size]
            \(mutation)
            struct.pack_into('<H', d, start - 2, len(header))
            d[start:start + size + 4] = header + struct.pack('<I', zlib.crc32(header))
            """)
            let entry = try assertListedButUnreadable(bytes, format: .arj, entryName: "README.TXT", reason: reason)
            if key.isEmpty { XCTAssertEqual(entry.methodDescription, "compressed fastest") }
            else { XCTAssertNotNil(entry.formatSpecific[key]) }
        }
    }

    func testWIMUnavailableResourcesAndEFSFilesCannotBePreviewed() throws {
        for (mutation, reason) in [
            ("struct.pack_into('<H', d, resource + 24, 2)", "resource in part 2"),
            ("d[resource + 30] ^= 0xff", "resource missing"),
            ("struct.pack_into('<I', d, entry + 8, struct.unpack_from('<I', d, entry + 8)[0] | 0x4000)", "EFS")
        ] {
            let bytes = try mutatedFixture("wim/stored.wim", script: """
            table = struct.unpack_from('<Q', d, 56)[0]
            size = int.from_bytes(d[48:55], 'little')
            metadata = next(i for i in range(table, table + size, 50) if d[i + 7] & 2)
            metadata_start = struct.unpack_from('<Q', d, metadata + 8)[0]
            entry = d.index('readme.txt'.encode('utf-16le'), metadata_start) - 102
            digest = d[entry + 64:entry + 84]
            resource = next(i for i in range(table, table + size, 50) if d[i + 30:i + 50] == digest)
            \(mutation)
            """)
            let entry = try assertListedButUnreadable(bytes, format: .wim, entryName: "readme.txt", reason: reason)
            XCTAssertNotNil(entry.formatSpecific["unsupported"])
        }
    }

    @MainActor func testDMGDecmpfsFileCanBePreviewedAndOpened() async throws {
        let reader = try ArchiveReader.open(data: fixtureData("dmg/hfs-zlib.dmg.gz"), options: .kaitoFinder())
        let entry = try XCTUnwrap(reader.entries.first { $0.name == "compressed.txt" })
        XCTAssertEqual(entry.formatSpecific["hfsCompressed"], "true")
        XCTAssertEqual(entry.formatSpecific["decmpfsType"], "7")
        XCTAssertEqual(entry.uncompressedSize, 57_000)
        XCTAssertNotNil(entry.compressedSize)
        try await assertPreview("dmg/hfs-zlib.dmg.gz", method: "HFS+ decmpfs (LZVN)",
            digest: "1529342ad87ce73c260a1fa429559fc1f2bd861ac8cca998d0264e7bc90a6439",
            entryName: "compressed.txt", format: .dmg)
    }

    func testDMGDecmpfsTypesMatchReadCapability() throws {
        struct Payload: Decodable { let size: UInt64; let sha256: String; let decmpfsType: UInt32 }
        struct Manifest: Decodable { let payload: [String: Payload] }
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf:
            fixtures.appendingPathComponent("dmg/manifest-decmpfs.json")))
        let bytes = try fixtureData("dmg/hfs-decmpfs.dmg.gz")
        let reader = try ArchiveReader.open(data: bytes, options: .kaitoFinder())
        XCTAssertEqual(reader.format, .dmg)
        XCTAssertEqual(Set(reader.entries.map(\.name)), Set(manifest.payload.keys))
        XCTAssertEqual(Set(manifest.payload.values.map(\.decmpfsType)), [1, 3, 4, 5, 7, 8, 9, 10, 11, 12, 13])
        for entry in reader.entries {
            let expected = try XCTUnwrap(manifest.payload[entry.name])
            XCTAssertEqual(entry.formatSpecific["hfsCompressed"], "true", entry.name)
            XCTAssertEqual(entry.formatSpecific["decmpfsType"], String(expected.decmpfsType), entry.name)
            XCTAssertEqual(entry.uncompressedSize, expected.size, entry.name)
            XCTAssertNotNil(entry.compressedSize, entry.name)
            if [5, 13].contains(expected.decmpfsType) {
                // 未対応 type もサイズは公開されるため、サイズの有無だけで許可しない。
                try assertListedButUnreadable(bytes, format: .dmg, entryName: entry.name,
                                              reason: "decmpfs (type \(expected.decmpfsType))")
            } else {
                let capability = EntryReadCapability(entry: entry, isDirectory: false, format: .dmg)
                XCTAssertTrue(capability.canPreview, capability.reason ?? entry.name)
                XCTAssertTrue(capability.canOpen, capability.reason ?? entry.name)
                XCTAssertTrue(entry.methodDescription.hasPrefix("HFS+ decmpfs ("), entry.name)
                XCTAssertEqual(SHA256.hash(data: try reader.read(entry)).map { String(format: "%02x", $0) }.joined(),
                               expected.sha256, entry.name)
            }
        }
    }

    func testDMGDecmpfsUnknownOrMissingTypesCannotBePreviewed() {
        // fixture にない type と属性欠落も、本文を読まずに公開メタデータだけで拒否する。
        for type: String? in ["14", "99", nil] {
            var specific = ["hfsCompressed": "true"]
            specific["decmpfsType"] = type
            let entry = ArchiveEntry(index: 0, rawName: RawName(bytes: Array("compressed.txt".utf8)),
                name: "compressed.txt", pathComponents: ["compressed.txt"], kind: .file,
                uncompressedSize: 840, compressedSize: 840, modificationDate: nil, posixPermissions: nil,
                isEncrypted: false, solidGroup: -1, crc32: nil, methodDescription: "HFS+ decmpfs", formatSpecific: specific)
            let capability = EntryReadCapability(entry: entry, isDirectory: false, format: .dmg)
            XCTAssertEqual(capability.refusal, .unsupportedMethod(entry.methodDescription))
            XCTAssertFalse(capability.canPreview)
            XCTAssertFalse(capability.canOpen)
        }
    }

    func testCHMUnknownSectionCannotBePreviewed() throws {
        // KaitoKit の CHMReaderTests と同じく LZXC の署名だけを変える。
        let bytes = try mutatedFixture("chm/basic.chm.gz", script: """
        control = d.index(b'LZXC')
        d[control] = ord('Q')
        """)
        let entry = try assertListedButUnreadable(bytes, format: .chm, entryName: "index.htm", reason: "section compression")
        XCTAssertEqual(entry.methodDescription, "unknown")
        let reader = try ArchiveReader.open(data: bytes, options: .kaitoFinder())
        let system = try XCTUnwrap(reader.entries.first { $0.name == "#SYSTEM" })
        XCTAssertTrue(EntryReadCapability(entry: system, isDirectory: false, format: .chm).canPreview)
        XCTAssertEqual(try reader.read(system).count, 68)
    }

    func testISOZisofs2AndMultiExtentCannotBePreviewed() throws {
        for (mutation, reason) in [
            ("d[zf + 3] = 2", "zisofs"),
            // 同じ directory record を二つの extent として並べる。metadata の範囲内で完結させる。
            ("record = d[start:start + length]\nrecord[25] |= 0x80\nend = (start // 2048 + 1) * 2048\nassert d[end - length:end] == bytes(length)\nd[start + length:end] = d[start:end - length]\nd[start:start + length] = record", "zisofs multi-extent")
        ] {
            let bytes = try mutatedFixture("iso/zisofs-32k.iso.gz", script: """
            pvd = 16 * 2048
            sector = struct.unpack_from('<I', d, pvd + 156 + 2)[0]
            start = sector * 2048
            while True:
                length = d[start]
                assert length > 0
                name = bytes(d[start + 33:start + 33 + d[start + 32]])
                if name == b'TEXT.TXT;1': break
                start += length
            zf = d.index(b'ZF\\x10\\x01pz', start, start + length)
            \(mutation)
            """)
            let entry = try assertListedButUnreadable(bytes, format: .iso, entryName: "text.txt", reason: reason)
            XCTAssertEqual(entry.formatSpecific["unsupported"], reason)
        }
    }

    @MainActor func testISOZisofsRemainsPreviewable() async throws {
        // ISOZisofsTests の原文 SHA-256。未対応 ZF と通常の zisofs を区別する。
        try await assertPreview("iso/zisofs-32k.iso.gz", method: "zisofs (zlib)",
            digest: "fdc944406443a962675237d2789e0a9a879f7832692c608bb763c8e3f0333a57",
            entryName: "text.txt", format: .iso)
    }

    func testZIPTokenizeRemainsUnsupported() throws {
        let bytes = try mutatedFixture("zip-legacy/shrink.zip", script: """
        import io, zipfile
        archive = zipfile.ZipFile(io.BytesIO(d))
        central = archive.start_dir
        for entry in archive.infolist():
            struct.pack_into('<H', d, entry.header_offset + 8, 7)
            struct.pack_into('<H', d, central + 10, 7)
            central += 46 + sum(struct.unpack_from('<HHH', d, central + 28))
        """)
        let entry = try assertListedButUnreadable(bytes, format: .zip, entryName: "text.txt", reason: "7")
        XCTAssertEqual(entry.methodDescription, "method 7")
    }

    func testUDFExtendedAllocationCannotBePreviewed() throws {
        let bytes = try mutatedFixture("udf/pure150.iso.gz", script: """
        # ECMA-167 の FE: file type 5、情報長 2880 の readme.txt を探す。
        matches = [i for i in range(0, len(d), 2048)
                   if d[i:i + 2] == b'\\x05\\x01' and d[i + 27] == 5
                   and struct.unpack_from('<Q', d, i + 56)[0] == 2880]
        assert len(matches) == 1
        entry = matches[0]
        d[entry + 34] = (d[entry + 34] & ~7) | 2
        length = struct.unpack_from('<H', d, entry + 10)[0]
        struct.pack_into('<H', d, entry + 8, binascii.crc_hqx(d[entry + 16:entry + 16 + length], 0))
        d[entry + 4] = sum(d[entry + i] for i in range(16) if i != 4) & 255
        """)
        let entry = try assertListedButUnreadable(bytes, format: .udf, entryName: "readme.txt", reason: "extended allocation")
        XCTAssertEqual(entry.formatSpecific["unsupported"], "UDF extended allocation descriptors")
    }

    func testWIMSolidAndDMGADCFailBeforePublishingAListing() throws {
        let solid = try mutatedFixture("wim/stored.wim", script: "struct.pack_into('<I', d, 12, 0x0e00)")
        let lzms = try mutatedFixture("wim/stored.wim", script:
            "struct.pack_into('<I', d, 16, struct.unpack_from('<I', d, 16)[0] | 0x80000)")
        for (bytes, reason) in [(solid, "LZMS"), (lzms, "LZMS"), (try fixtureData("dmg/hfs-adc.dmg.gz"), "ADC")] {
            XCTAssertThrowsError(try ArchiveReader.open(data: bytes, options: .kaitoFinder())) {
                guard case .unsupportedMethod(let message) = $0 as? KaitoError else {
                    return XCTFail("一覧前の拒否が得られませんでした: \($0)")
                }
                XCTAssertTrue(message.contains(reason), message)
            }
        }
    }

    func testOldGNUSparseTarListsAndReadsZeroFilledHoles() throws {
        let fixture = try ScenarioFixture(script: """
        fragments = [(3, b'abc'), (1024, b'defg'), (3072, b'hi')]
        body = b''.join(data for _, data in fragments)
        with tarfile.open(p, 'w', format=tarfile.GNU_FORMAT) as writer:
            entry = tarfile.TarInfo('sparse.bin'); entry.type = b'S'; entry.size = len(body)
            writer.addfile(entry, io.BytesIO(body))
            entry = tarfile.TarInfo('after.txt'); entry.size = 5
            writer.addfile(entry, io.BytesIO(b'after'))
        d = bytearray(open(p, 'rb').read())
        def octal(value): return ('%011o' % value).encode() + b'\\x00'
        for index, (offset, data) in enumerate(fragments):
            start = 386 + index * 24
            d[start:start + 12] = octal(offset)
            d[start + 12:start + 24] = octal(len(data))
        d[483:495] = octal(4096)
        d[148:156] = b' ' * 8
        d[148:156] = ('%06o' % sum(d[:512])).encode() + b'\\x00 '
        open(p, 'wb').write(d)
        """, suffix: "tar")
        let reader = try ArchiveReader.open(url: fixture.archive, options: .kaitoFinder())
        XCTAssertEqual(reader.format, .tar)
        XCTAssertEqual(reader.entries.map(\.name), ["sparse.bin", "after.txt"])
        let entry = try XCTUnwrap(reader.entries.first)
        XCTAssertEqual(entry.kind, .file)
        XCTAssertEqual(entry.uncompressedSize, 4096)
        XCTAssertEqual(entry.compressedSize, 9)
        XCTAssertEqual(entry.methodDescription, "tar (sparse)")
        XCTAssertEqual(entry.formatSpecific["sparse"], "GNU.sparse old")
        let capability = EntryReadCapability(entry: entry, isDirectory: false, format: .tar)
        XCTAssertTrue(capability.canPreview, capability.reason ?? entry.name)
        XCTAssertTrue(capability.canOpen, capability.reason ?? entry.name)
        // 先頭・fragment 間・末尾の穴を含む全バイトと、次の entry の境界を検査する。
        var expected = Data(repeating: 0, count: 4096)
        expected.replaceSubrange(3..<6, with: Data("abc".utf8))
        expected.replaceSubrange(1024..<1028, with: Data("defg".utf8))
        expected.replaceSubrange(3072..<3074, with: Data("hi".utf8))
        XCTAssertEqual(try reader.read(entry), expected)
        XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.last)), Data("after".utf8))
    }

    func testNonGNUAndStarSolarisSparseTarFailBeforePublishingAListing() throws {
        let cases: [(String, KaitoError)] = [
            ("non-gnu", .malformed("invalid old GNU sparse header")),
            ("star", .unsupportedMethod("tar sparse entries")),
            ("solaris", .unsupportedMethod("tar sparse entries")),
        ]
        for (sparse, expected) in cases {
            let fixture = try ScenarioFixture(script: """
            with tarfile.open(p, 'w', format=tarfile.PAX_FORMAT) as writer:
                entry = tarfile.TarInfo('before.txt'); entry.size = 6
                writer.addfile(entry, io.BytesIO(b'before'))
                entry = tarfile.TarInfo('sparse.bin')
                if '\(sparse)' == 'non-gnu': entry.type = b'S'
                elif '\(sparse)' == 'star': entry.pax_headers = {'SCHILY.filetype': 'sparse', 'SCHILY.realsize': '4096'}
                else: entry.pax_headers = {'SUN.holesdata': '0 4096'}
                writer.addfile(entry)
            """, suffix: "tar")
            // 先行する通常 file だけの一覧も公開せず、open 全体を失敗させる。
            XCTAssertThrowsError(try ArchiveReader.open(url: fixture.archive, options: .kaitoFinder())) {
                XCTAssertEqual($0 as? KaitoError, expected, "一覧前の拒否が得られませんでした: \($0)")
            }
        }
    }

    @MainActor func testSevenZipDeflate64CanBePreviewedAndOpened() async throws {
        for fixture in ["deflate64-non-solid.7z", "deflate64-solid.7z"] {
            for (name, digest) in [
                ("first.bin", "a078b4e0753e13ab07561237b0d9507f9446982a7ae013b8285a713d26bb29d9"),
                ("second.bin", "318e252cf75fc244620e81039294bf77f79a5b5c24edcc51fa8dc9b9bed6a311")
            ] {
                try await assertPreview("sevenzip-deflate64/" + fixture, method: "Deflate64",
                                        digest: digest, entryName: name, format: .sevenZip)
            }
        }
    }

    @MainActor func testSevenZipRISCVFilterCanBePreviewedAndOpened() async throws {
        try await assertPreview("sevenzip/branch-riscv.7z", method: "RISCV",
            digest: "50707e3abaa5a1b0676e0bd6b120133034ba7358c4584acc2b473207e015a2b8",
            entryName: "code.bin", format: .sevenZip)
    }

    @MainActor func testRAR7CompressedAndRAR5FileCopyAndRAR13CanBePreviewedAndOpened() async throws {
        let helloDigest = SHA256.hash(data: Data("hello world\n".utf8)).map { String(format: "%02x", $0) }.joined()
        try await assertPreview("rar5/m5_rar7_p_emoji130.rar", method: "RAR5 method 3",
            digest: helloDigest, password: String(repeating: "😀", count: 130), format: .rar)
        for (fixture, password): (String, String?) in [("rar5/file-copy.rar", nil), ("rar5/file-copy-aes.rar", "KaitoFixture")] {
            try await assertPreview(fixture, method: "RAR5 file copy",
                digest: "ac15dd767cb2eed6421721727c17c45970f4a7cb41dbb84487782d8290b7dad1",
                password: password, entryName: "b.txt", format: .rar)
        }
        let phrase = Data("RAR15!\r\n".utf8)
        let storedDigest = SHA256.hash(data: phrase).map { String(format: "%02x", $0) }.joined()
        let compressedDigest = SHA256.hash(data: phrase + phrase).map { String(format: "%02x", $0) }.joined()
        try await assertPreview("rar13/normal.rar", method: "RAR1.3 stored",
            digest: storedDigest, entryName: "stored.txt", format: .rar)
        try await assertPreview("rar13/normal.rar", method: "RAR1.3 normal",
            digest: compressedDigest, entryName: "compressed.txt", format: .rar)
    }

    func testFutureRAR5CompressionVersionRemainsUnsupported() {
        // compressionInfo の下位 6 bit が compression version。2 以上は KaitoKit が未対応。
        let entry = ArchiveEntry(index: 0, rawName: RawName(bytes: Array("future.bin".utf8)),
            name: "future.bin", pathComponents: ["future.bin"], kind: .file,
            uncompressedSize: 16, compressedSize: 16, modificationDate: nil, posixPermissions: nil,
            isEncrypted: false, solidGroup: -1, crc32: nil, methodDescription: "RAR5 method 3",
            formatSpecific: ["rarVersion": "7", "compressionInfo": "0x182"])
        let capability = EntryReadCapability(entry: entry, isDirectory: false, format: .rar)
        XCTAssertEqual(capability.refusal, .unsupportedMethod("RAR5 method 3"))
        XCTAssertFalse(capability.canPreview)
        XCTAssertFalse(capability.canOpen)
    }

    @MainActor func testAppleArchiveEntryWithoutDataIsListedButCannotBeRead() async throws {
        let directory = try ArchiveTestDirectory()
        let source = directory.url.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        try Data("hello".utf8).write(to: source.appendingPathComponent("a.txt"))
        // aa manifest は SIZ と SH2 だけを持ち、DAT のない項目を書く。
        let manifest = directory.url.appendingPathComponent("manifest.aar")
        try directory.run(ExternalTool.appleArchive, ["manifest", "-d", source.path, "-o", manifest.path])
        let session = try ArchiveSession(url: manifest)
        XCTAssertEqual(session.format, .appleArchive)
        let entries = await session.entries()
        let entry = try XCTUnwrap(entries.first { $0.name == "a.txt" })
        XCTAssertNotNil(entry.formatSpecific["unsupported"])
        let capability = EntryReadCapability(entry: entry, isDirectory: false, format: session.format)
        XCTAssertEqual(capability.refusal, .unsupportedMethod(entry.methodDescription))
        XCTAssertFalse(capability.canPreview)
        XCTAssertFalse(capability.canOpen)
        await session.close()
        withExtendedLifetime(directory) {}
    }

    func testUnsupportedMarkerRefusesReadingForEveryFormatThatPublishesIt() {
        func entry(_ specific: [String: String]) -> ArchiveEntry {
            ArchiveEntry(index: 0, rawName: RawName(bytes: Array("item.bin".utf8)),
                name: "item.bin", pathComponents: ["item.bin"], kind: .file,
                uncompressedSize: 4, compressedSize: 4, modificationDate: nil, posixPermissions: nil,
                isEncrypted: false, solidGroup: -1, crc32: nil, methodDescription: "stored",
                formatSpecific: specific)
        }
        // reader が一覧に公開した読めない理由を、形式ごとの判定でも同じく断る。
        for format: KaitoKit.ArchiveFormat in [.appleArchive, .asar, .iso, .udf, .wim, .dmg] {
            let refused = EntryReadCapability(entry: entry(["unsupported": "not readable"]), isDirectory: false, format: format)
            XCTAssertEqual(refused.refusal, .unsupportedMethod("stored"), format.rawValue)
            XCTAssertNil(EntryReadCapability(entry: entry([:]), isDirectory: false, format: format).refusal, format.rawValue)
        }
    }

    @MainActor func testCompressedCpioAndBinCueCanBePreviewedAndOpened() async throws {
        let directory = try ArchiveTestDirectory()
        // 1. Compressed cpio (.cpgz / .cpio.gz)
        let plainCpioBytes = try fixtureData("container/newc.cpio")
        let plainCpioURL = directory.url.appendingPathComponent("newc.cpio")
        try plainCpioBytes.write(to: plainCpioURL)
        let plainReader = try ArchiveReader.open(url: plainCpioURL, options: .kaitoFinder())
        let expectedFile = try XCTUnwrap(plainReader.entries.first { $0.kind == .file })
        let expectedCpioData = try plainReader.read(expectedFile)

        for name in ["bundle.cpgz", "bundle.cpio.gz"] {
            let compressedURL = directory.url.appendingPathComponent(name)
            try SingleStreamCompressor.compress(file: plainCpioURL, to: compressedURL, format: .gzip)
            let session = try ArchiveSession(url: compressedURL)
            XCTAssertEqual(session.format, .cpio, name)
            let snapshot = await session.snapshot()
            let entry = try XCTUnwrap(snapshot.entries.first { $0.name == expectedFile.name }, name)
            let capability = EntryReadCapability(entry: entry, isDirectory: false, format: session.format)
            XCTAssertTrue(capability.canPreview, capability.reason ?? name)
            XCTAssertTrue(capability.canOpen, capability.reason ?? name)
            let materializer = EntryMaterializer(session: session,
                temporaryDirectory: ExtractionTemporaryDirectory(root: directory.url.appendingPathComponent("preview-\(name)")))
            let payload = ArchiveEntryPayload(archiveURL: compressedURL, generation: snapshot.generation,
                entryIndex: entry.index, path: entry.name, isDirectory: false)
            let url = try await materializer.materialize(payload, progress: Progress(totalUnitCount: 1))
            XCTAssertEqual(try Data(contentsOf: url), expectedCpioData, name)
            await materializer.close()
        }

        // 2. BIN/CUE (.cue + sibling .bin) and raw sector .mdf
        let binBytes = try fixtureData("bincue/mode1.bin.gz")
        try binBytes.write(to: directory.url.appendingPathComponent("mode1.bin"))
        let cueURL = directory.url.appendingPathComponent("mode1.cue")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("bincue/mode1.cue"), to: cueURL)
        let mdfURL = directory.url.appendingPathComponent("disc.mdf")
        try binBytes.write(to: mdfURL)
        let expectedIsoDigest = "e05455bcbbec58463277e8874036e57bdcf8c49c792a23ce03d6baba0765271c"

        for (archiveURL, label) in [(cueURL, "cue"), (mdfURL, "mdf")] {
            let session = try ArchiveSession(url: archiveURL)
            XCTAssertEqual(session.format, .iso, label)
            let snapshot = await session.snapshot()
            let entry = try XCTUnwrap(snapshot.entries.first { $0.name == "data.bin" }, label)
            let capability = EntryReadCapability(entry: entry, isDirectory: false, format: session.format)
            XCTAssertTrue(capability.canPreview, capability.reason ?? label)
            XCTAssertTrue(capability.canOpen, capability.reason ?? label)
            let materializer = EntryMaterializer(session: session,
                temporaryDirectory: ExtractionTemporaryDirectory(root: directory.url.appendingPathComponent("preview-\(label)")))
            let payload = ArchiveEntryPayload(archiveURL: archiveURL, generation: snapshot.generation,
                entryIndex: entry.index, path: entry.name, isDirectory: false)
            let url = try await materializer.materialize(payload, progress: Progress(totalUnitCount: 1))
            let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, expectedIsoDigest, label)
            await materializer.close()
        }
        withExtendedLifetime(directory) {}
    }

    /// 読み取り専用の形式も、プレビュー・開くと同じ EntryMaterializer の経路で entry の内容を取り出せる。
    @MainActor private func materialized(_ session: ArchiveSession, entry name: String, in directory: URL) async throws -> Data {
        let snapshot = await session.snapshot()
        let entry = try XCTUnwrap(snapshot.entries.first { $0.name == name }, name)
        let capability = EntryReadCapability(entry: entry, isDirectory: false, format: session.format)
        XCTAssertTrue(capability.canPreview, capability.reason ?? name)
        XCTAssertTrue(capability.canOpen, capability.reason ?? name)
        let materializer = EntryMaterializer(session: session, temporaryDirectory: ExtractionTemporaryDirectory(
            root: directory.appendingPathComponent("preview-" + UUID().uuidString)))
        let payload = ArchiveEntryPayload(archiveURL: session.sourceURL, generation: snapshot.generation,
            entryIndex: entry.index, path: entry.name, isDirectory: false)
        do {
            let url = try await materializer.materialize(payload, progress: Progress(totalUnitCount: 1))
            let bytes = try Data(contentsOf: url)
            await materializer.close()
            return bytes
        } catch {
            await materializer.close()
            throw error
        }
    }

    @MainActor func testAppleArchiveLZFSETarLZFSEAsarAndSnappyMaterializeEntryBytes() async throws {
        let directory = try ArchiveTestDirectory()
        // LZFSE の block（bvx2）になるよう、圧縮の効く 64 KiB 超の本文を使う。framed Snappy では複数のチャンクにまたがる。
        var text = ""
        for line in 0..<2000 { text += "line \(line % 37): KaitoFinder fixture text\n" }
        let note = Data(text.utf8)
        let noteURL = directory.url.appendingPathComponent("note.txt")
        try note.write(to: noteURL)

        // 1. Apple Archive: aa archive が作った書庫を読む。既存の .aar は編集せず、形式で断る。
        let aaSource = directory.url.appendingPathComponent("aa-source", isDirectory: true)
        try FileManager.default.createDirectory(at: aaSource.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try note.write(to: aaSource.appendingPathComponent("docs/note.txt"))
        let aaURL = directory.url.appendingPathComponent("tool.aar")
        try directory.run(ExternalTool.appleArchive, ["archive", "-d", aaSource.path, "-o", aaURL.path])
        let aaSession = try ArchiveSession(url: aaURL)
        XCTAssertEqual(aaSession.format, .appleArchive)
        XCTAssertNil(aaSession.capabilities.mode)
        XCTAssertEqual(aaSession.capabilities.refusal, .format("Apple Archive"))
        let aaBytes = try await materialized(aaSession, entry: "docs/note.txt", in: directory.url)
        XCTAssertEqual(aaBytes, note)
        await aaSession.close()

        // GyoshukuKit で作った .aar も同じく読め、作成後は読み取り専用になる。
        let createdURL = directory.url.appendingPathComponent("created.aar")
        _ = try ArchiveCreationTransaction.run(
            plan: .init(sources: [noteURL], destination: createdURL, format: .appleArchive), progress: Progress())
        let createdSession = try ArchiveSession(url: createdURL)
        XCTAssertEqual(createdSession.format, .appleArchive)
        XCTAssertNil(createdSession.capabilities.mode)
        XCTAssertEqual(createdSession.capabilities.refusal, .format("Apple Archive"))
        let createdBytes = try await materialized(createdSession, entry: "note.txt", in: directory.url)
        XCTAssertEqual(createdBytes, note)
        await createdSession.close()

        // 2. 単独の .lzfse（compression_tool の出力）
        let lzfseURL = directory.url.appendingPathComponent("note.txt.lzfse")
        try directory.run(ExternalTool.compressionTool, ["-encode", "-a", "lzfse", "-i", noteURL.path, "-o", lzfseURL.path])
        XCTAssertEqual(try Data(contentsOf: lzfseURL).prefix(4), Data("bvx2".utf8))
        let lzfseSession = try ArchiveSession(url: lzfseURL)
        XCTAssertEqual(lzfseSession.format, .lzfse)
        XCTAssertNil(lzfseSession.capabilities.mode)
        let lzfseEntries = await lzfseSession.entries()
        let lzfseBytes = try await materialized(lzfseSession, entry: XCTUnwrap(lzfseEntries.first).name, in: directory.url)
        XCTAssertEqual(lzfseBytes, note)
        await lzfseSession.close()

        // 3. tar.lzfse: bsdtar の tar を compression_tool で圧縮する。読めて、書き直しで編集できる。
        let tarURL = directory.url.appendingPathComponent("bundle.tar")
        try directory.run(ExternalTool.bsdtar, ["--no-mac-metadata", "--no-xattrs", "-cf", tarURL.path,
                                                "-C", directory.url.path, "note.txt"])
        let tarLZFSEURL = directory.url.appendingPathComponent("bundle.tar.lzfse")
        try directory.run(ExternalTool.compressionTool, ["-encode", "-a", "lzfse", "-i", tarURL.path, "-o", tarLZFSEURL.path])
        XCTAssertEqual(try Data(contentsOf: tarLZFSEURL).prefix(4), Data("bvx2".utf8))
        let tarSession = try ArchiveSession(url: tarLZFSEURL)
        XCTAssertEqual(tarSession.format, .tar)
        XCTAssertEqual(tarSession.capabilities.mode, .rewrite(.tarLZFSE))
        let tarBytes = try await materialized(tarSession, entry: "note.txt", in: directory.url)
        XCTAssertEqual(tarBytes, note)
        await tarSession.close()

        // 4. Electron ASAR (.asar): packed の項目は読め、unpacked の項目は理由つきで断る。
        let jsonStr = "{\"files\":{\"index.js\":{\"size\":5,\"offset\":\"0\"},\"native.node\":{\"size\":16,\"unpacked\":true}}}"
        let jsonBytes = Data(jsonStr.utf8)
        let aligned = (jsonBytes.count + 3) & ~3
        var asarBytes = Data()
        func appendLE32(_ v: UInt32) {
            asarBytes.append(contentsOf: [UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
        }
        appendLE32(4)
        appendLE32(UInt32(8 + aligned))
        appendLE32(UInt32(4 + aligned))
        appendLE32(UInt32(jsonBytes.count))
        asarBytes.append(jsonBytes)
        asarBytes.append(Data(repeating: 0, count: aligned - jsonBytes.count))
        asarBytes.append(Data("hello".utf8))
        let asarURL = directory.url.appendingPathComponent("app.asar")
        try asarBytes.write(to: asarURL)
        let asarSession = try ArchiveSession(url: asarURL)
        XCTAssertEqual(asarSession.format, .asar)
        let asarEntries = await asarSession.entries()
        let indexEntry = try XCTUnwrap(asarEntries.first { $0.name == "index.js" })
        let unpackedEntry = try XCTUnwrap(asarEntries.first { $0.name == "native.node" })
        XCTAssertNil(asarSession.capabilities.mode)
        XCTAssertEqual(asarEntries.count, 2)
        XCTAssertEqual(indexEntry.uncompressedSize, 5)
        XCTAssertFalse(EntryReadCapability(entry: unpackedEntry, isDirectory: false, format: .asar).canPreview)
        let indexBytes = try await materialized(asarSession, entry: "index.js", in: directory.url)
        XCTAssertEqual(indexBytes, Data("hello".utf8))
        await asarSession.close()

        // 5. framed Snappy (.sz): 非圧縮チャンク二つにまたがる stream と、そのチャンクの CRC32C を読む。
        let szURL = directory.url.appendingPathComponent("note.txt.sz")
        try FramedSnappyFixture.frame(note).write(to: szURL)
        let szSession = try ArchiveSession(url: szURL)
        XCTAssertEqual(szSession.format, .snappy)
        XCTAssertNil(szSession.capabilities.mode)
        let szEntries = await szSession.entries()
        let szBytes = try await materialized(szSession, entry: XCTUnwrap(szEntries.first).name, in: directory.url)
        XCTAssertEqual(szBytes, note)
        await szSession.close()

        withExtendedLifetime(directory) {}
    }
}
