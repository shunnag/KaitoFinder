import Foundation

/// 編集テストの書庫。既定の内容だけを持ち、作業ディレクトリと Python での作成は `ScenarioFixture` に任せる。
nonisolated final class EditTestFixture {
    private let fixture: ScenarioFixture
    var directory: ArchiveTestDirectory { fixture.directory }
    var root: URL { fixture.root }
    var archive: URL { fixture.archive }

    init(filename: String = "archive.zip", script: String = #"""
    with zipfile.ZipFile(p, 'w', compression=zipfile.ZIP_DEFLATED) as z:
        for name, data in [('keep.txt', b'keep\x00bytes'), ('remove.txt', b'remove me'),
                           ('folder/', b''), ('folder/a.txt', b'alpha'), ('folder/deep/', b''),
                           ('folder/deep/b.bin', bytes(range(256))*4), ('virtual/a.txt', b'virtual a'),
                           ('virtual/deeper/b.txt', b'virtual b'), ('folderish/keep.txt', b'outside')]:
            z.writestr(name, data)
    """#) throws {
        fixture = try ScenarioFixture(filename: filename, script: script)
    }

    struct Record {
        let nameBytes: [UInt8]
        let local: Data
        let payload: Data
        let contents: Data
    }
}
