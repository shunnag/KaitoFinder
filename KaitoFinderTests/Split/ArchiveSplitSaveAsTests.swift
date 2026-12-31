import AppKit
import GyoshukuKit
import KaitoKit
import Synchronization
import XCTest
@testable import KaitoFinder

nonisolated final class ArchiveSplitSaveAsTests: XCTestCase {
    @MainActor func testSaveAsBothModesSameNoneAndCustomKeepsOriginalAndSwitchesDocument() async throws {
        for behavior: ArchivePreferences.SaveBehavior in [.immediate, .onSave] {
            for choice in 0..<3 { // original, none, custom
                let fixture = try DeferredSplitSaveFixture(format: .zip, behavior: behavior), document = fixture.document
                defer { document.close() }
                var expected = fixture.contents
                if behavior == .onSave {
                    _ = try await document.rename(fixture.node("file0.txt"), to: "pending.txt", progress: Progress())
                    _ = try await document.append(urls: [fixture.file(count: 95000)], to: "", progress: Progress())
                    expected["pending.txt"] = expected.removeValue(forKey: "file0.txt")
                    expected["added.txt"] = DeferredSplitSaveFixture.bytes(95000)
                }
                let destination = fixture.root.appendingPathComponent("new-name.zip")
                let creator = ArchiveCreationController(store: fixture.store)
                creator.destinationHandler = { save, _ in
                    let controls = try XCTUnwrap(save.splitControls)
                    XCTAssertEqual(controls.choices.indexOfSelectedItem, 1)
                    XCTAssertEqual(try controls.schedule(), .uniform(size: UInt64(fixture.size)))
                    save.formatPopup.selectItem(at: try XCTUnwrap(ArchiveSavePanelController.formats.firstIndex(of: .zip)))
                    save.changeFormat(save.formatPopup)
                    if choice == 1 { controls.choices.selectItem(at: 0) }
                    if choice == 2 {
                        controls.choices.selectItem(at: controls.choices.numberOfItems - 1)
                        controls.number.stringValue = "64"; controls.units.selectItem(at: 0)
                    }
                    controls.changeChoice(nil)
                    return destination
                }
                if behavior == .onSave { try await document.savePendingAs(using: creator, on: nil, progress: Progress()) }
                else {
                    let controller = ArchiveWindowController(preferencesStore: fixture.store)
                    document.addWindowController(controller)
                    let session = try XCTUnwrap(document.session), snapshot = await session.snapshot()
                    controller.display(EntryNode.tree(from: snapshot.entries), session: session,
                        materializationController: document.materializationController())
                    try await controller.saveArchiveAs(using: creator)
                }
                let output = choice == 1 ? destination : destination.appendingPathExtension("001")
                XCTAssertEqual(document.fileURL?.resolvingSymlinksInPath(), output.resolvingSymlinksInPath())
                XCTAssertEqual(document.session?.sourceURL.resolvingSymlinksInPath(), output.resolvingSymlinksInPath())
                XCTAssertEqual(try fixture.parts(), fixture.original)
                XCTAssertEqual(try DeferredSaveFixture.contents(output), expected)
                XCTAssertEqual(document.fileModificationDate, try FileManager.default.attributesOfItem(atPath: output.path)[.modificationDate] as? Date)
                XCTAssertFalse(document.isDocumentEdited)
                XCTAssertFalse(document.undoManager!.canUndo)
                XCTAssertTrue(document.pendingChanges.isEmpty)
                if choice == 1 {
                    XCTAssertNil(document.session?.volumeLayout)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathExtension("001").path))
                } else {
                    let size = UInt64(choice == 0 ? fixture.size : 65536)
                    let layout = try XCTUnwrap(document.session?.volumeLayout)
                    XCTAssertEqual(layout.savedSchedule, .uniform(size: size))
                    XCTAssertTrue(layout.volumes.dropLast().allSatisfy { $0.length == size })
                    XCTAssertFalse(FileManager.default.fileExists(atPath: layout.nextVolumeURL.path))
                    let joined = try layout.volumes.reduce(into: Data()) { $0.append(try Data(contentsOf: $1.url)) }
                    XCTAssertEqual(joined, fixture.work.bytes)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("new-name.z01").path))
                }
            }
        }
    }

    @MainActor func testSingleFileSourceCustomSplitAndOneVolumeMetadata() async throws {
        for behavior: ArchivePreferences.SaveBehavior in [.immediate, .onSave] {
            let fixture = try DeferredSaveFixture(behavior: behavior), document = fixture.document
            defer { document.close() }
            let creator = ArchiveCreationController(store: fixture.store)
            let output = fixture.directory.url.appendingPathComponent("single-to-split.zip")
            creator.destinationHandler = { save, _ in
                let controls = try XCTUnwrap(save.splitControls)
                XCTAssertNil(try controls.schedule()); XCTAssertEqual(controls.choices.numberOfItems, 2)
                controls.choices.selectItem(at: 1); controls.number.stringValue = "64"; controls.units.selectItem(at: 0)
                return output
            }
            if behavior == .onSave { try await document.savePendingAs(using: creator, on: nil, progress: Progress()) }
            else {
                document.configureSplitCreation(creator)
                let existing = try await ArchiveCreationController.existingArchive(from: XCTUnwrap(document.session), progress: Progress())
                let gate = try await creator.create(sources: [], existing: existing)
                try await document.switchBackingFile(to: XCTUnwrap(gate))
            }
            let gate = output.appendingPathExtension("001")
            XCTAssertEqual(document.fileURL?.resolvingSymlinksInPath(), gate.resolvingSymlinksInPath())
            XCTAssertEqual(try Data(contentsOf: fixture.archive), fixture.original)
            XCTAssertEqual(document.session?.volumeLayout?.volumes.count, 1)
            XCTAssertEqual(document.session?.volumeLayout?.uniformSize, 65536)
            let reopened = try ArchiveSession(url: gate, splitEditing: .immediate)
            XCTAssertTrue(reopened.capabilities.splitIrreversible)
            XCTAssertEqual(reopened.volumeLayout?.savedSchedule, .uniform(size: 65536))
            await reopened.close()
        }
    }

    @MainActor func testNewSetRejectsGateEveryPlannedMemberAndNextNameBeforeWriting() async throws {
        let fixture = try DeferredSplitSaveFixture(format: .tar), session = try XCTUnwrap(fixture.document.session)
        defer { fixture.document.close() }
        let existing = try await ArchiveCreationController.existingArchive(from: session, progress: Progress())
        let destination = fixture.root.appendingPathComponent("new.tar")
        let size = UInt64(fixture.size)
        // Stored tar W has the same length as the original (all entries carried unchanged).
        let length = fixture.original.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        let volumes = try VolumePlan(totalLength: length, schedule: .uniform(size: size), scheme: .numbered(stem: "new.tar", width: 3))
        var plan = ArchiveCreationPlan(sources: [], destination: destination, format: .tar, existing: existing)
        plan.splitSchedule = .uniform(size: size)
        for name in volumes.volumes.map(\.name) + [volumes.nextVolumeName] {
            let occupied = fixture.root.appendingPathComponent(name), sentinel = Data("keep occupant".utf8)
            try sentinel.write(to: occupied)
            var hooks = ArchiveSplitSaveHooks()
            hooks.didProduceWork = { _ in XCTFail("Must refuse occupied names before W") }
            XCTAssertThrowsError(try ArchiveCreationTransaction.run(plan: plan, progress: Progress(),
                volumeIndex: fixture.index, metadataStore: fixture.metadata, splitHooks: hooks)) { error in
                    XCTAssertEqual((error as? ArchiveSplitSaveFailure)?.errorDescription, String(localized: "同じ名前の分割ファイルが既にあります。"))
                }
            XCTAssertEqual(try Data(contentsOf: occupied), sentinel)
            XCTAssertEqual(try fixture.parts(), fixture.original)
            XCTAssertTrue(try fixture.index.entries().isEmpty)
            try FileManager.default.removeItem(at: occupied)
        }
    }

    @MainActor func testLateCollisionPreservesForeignFileAndSource() async throws {
        let fixture = try DeferredSplitSaveFixture(), session = try XCTUnwrap(fixture.document.session)
        defer { fixture.document.close() }
        let existing = try await ArchiveCreationController.existingArchive(from: session, progress: Progress())
        let destination = fixture.root.appendingPathComponent("collision.7z"), foreign = destination.appendingPathExtension("001")
        var plan = ArchiveCreationPlan(sources: [], destination: destination, format: .sevenZip, existing: existing)
        plan.splitSchedule = .uniform(size: 65536)
        XCTAssertThrowsError(try ArchiveCreationTransaction.run(plan: plan, progress: Progress(), willPublish: {
            try Data("foreign".utf8).write(to: foreign)
        }, volumeIndex: fixture.index, metadataStore: fixture.metadata))
        XCTAssertEqual(try Data(contentsOf: foreign), Data("foreign".utf8))
        XCTAssertEqual(try fixture.parts(), fixture.original)
        XCTAssertTrue(try fixture.index.entries().isEmpty)
    }

    @MainActor func testSplitControlsValidateSizeAndKeepAccessoryDimensionsStable() throws {
        let defaults = try ArchivePreferencesTestDefaults()
        let save = ArchiveSavePanel(sources: [], existingURL: URL(fileURLWithPath: "/tmp/source.zip"), defaults: defaults.defaults)
        let controls = try XCTUnwrap(save.splitControls), accessory = try XCTUnwrap(save.panel.accessoryView)
        let before = accessory.fittingSize
        controls.choices.selectItem(at: 1); controls.changeChoice(nil)
        controls.units.selectItem(at: 0)
        for invalid in ["0", "63", "-64", "nan", "999999999999999999999999999"] {
            controls.number.stringValue = invalid
            XCTAssertThrowsError(try controls.schedule(), invalid)
        }
        controls.number.stringValue = "64"
        XCTAssertEqual(try controls.schedule(), .uniform(size: 65536))
        for (unit, size) in [(0, UInt64(65536)), (1, UInt64(67108864)), (2, UInt64(68719476736))] {
            controls.units.selectItem(at: unit)
            XCTAssertEqual(try controls.schedule(), .uniform(size: size))
        }
        accessory.layoutSubtreeIfNeeded()
        XCTAssertEqual(accessory.fittingSize, before)
        XCTAssertNil(ArchiveSavePanel(sources: [], defaults: defaults.defaults).splitControls, "New Archive remains unchanged")
    }

    /// 拡張子を隠している間の名前欄は、候補のままなら最後の拡張子だけを、入力し直した後は本体だけを返す。分割の名前は、どちらからも
    /// 分割しないで保存したときの名前に .001 を付けたものになる。
    @MainActor func testSplitNamesKeepTheWholeExtensionOfEveryFormat() throws {
        let directory = try ArchiveTestDirectory(), suite = try ArchivePreferencesTestDefaults()
        let store = ArchivePreferencesStore(defaults: suite.defaults), formats = ArchivePreferences.formats
        for (offset, format) in formats.enumerated() {
            store.preferences.defaultFormat = format
            let ext = ArchiveCreationPlan.filenameExtension(for: format), hidden = "." + ext.split(separator: ".").last!
            let next = formats[(offset + 1) % formats.count], nextExtension = ArchiveCreationPlan.filenameExtension(for: next)
            // パネルを作るのは遅いので、どの形式でも同じ組は代表の形式だけで確かめる。
            let isRepresentative = [.zip, .tarGzip, .tarCompress].contains(format)
            for (source, stem) in [("photos.gz.zip", "photos.gz")] + (isRepresentative ? [("review.tar.gz", "review"), ("photos.tar.7z", "photos.tar")] : []) {
                let save = ArchiveSavePanel(sources: [], existingURL: directory.url.appendingPathComponent(source), store: store)
                let choices = try XCTUnwrap(save.splitControls).choices
                func choose(_ popup: NSPopUpButton, _ index: Int) {
                    popup.selectItem(at: index)
                    XCTAssertTrue(popup.sendAction(popup.action, to: popup.target))
                }
                XCTAssertEqual(save.panel.nameFieldStringValue, stem + hidden)
                choose(choices, 0)
                XCTAssertEqual(save.panel.nameFieldStringValue, stem + hidden, "The same choice again changes nothing")
                for _ in 0..<2 {
                    choose(choices, choices.numberOfItems - 1)
                    XCTAssertEqual(save.panel.nameFieldStringValue, stem + "." + ext + ".001")
                    let url = directory.url.appendingPathComponent(save.panel.nameFieldStringValue)
                    XCTAssertEqual(save.baseDestination(url).lastPathComponent, stem + "." + ext)
                    XCTAssertNoThrow(try save.panel(save.panel, validate: url))
                    choose(choices, 0)
                    XCTAssertEqual(save.panel.nameFieldStringValue, stem + hidden, "The extension is hidden again")
                }
                choose(choices, choices.numberOfItems - 1)
                choose(save.formatPopup, (offset + 1) % formats.count)
                XCTAssertEqual(save.panel.nameFieldStringValue, stem + "." + nextExtension + ".001")
                store.preferences.defaultFormat = format
            }
            for (entered, isHidden, name) in !isRepresentative ? [] : [("typed", true, "typed." + ext), ("notes.v1.2", true, "notes.v1.2." + ext), ("disk.001", true, "disk.001." + ext),
                                              ("disk." + ext + ".001", true, "disk." + ext), ("notes.gz", false, "notes.gz"), ("edited." + ext.uppercased(), false, "edited." + ext.uppercased())] {
                let save = ArchiveSavePanel(sources: [], existingURL: directory.url.appendingPathComponent("review.zip"), store: store)
                let choices = try XCTUnwrap(save.splitControls).choices
                save.panel.nameFieldStringValue = entered
                save.panel.isExtensionHidden = isHidden
                XCTAssertEqual(save.panel.nameFieldStringValue, entered)
                choices.selectItem(at: choices.numberOfItems - 1)
                XCTAssertTrue(choices.sendAction(choices.action, to: choices.target))
                XCTAssertEqual(save.panel.nameFieldStringValue, name + ".001")
            }
        }
    }

    @MainActor func testSplitSourceStartsWithTheWholeExtensionOfEveryFormat() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        for format in ArchivePreferences.formats {
            store.preferences.defaultFormat = format
            let ext = ArchiveCreationPlan.filenameExtension(for: format), gate = URL(fileURLWithPath: "/tmp/review.tar.gz.001")
            let layout = ArchiveVolumeLayout(scheme: .numbered(stem: "review.tar.gz", width: 3), volumes: [.init(url: gate, length: 65536)], openedVolumeIndex: 0)
            let save = ArchiveSavePanel(sources: [], existingURL: gate, store: store, sourceLayout: layout)
            XCTAssertEqual(save.panel.nameFieldStringValue, "review." + ext + ".001")
            let choices = try XCTUnwrap(save.splitControls).choices
            choices.selectItem(at: choices.numberOfItems - 1)
            XCTAssertTrue(choices.sendAction(choices.action, to: choices.target))
            XCTAssertEqual(save.panel.nameFieldStringValue, "review." + ext + ".001", "Another size keeps the name")
        }
    }

    /// 分割中のパネルで入力した名前は、そのまま先頭巻の名前になる。`isExtensionHidden` が隠したままの値でも、サイズの選び直しで拡張子を足さない。
    @MainActor func testAnotherSplitSizeKeepsTheTypedNameOfASplitSource() throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        for format in [GyoshukuKit.ArchiveFormat.zip, .tarGzip, .tarCompress] {
            store.preferences.defaultFormat = format
            let ext = ArchiveCreationPlan.filenameExtension(for: format), gate = URL(fileURLWithPath: "/tmp/review.zip.001")
            let layout = ArchiveVolumeLayout(scheme: .numbered(stem: "review.zip", width: 3), volumes: [.init(url: gate, length: 65536)], openedVolumeIndex: 0)
            // 拡張子のない二つは、サイズを変えずに保存したときと同じく、形式に合わない名前として断られる。
            for (entered, name, isAccepted) in [("notes." + ext, "notes." + ext + ".001", true), ("notes." + ext + ".001", "notes." + ext + ".001", true),
                                                ("NOTES." + ext.uppercased(), "NOTES." + ext.uppercased() + ".001", true),
                                                ("notes", "notes.001", false), ("notes.001", "notes.001", false)] {
                for isHidden in [true, false] {
                    let save = ArchiveSavePanel(sources: [], existingURL: gate, store: store, sourceLayout: layout)
                    let choices = try XCTUnwrap(save.splitControls).choices
                    save.panel.nameFieldStringValue = entered
                    save.panel.isExtensionHidden = isHidden
                    XCTAssertEqual(save.panel.nameFieldStringValue, entered)
                    XCTAssertEqual(save.panel.isExtensionHidden, isHidden)
                    choices.selectItem(at: choices.numberOfItems - 1)
                    XCTAssertTrue(choices.sendAction(choices.action, to: choices.target))
                    XCTAssertEqual(save.panel.nameFieldStringValue, name, "\(entered) hidden \(isHidden)")
                    let url = gate.deletingLastPathComponent().appendingPathComponent(save.panel.nameFieldStringValue)
                    if isAccepted { XCTAssertNoThrow(try save.panel(save.panel, validate: url)) }
                    else { XCTAssertThrowsError(try save.panel(save.panel, validate: url)) }
                }
            }
        }
    }

    /// 表示中のパネルで分割をやめると、名前が変わらなくても、形式の拡張子まで付いた名前で開き直す。表示したまま型を戻すと、AppKit が拡張子を重ねる。
    /// 空の名前は空のまま残す。分割しないまま選び直しても、型には触れない。
    @MainActor func testEndingTheSplitReopensThePanelWithTheWholeName() async throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        let gate = URL(fileURLWithPath: "/tmp/review.zip.001")
        let layout = ArchiveVolumeLayout(scheme: .numbered(stem: "review.zip", width: 3), volumes: [.init(url: gate, length: 65536)], openedVolumeIndex: 0)
        for format in [GyoshukuKit.ArchiveFormat.zip, .tarGzip, .tarCompress] {
            store.preferences.defaultFormat = format
            let ext = ArchiveCreationPlan.filenameExtension(for: format), whole = "notes." + ext, upper = "NOTES." + ext.uppercased()
            let alias = "notes." + (ArchiveCreationPlan.acceptedExtensions(for: format).last ?? ext)
            for (entered, name) in [("notes", whole), (whole, whole), ("notes.001", whole), (whole + ".001", whole), (upper, upper), (alias, alias),
                                    ("", ""), (".001", "")] {
                for isHidden in [true, false] {
                    let save = ArchiveSavePanel(sources: [], existingURL: gate, store: store, sourceLayout: layout), closed = save.panel
                    var ended: [(NSApplication.ModalResponse) -> Void] = []
                    save.presentationHandlerForTesting = { ended.append($0) }
                    save.begin { _ in }
                    defer { save.cancel() }
                    closed.nameFieldStringValue = entered
                    closed.isExtensionHidden = isHidden
                    let label = "\(ext) from '\(entered)' hidden \(isHidden)"
                    try choose(0, in: save)
                    XCTAssertTrue(save.isReconfiguring, label)
                    guard save.isReconfiguring else { continue }
                    ended[0](.cancel)
                    try await waitUntil { ended.count == 2 }
                    XCTAssertFalse(save.panel === closed, label)
                    XCTAssertEqual(save.panel.nameFieldStringValue, name, label)
                    XCTAssertFalse(save.panel.isExtensionHidden, label)
                    if !name.isEmpty {
                        XCTAssertNoThrow(try save.panel(save.panel, validate: gate.deletingLastPathComponent().appendingPathComponent(name)), label)
                    }
                    let type = save.panel.currentContentType
                    try choose(0, in: save)
                    XCTAssertFalse(save.isReconfiguring, "The same choice again changes nothing, \(label)")
                    XCTAssertEqual(save.panel.currentContentType, type, "The same choice again changes nothing, \(label)")
                }
            }
            // .001 まで入力した名前は、サイズを選び直しても、そこから分割を始めても、開き直さない。その後で分割をやめると開き直す。
            for sourceLayout in [layout, nil] {
                let save = ArchiveSavePanel(sources: [], existingURL: URL(fileURLWithPath: "/tmp/review.zip"), store: store, sourceLayout: sourceLayout)
                save.presentationHandlerForTesting = { _ in }
                save.begin { _ in }
                defer { save.cancel() }
                save.panel.nameFieldStringValue = whole + ".001"
                save.panel.isExtensionHidden = false
                try choose(try XCTUnwrap(save.splitControls).choices.numberOfItems - 1, in: save)
                XCTAssertFalse(save.isReconfiguring, "\(ext) from a split source \(sourceLayout != nil)")
                XCTAssertEqual(save.panel.nameFieldStringValue, whole + ".001")
                save.panel.nameFieldStringValue = whole
                try choose(0, in: save)
                XCTAssertTrue(save.isReconfiguring, "\(ext) from a split source \(sourceLayout != nil)")
            }
        }
    }

    /// 表示中のパネルで分割をやめると、形式を変えたときと同じ規則で、ほかの形式のアーカイブの拡張子を一つ置き換える。
    /// 形式の拡張子で終わる名前は、その前にほかの拡張子があっても、入力したまま残す。
    @MainActor func testEndingTheSplitReplacesTheExtensionOfAnotherFormat() async throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        let gate = URL(fileURLWithPath: "/tmp/review.zip.001")
        let layout = ArchiveVolumeLayout(scheme: .numbered(stem: "review.zip", width: 3), volumes: [.init(url: gate, length: 65536)], openedVolumeIndex: 0)
        let cases: [(format: GyoshukuKit.ArchiveFormat, names: [(entered: String, ended: String)])] = [
            (.tarGzip, [("backup.zip", "backup.tar.gz"), ("backup.zip.001", "backup.tar.gz"), ("BACKUP.ZIP", "BACKUP.tar.gz"),
                        ("notes.tar", "notes.tar.gz"), ("notes.tar.xz.001", "notes.tar.gz"), ("notes.v1.2.7z", "notes.v1.2.tar.gz"),
                        ("backup.tar.zip", "backup.tar.tar.gz"),
                        ("backup.zip.tar.gz", "backup.zip.tar.gz"), ("backup.zip.tar.gz.001", "backup.zip.tar.gz"), ("backup.zip.tgz", "backup.zip.tgz"),
                        // .gz だけの名前は、どの形式のアーカイブの拡張子でもない。
                        ("notes.gz", "notes.gz.tar.gz"), ("notes.v1.2", "notes.v1.2.tar.gz"), (".zip", ".zip.tar.gz")]),
            (.zip, [("notes.tar.gz", "notes.zip"), ("notes.tgz.001", "notes.zip"), ("notes.tar.gz.zip", "notes.tar.gz.zip"), ("notes.gz", "notes.gz.zip")]),
            (.tar, [("notes.tar.gz", "notes.tar"), ("backup.zip", "backup.tar"), ("backup.zip.tar", "backup.zip.tar")])]
        for (format, names) in cases {
            store.preferences.defaultFormat = format
            for (entered, name) in names {
                for isHidden in [true, false] {
                    let save = ArchiveSavePanel(sources: [], existingURL: gate, store: store, sourceLayout: layout)
                    var ended: [(NSApplication.ModalResponse) -> Void] = []
                    save.presentationHandlerForTesting = { ended.append($0) }
                    save.begin { _ in }
                    defer { save.cancel() }
                    save.panel.nameFieldStringValue = entered
                    save.panel.isExtensionHidden = isHidden
                    let label = "\(format) from '\(entered)' hidden \(isHidden)"
                    try choose(0, in: save)
                    XCTAssertTrue(save.isReconfiguring, label)
                    guard save.isReconfiguring else { continue }
                    ended[0](.cancel)
                    try await waitUntil { ended.count == 2 }
                    XCTAssertEqual(save.panel.nameFieldStringValue, name, label)
                    XCTAssertNoThrow(try save.panel(save.panel, validate: gate.deletingLastPathComponent().appendingPathComponent(name)), label)
                    let typed = entered.hasSuffix(".001") ? String(entered.dropLast(4)) : entered
                    for previous in typed == name ? [] : ArchivePreferences.formats where previous != format {
                        XCTAssertEqual(save.controller.filenameByChangingFormat(typed, previousExtension: ArchiveCreationPlan.filenameExtension(for: previous)),
                                       name, "Changing the format from \(previous) gives the same name, \(label)")
                    }
                }
            }
        }
    }

    /// 分割を始めるときの名前は、ほかの形式の拡張子を置き換えない。続けて分割をやめると、分割中の名前から決める。
    /// 拡張子を隠したままのパネルは、分割しないで保存する名前と同じく形式の拡張子を足すので、やめてもその名前が残る。
    @MainActor func testEndingTheSplitFollowsTheNameShownWhileSplitting() async throws {
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        store.preferences.defaultFormat = .tarGzip
        for (entered, isHidden, split, name) in [("backup.zip", false, "backup.zip.001", "backup.tar.gz"),
                                                 ("backup.zip.001", false, "backup.zip.001", "backup.tar.gz"),
                                                 ("backup.zip", true, "backup.zip.tar.gz.001", "backup.zip.tar.gz"),
                                                 ("backup.zip.001", true, "backup.zip.001.tar.gz.001", "backup.zip.001.tar.gz"),
                                                 ("notes", true, "notes.tar.gz.001", "notes.tar.gz")] {
            let save = ArchiveSavePanel(sources: [], existingURL: URL(fileURLWithPath: "/tmp/review.zip"), store: store)
            var ended: [(NSApplication.ModalResponse) -> Void] = []
            save.presentationHandlerForTesting = { ended.append($0) }
            save.begin { _ in }
            defer { save.cancel() }
            save.panel.nameFieldStringValue = entered
            save.panel.isExtensionHidden = isHidden
            let label = "'\(entered)' hidden \(isHidden)"
            func finishReopening() async throws {
                guard save.isReconfiguring else { return }
                let count = ended.count
                ended[count - 1](.cancel)
                try await waitUntil { ended.count == count + 1 }
            }
            try choose(try XCTUnwrap(save.splitControls).choices.numberOfItems - 1, in: save)
            XCTAssertEqual(save.isReconfiguring, entered != split, label)
            try await finishReopening()
            XCTAssertEqual(save.panel.nameFieldStringValue, split, label)
            try choose(0, in: save)
            XCTAssertTrue(save.isReconfiguring, label)
            try await finishReopening()
            XCTAssertEqual(save.panel.nameFieldStringValue, name, label)
        }
    }

    /// 開く前のパネルで分割をやめても、入力した名前からは .001 を除くだけで、拡張子は足しも置き換えもしない。
    /// 1 ファイルの圧縮を選べるのは新規アーカイブのパネルだけで、分割の選択はない。
    @MainActor func testEndingTheSplitBeforePresentationOnlyRemovesTheVolumeSuffix() throws {
        let directory = try ArchiveTestDirectory(), source = directory.url.appendingPathComponent("report.pdf")
        try Data("single file".utf8).write(to: source)
        let suite = try ArchivePreferencesTestDefaults(), store = ArchivePreferencesStore(defaults: suite.defaults)
        store.preferences.defaultFormat = .tarGzip
        let gate = URL(fileURLWithPath: "/tmp/review.zip.001")
        let layout = ArchiveVolumeLayout(scheme: .numbered(stem: "review.zip", width: 3), volumes: [.init(url: gate, length: 65536)], openedVolumeIndex: 0)
        for (entered, name) in [("backup.zip.001", "backup.zip"), ("backup.zip", "backup.zip"), ("notes.001", "notes"), ("notes.tar.gz.001", "notes.tar.gz"),
                                ("", ""), (".001", "")] {
            for isHidden in [true, false] {
                let save = ArchiveSavePanel(sources: [], existingURL: gate, store: store, sourceLayout: layout)
                save.panel.nameFieldStringValue = entered
                save.panel.isExtensionHidden = isHidden
                try choose(0, in: save)
                XCTAssertFalse(save.isReconfiguring, "'\(entered)' hidden \(isHidden)")
                XCTAssertEqual(save.panel.nameFieldStringValue, name, "'\(entered)' hidden \(isHidden)")
                XCTAssertFalse(save.controller.offersSingleStream)
            }
        }
        let creation = ArchiveSavePanel(sources: [source], store: store)
        XCTAssertTrue(creation.controller.offersSingleStream)
        XCTAssertNil(creation.splitControls)
    }

    @MainActor private func choose(_ index: Int, in save: ArchiveSavePanel) throws {
        let choices = try XCTUnwrap(save.splitControls).choices
        choices.selectItem(at: index)
        XCTAssertTrue(choices.sendAction(choices.action, to: choices.target))
    }

    @MainActor func testSplitAccessoryFitsEveryLanguageWithEncryption() throws {
        let layout = ArchiveVolumeLayout(scheme: .numbered(stem: "original.zip", width: 3),
            volumes: [.init(url: URL(fileURLWithPath: "/tmp/original.zip.001"), length: 65536)], openedVolumeIndex: 0)
        for language in try LocalizationAcceptance.renderedLanguages() {
            let bundle = try LocalizationAcceptance.bundle(language)
            let fields = ArchivePasswordFields(format: .zip, minimumLabelWidth: ArchiveSavePanel.minimumLabelWidth(bundle: bundle), bundle: bundle)
            let formats = NSPopUpButton(), methods = NSPopUpButton(), levels = NSPopUpButton(), filters = NSPopUpButton()
            formats.addItem(withTitle: "ZIP"); levels.addItem(withTitle: String(localized: "標準", bundle: bundle))
            methods.addItems(withTitles: CompressionCapability.methods(for: .zip).map { $0.title(bundle: bundle) })
            let solid = NSButton(checkboxWithTitle: String(localized: "ソリッド圧縮", bundle: bundle), target: nil, action: nil)
            // ZIP では 7z の行を出さない。
            solid.isHidden = true; filters.isHidden = true
            func note() -> NSTextField { ArchiveSavePanel.makeNote("", width: fields.width) }
            let controls = ArchiveSaveSplitControls(layout: layout, bundle: bundle)
            let accessory = ArchiveSavePanel.makeAccessoryView(formatPopup: formats, methodPopup: methods, levelPopup: levels,
                fixedLevelNote: note(), compatibilityNote: note(),
                sevenZipSolidCheckbox: solid, sevenZipFilterPopup: filters, sevenZipSolidNote: note(),
                encryptionCheckbox: NSButton(checkboxWithTitle: String(localized: "暗号化", bundle: bundle), target: nil, action: nil),
                passwordFields: fields, encryptionNote: note(),
                splitControls: controls, bundle: bundle)
            ArchiveAccessoryLayout.size(accessory)
            try UISnapshot.render(accessory, name: "save-split-" + language)
            XCTAssertTrue(UISnapshot.overflowViolations(in: accessory).isEmpty, language)
        }
    }

    @MainActor func testFATAndExFATNewSetMetadataStaysInApplicationStore() async throws {
        for format in ["MS-DOS FAT32", "ExFAT"] {
            let disk = try VolumePublishTestDisk(format)
            addTeardownBlock { try disk.detach() }
            let fixture = try DeferredSplitSaveFixture(), session = try XCTUnwrap(fixture.document.session)
            defer { fixture.document.close() }
            let existing = try await ArchiveCreationController.existingArchive(from: session, progress: Progress())
            let output = disk.mount.appendingPathComponent("saved.7z")
            var plan = ArchiveCreationPlan(sources: [], destination: output, format: .sevenZip, existing: existing)
            plan.splitSchedule = .uniform(size: 65536); plan.allowHazardousVolume = true
            let gate = try ArchiveCreationTransaction.run(plan: plan, progress: Progress(), volumeIndex: fixture.index, metadataStore: fixture.metadata)
            XCTAssertEqual(try DeferredSaveFixture.contents(gate), fixture.contents)
            XCTAssertEqual(try fixture.metadata.entry(for: gate)?.publication.layout.schedule, .uniform(size: 65536))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: disk.mount.path).contains { $0.hasPrefix("._") })
            let reopened = try ArchiveSession(url: gate, splitEditing: .immediate, volumeMetadataStore: fixture.metadata)
            XCTAssertEqual(reopened.volumeLayout?.uniformSize, 65536)
            await reopened.close()
        }
    }

    // Former name: M6bReviewTests
    @MainActor func testSplitSaveAsReservesJoinedInputBeforeReadingAnySourceBytes() async throws {
        let fixture = try DeferredSplitSaveFixture(format: .tar)
        defer { fixture.document.close() }
        let existing = try await ArchiveCreationController.existingArchive(from: XCTUnwrap(fixture.document.session), progress: Progress())
        let output = fixture.root.appendingPathComponent("copy.tar")
        var plan = ArchiveCreationPlan(sources: [], destination: output, format: .tar, existing: existing)
        plan.splitSchedule = .uniform(size: UInt64(fixture.size))
        let sourceBytes = fixture.original.reduce(UInt64(0)) { $0 + UInt64($1.count) }
        let available = sourceBytes + UInt64(fixture.size) + VolumePublishFS.margin
        let reads = Mutex(0)
        var hooks = ArchiveSplitSaveHooks()
        hooks.operations.volumeInfo = { directory in
            let info = try VolumePublishFS.volumeInfo(directory)
            return .init(uuid: info.uuid, cacheIdentity: info.cacheIdentity, fileSystem: info.fileSystem,
                         available: available, hazard: nil)
        }
        hooks.didReadInputBytes = { bytes in reads.withLock { $0 += bytes } }
        XCTAssertThrowsError(try ArchiveCreationTransaction.run(plan: plan, progress: Progress(),
            volumeIndex: fixture.index, metadataStore: fixture.metadata, splitHooks: hooks)) { error in
                XCTAssertEqual((error as? ArchiveSplitSaveFailure)?.diagnostic,
                    VolumePublishError.insufficientSpace(required: available + sourceBytes, available: available).message())
            }
        XCTAssertEqual(reads.withLock { $0 }, 0)
        XCTAssertEqual(try fixture.parts(), fixture.original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathExtension("001").path))

        let target = VolumeSetTarget(parent: fixture.root, newSetScheme: .numbered(stem: "small.tar", width: 3),
                                    schedule: .uniform(size: 1024))
        hooks.operations.volumeInfo = { directory in
            let info = try VolumePublishFS.volumeInfo(directory)
            return .init(uuid: info.uuid, cacheIdentity: info.cacheIdentity, fileSystem: "msdos", available: .max, hazard: nil)
        }
        let publication = try VolumeSetPublication.begin(target, estimatedOutputLength: 1000,
            additionalWorkBytes: UInt64(UInt32.max) + 1, index: fixture.index, operations: hooks.operations)
        publication.cancel()
        XCTAssertTrue(try fixture.index.entries().isEmpty)
    }
}
