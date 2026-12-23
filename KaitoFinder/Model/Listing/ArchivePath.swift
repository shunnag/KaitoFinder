import Foundation

/// / の直後に結合文字があっても、ファイルシステムと同じ位置でパスを分ける。
nonisolated enum ArchivePath {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    static func components(_ path: String, omittingEmptySubsequences: Bool = true) -> [String] {
        path.utf8.split(separator: 47, omittingEmptySubsequences: omittingEmptySubsequences)
            .map { String(decoding: $0, as: UTF8.self) }
    }

    /// ASCII のみの文字列は CFString / NSString への橋渡しを避けてそのまま返す。
    static func precomposed(_ text: String) -> String {
        text.utf8.allSatisfy { $0 < 0x80 } ? text : text.precomposedStringWithCanonicalMapping
    }

    /// 親フォルダのパス。最上位の項目では空文字列を返す。
    static func parent(of path: String) -> String { components(path).dropLast().joined(separator: "/") }

    /// `parent` の中の `name` のパスを NFC で返す。空の `parent` は最上位を表す。
    static func joined(_ parent: String, _ name: String) -> String {
        precomposed(parent.isEmpty ? name : parent + "/" + name)
    }

    /// 最上位から親フォルダまでのパス。`path` 自身は含めない。
    static func ancestorPaths(of path: String) -> [String] {
        let parents = components(path).dropLast()
        return (1..<(parents.count + 1)).map { parents.prefix($0).joined(separator: "/") }
    }

    /// ASCII のみの経路では Foundation の Locale / CFString 変換を避け、非 ASCII だけ正規の case-folding と NFC を行う。
    static func posixFoldedPrecomposed(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            guard text.utf8.contains(where: { $0 >= 65 && $0 <= 90 }) else { return text }
            return String(decoding: text.utf8.map { ($0 >= 65 && $0 <= 90) ? ($0 + 32) : $0 }, as: UTF8.self)
        }
        return text.folding(options: .caseInsensitive, locale: posixLocale).precomposedStringWithCanonicalMapping
    }

    static func isDescendant(_ path: String, of parent: String) -> Bool {
        let normalizedPath = precomposed(path)
        let normalizedParent = precomposed(parent)
        guard normalizedPath.utf8.count > normalizedParent.utf8.count else { return false }
        var index = normalizedPath.utf8.startIndex
        for byte in normalizedParent.utf8 {
            if normalizedPath.utf8[index] != byte { return false }
            normalizedPath.utf8.formIndex(after: &index)
        }
        return normalizedPath.utf8[index] == 47
    }

    static func replacingPrefix(of path: String, from source: String, to destination: String) -> String? {
        let path = precomposed(path)
        let source = precomposed(source)
        if path == source { return destination }
        guard path.utf8.count > source.utf8.count else { return nil }
        var index = path.utf8.startIndex
        for byte in source.utf8 {
            if path.utf8[index] != byte { return nil }
            path.utf8.formIndex(after: &index)
        }
        guard path.utf8[index] == 47 else { return nil }
        return destination + String(decoding: path.utf8[index...], as: UTF8.self)
    }
}
