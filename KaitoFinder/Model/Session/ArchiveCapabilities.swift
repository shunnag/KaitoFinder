import Darwin
import Foundation
import KaitoKit
import GyoshukuKit

nonisolated struct ArchiveCapabilities: Sendable {
    enum Mode: Sendable, Equatable {
        case inPlace
        case rewrite(GyoshukuKit.ArchiveFormat)
        case update(GyoshukuKit.ArchiveFormat)

        var outputFormat: GyoshukuKit.ArchiveFormat {
            switch self {
            case .inPlace: .zip
            case .rewrite(let format), .update(let format): format
            }
        }

        func resolved(with options: WriterOptions) -> Mode {
            guard case .update(let format) = self else { return self }
            let resetsTar = format.isTarFamily && options.carriedTarOwnerIDs == .reset
            return options.additionPlacement == .beginning || resetsTar ? .rewrite(format) : self
        }

        /// 圧縮 tar の更新だけは、actor が所有する reader の複製を updater へ渡す。他の mode は自前で開く。
        var reusesSessionReader: Bool {
            switch self {
            case .update(.tarGzip), .update(.tarBzip2), .update(.tarXZ): true
            default: false
            }
        }
    }

    enum Refusal: Sendable, Equatable {
        case format(String)
        case gatekeeper(UpdateGatekeeper, String)
        case encrypted
        case unrepresentable(String)
        case unavailable(String)
        case temporaryCopy
        case splitArchive
        case unevenSplitArchive
        case nativeSplitArchive
        case mixedVolumes
    }
    let mode: Mode?
    let refusal: Refusal?
    let splitSave: Bool
    let splitIrreversible: Bool
    let compressedTarAssessment: CompressedTarAssessment?
    let lhaRewriteReason: String?
    let sevenZipAssessment: SevenZipAssessment?

    init(mode: Mode, splitSave: Bool = false, splitIrreversible: Bool = false,
         compressedTarAssessment: CompressedTarAssessment? = nil, lhaRewriteReason: String? = nil,
         sevenZipAssessment: SevenZipAssessment? = nil) {
        self.mode = mode
        self.splitSave = splitSave
        self.splitIrreversible = splitIrreversible
        self.compressedTarAssessment = compressedTarAssessment
        self.lhaRewriteReason = lhaRewriteReason
        self.sevenZipAssessment = sevenZipAssessment
        refusal = nil
    }

    init(refusal: Refusal) {
        mode = nil
        self.refusal = refusal
        splitSave = false
        splitIrreversible = false
        compressedTarAssessment = nil
        lhaRewriteReason = nil
        sevenZipAssessment = nil
    }

    var canEdit: Bool { refusal == nil }
    /// canEdit が偽のときに編集入口が投げる拒否。理由の文言は readOnlyReason だけが持つ。
    var editRefusal: ExtractionFailure {
        .refused(readOnlyReason ?? String(localized: "このアーカイブは変更できません。"))
    }
    func editNotice(options: WriterOptions, onSave: Bool) -> String? {
        switch mode?.resolved(with: options) {
        case .rewrite where mode != .update(.tar):
            break
        case .update(let format) where [.tarGzip, .tarBzip2, .tarXZ].contains(format):
            if let assessment = compressedTarAssessment {
                guard assessment.nextEditReencodesEverything else { return nil }
                return onSave ? String(localized: "最初の保存でアーカイブ全体を再圧縮します")
                    : String(localized: "最初の編集でアーカイブ全体を再圧縮します")
            }
        case .update(.lha) where lhaRewriteReason != nil:
            break
        case .update(.sevenZip):
            if let assessment = sevenZipAssessment, assessment.updatable {
                return assessment.hasSolidFolders
                    ? String(localized: "ソリッドブロック内の項目を削除すると、そのブロックを再圧縮します") : nil
            }
        default: return nil
        }
        return onSave ? String(localized: "保存するとアーカイブ全体を再圧縮します")
            : String(localized: "編集するとアーカイブ全体を再圧縮します")
    }
    var readOnlyReason: String? { readOnlyReason(bundle: .main) }

    func readOnlyReason(bundle: Bundle) -> String? {
        switch refusal {
        case nil: nil
        case .format(let name): String(localized: "\(name)アーカイブは変更できません。", bundle: bundle)
        case .gatekeeper(.sfxPrefix, let reason): String(localized: "SFX付きZIPは安全に変更できません。\(reason)", bundle: bundle)
        case .gatekeeper(.trailingData, let reason): String(localized: "このZIPは終端の後ろに追加データがあり、安全に変更できません。\(reason)", bundle: bundle)
        case .gatekeeper(.centralDirectoryOffset, let reason):
            String(localized: "このZIPは中央ディレクトリの位置が不正です。4 GiB超の項目をZIP64なしで格納した場合など、安全に変更できません。\(reason)", bundle: bundle)
        // GyoshukuKit の曖昧な終端の門番。理由は他の門番と同じく GyoshukuKit の文言を添える。
        case .gatekeeper(.ambiguousEndRecord, let reason): String(localized: "このアーカイブは変更できません。\(reason)", bundle: bundle)
        case .encrypted: String(localized: "暗号化されたアーカイブを変更するにはパスワードが必要です。", bundle: bundle)
        case .temporaryCopy: String(localized: "一時的なコピーのため変更できません。", bundle: bundle)
        case .splitArchive: String(localized: "分割アーカイブは、設定で「保存時にまとめて書き込む」を選ぶと編集できます。", bundle: bundle)
        case .unevenSplitArchive: String(localized: "巻サイズが揃っていない分割アーカイブは、設定で「保存時にまとめて書き込む」を選ぶと編集できます。", bundle: bundle)
        case .nativeSplitArchive: String(localized: "ZIP本来の分割アーカイブは変更できません。", bundle: bundle)
        case .mixedVolumes: String(localized: "分割アーカイブの巻が混在しています。", bundle: bundle)
        case .unrepresentable(let reason): String(localized: "このアーカイブには、書き直せない項目があります。\(reason)", bundle: bundle)
        case .unavailable(let reason): String(localized: "このアーカイブは変更できません。\(reason)", bundle: bundle)
        }
    }

    /// 既に開いた reader から編集可否を導き、書庫を開き直さない。
    /// ZIP は GyoshukuKit の `ArchiveUpdater.probe`（終端の門番、reader を作らない）で entry 数を照合する。
    /// tar / 7z / LHA は reader 版 probe で、MacBinary envelope も検査する。
    /// 中央ディレクトリと local header の照合は公開時（`ArchiveUpdater.open`）に行うため、終端の門番を通っても
    /// その照合に失敗する ZIP は、最初の編集で拒否される。reader はスレッドセーフではないので、
    /// 呼出側（ArchiveSession の actor 内）が所有したまま呼ぶ。
    static func inspect(reader: ArchiveReader, url: URL, password: String? = nil,
                        format: KaitoKit.ArchiveFormat? = nil, splitLayout: ArchiveVolumeLayout? = nil,
                        allowsSplitSave: Bool = false, allowsImmediateSplitSave: Bool = false, mixedVolumes: Bool = false) -> Self {
        if ArchiveTemporaryCopy.contains(url) { return Self(refusal: .temporaryCopy) }
        if mixedVolumes { return Self(refusal: .mixedVolumes) }
        if let layout = splitLayout ?? reader.volumeSet.map({ ArchiveVolumeLayout(volumeSet: $0) }) {
            if case .zipSpanned = layout.scheme { return Self(refusal: .nativeSplitArchive) }
            if allowsSplitSave { return inspectSplit(reader: reader, layout: layout, password: password) }
            if allowsImmediateSplitSave {
                let inspected = inspectSplit(reader: reader, layout: layout, password: password)
                guard let mode = inspected.mode else { return inspected }
                guard layout.immediateSchedule != nil else { return Self(refusal: .unevenSplitArchive) }
                return Self(mode: mode, splitSave: true, splitIrreversible: true)
            }
            return Self(refusal: .splitArchive)
        }
        return inspect(url: url, format: format ?? reader.format, password: password) { reader }
    }

    /// 分割セットを検出した後にだけ呼ぶ。通常の .zip も ZIP の終巻として解釈できてしまう。
    static func splitRefusal(for url: URL, scheme: ArchiveVolumeSet.Scheme? = nil) -> Refusal {
        if case .zipSpanned? = scheme ?? ArchiveVolumeSet.parse(fileName: url.lastPathComponent)?.scheme {
            return .nativeSplitArchive
        }
        return .splitArchive
    }

    private static func inspectSplit(reader: ArchiveReader, layout: ArchiveVolumeLayout, password: String?) -> Self {
        guard case .numbered = layout.scheme else { return Self(refusal: .nativeSplitArchive) }
        do {
            let mode: Mode
            switch reader.format {
            case .zip: mode = .inPlace // 連結した ZIP の終端の門番は、作業コピーを作る ArchiveSplitWorkProducer が照合する。
            case .sevenZip: mode = .rewrite(.sevenZip)
            case .lha: mode = .rewrite(.lha)
            case .tar:
                let outer = try FormatDetector.detect(url: layout.gateURL)
                switch outer {
                case .tar: mode = .rewrite(.tar)
                case .gzip: mode = .rewrite(.tarGzip)
                case .bzip2: mode = .rewrite(.tarBzip2)
                case .xz: mode = .rewrite(.tarXZ)
                case .zstd: mode = .rewrite(.tarZstd)
                case .brotli: mode = .rewrite(.tarBrotli)
                case .lzfse: mode = .rewrite(.tarLZFSE)
                case .lzip: mode = .rewrite(.tarLzip)
                case .lzma: mode = .rewrite(.tarLZMA)
                case .lz4: mode = .rewrite(.tarLZ4)
                case .compress: mode = .rewrite(.tarCompress)
                default: return compressedTarRefusal(outer: outer)
                }
            default: return Self(refusal: .format(reader.format.displayName))
            }
            if reader.entries.contains(where: \.isEncrypted), password == nil { return Self(refusal: .encrypted) }
            let parent = try VolumePublishDirectory(VolumePublishFS.canonicalParent(of: layout.gateURL))
            let expected = try ArchiveSetIdentity.capture(layout: layout)
            do {
                try VolumeSetPublication.checkOldPermissions(.init(parent: parent.url, layout: layout, expected: expected,
                    schedule: .single), parent: parent)
            } catch {
                return Self(refusal: .unavailable(String(localized: "アーカイブまたは親フォルダへの書き込み権限がありません。")))
            }
            try ArchiveRewriter.probe(reader: reader, format: mode.outputFormat)
            return Self(mode: mode, splitSave: true)
        } catch { return Self(refusal: refusal(for: error)) }
    }

    // 拒否の優先順: 一時コピー → 分割 → 形式（tar は外側の圧縮）→ [ZIP: 暗号化 → 終端の門番] →
    // 書き込み権限 → [書き直し形式: 表現可能性 → 暗号化]。reader は必要になった時点で一度だけ得る。
    private static func inspect(url: URL, format: KaitoKit.ArchiveFormat, password: String?,
                                reader open: () throws -> ArchiveReader) -> Self {
        if ArchiveTemporaryCopy.contains(url) { return Self(refusal: .temporaryCopy) }
        if ArchiveSplitVolume.isSplitVolumeMember(url) { return Self(refusal: splitRefusal(for: url)) }
        do {
            let mode: Mode
            switch format {
            case .zip:
                let reader = try open()
                if let set = reader.volumeSet { return Self(refusal: splitRefusal(for: url, scheme: set.scheme)) }
                if reader.entries.contains(where: \.isEncrypted), password == nil { return Self(refusal: .encrypted) }
                // updater の open と同じ門番で照合する。原本が通常ファイルであることも同じ経路で確かめる。
                let probe = try ArchiveUpdater.probe(url: url)
                guard probe.entryCount == UInt64(reader.entries.count) else {
                    throw UpdaterError.invalidArchive("KaitoKit の entry 数と EOCD が一致しません")
                }
                mode = .inPlace
            case .tar:
                // ArchiveReader は圧縮 tar の内側を報告する。外側の判定もエンジンに任せ、
                // skippable frame や tar のファイル名を短い圧縮署名と取り違えない。
                let outer = try FormatDetector.detect(url: url)
                switch outer {
                case .tar:
                    // TarUpdater と同じ門番: 分割巻の名前を持つ tar は、一巻だけでも書き直す。
                    mode = ArchiveVolumeSet.parse(fileName: url.lastPathComponent) == nil ? .update(.tar) : .rewrite(.tar)
                case .gzip: mode = .update(.tarGzip)
                case .bzip2: mode = .update(.tarBzip2)
                case .xz: mode = .update(.tarXZ)
                case .compress: mode = .rewrite(.tarCompress)
                case .zstd: mode = .rewrite(.tarZstd)
                case .lz4: mode = .rewrite(.tarLZ4)
                case .lzma: mode = .rewrite(.tarLZMA)
                case .lzip: mode = .rewrite(.tarLzip)
                case .brotli: mode = .rewrite(.tarBrotli)
                case .lzfse: mode = .rewrite(.tarLZFSE)
                default: return compressedTarRefusal(outer: outer)
                }
            case .sevenZip: mode = .update(.sevenZip)
            case .lha: mode = .update(.lha)
            // Apple Archive は読み取りと新規作成だけに対応する。書き直すと FLG・CTM・XAT・HLC などを保てない。
            default: return Self(refusal: .format(format.displayName))
            }
            guard FileManager.default.isWritableFile(atPath: url.path),
                  FileManager.default.isWritableFile(atPath: url.deletingLastPathComponent().path) else {
                return Self(refusal: .unavailable(String(localized: "アーカイブまたは親フォルダへの書き込み権限がありません。")))
            }
            if mode != .inPlace {
                // rewriter の open と同じく、原本が通常ファイル（symlink でない）であることを確かめてから
                // 全 entry の表現可能性を検査する。ファイルもディレクトリも作らず、書庫も開き直さない。
                var info = stat()
                guard lstat(url.path, &info) == 0, info.isRegularFile else {
                    throw RewriterError.invalidArchive("通常ファイルではありません")
                }
                let reader = try open()
                if let set = reader.volumeSet { return Self(refusal: splitRefusal(for: url, scheme: set.scheme)) }
                try ArchiveRewriter.probe(reader: reader, format: mode.outputFormat)
                if reader.entries.contains(where: \.isEncrypted), password == nil { return Self(refusal: .encrypted) }
                if case .update(let format) = mode, [.tarGzip, .tarBzip2, .tarXZ].contains(format) {
                    return Self(mode: mode, compressedTarAssessment: CompressedTarUpdater.assess(reader: reader))
                }
                if mode == .update(.lha) {
                    return Self(mode: mode, lhaRewriteReason: LHAUpdater.rewriteReason(reader: reader))
                }
                if mode == .update(.sevenZip) {
                    return Self(mode: mode, sevenZipAssessment: SevenZipUpdater.assess(reader: reader))
                }
            }
            return Self(mode: mode)
        } catch { return Self(refusal: refusal(for: error)) }
    }

    /// 外側の圧縮を書き込めない圧縮 tar は、内側の tar ではなく外側を含む形式名で断る（単一ファイルと分割セットで同じ名前）。
    private static func compressedTarRefusal(outer: KaitoKit.ArchiveFormat) -> Self {
        Self(refusal: .format(outer == .snappy ? "tar.sz" : outer.displayName))
    }

    private static func refusal(for error: any Error) -> Refusal {
        switch error {
        case UpdaterError.editingRefused(let gatekeeper, let reason): .gatekeeper(gatekeeper, reason)
        case RewriterError.password: .encrypted
        // rewriter の open は KaitoError を RewriterError.password に写す。url 版も同じ拒否にする。
        case KaitoError.passwordRequired, KaitoError.wrongPassword: .encrypted
        case RewriterError.unrepresentable(let entry, let reason): .unrepresentable("\(entry): \(reason)")
        default: .unavailable(ArchiveErrorText.describe(error))
        }
    }

    /// 再圧縮を伴う編集の通知文。`String(localized:)` の key を Release でも参照するため常時 compile する（呼び手は test だけ）。
    var rewriteNotice: String? {
        guard case .rewrite = mode else { return nil }
        return String(localized: "編集するとアーカイブ全体を再圧縮します")
    }

}

#if DEBUG
/// 試験用の書庫検査。
nonisolated extension ArchiveCapabilities {
    /// テストだけが使う入口。製品コードは actor が所有する reader を渡す `inspect(reader:url:…)` を使う。
    /// 形式の判定と書き込み権限を先に確かめてから一度だけ開く（書き込めない形式・権限のない場所・
    /// 圧縮 tar の外側の判定に、書庫の解析や一時展開を要しない）。
    static func inspect(url: URL, format: KaitoKit.ArchiveFormat, password: String? = nil) -> Self {
        inspect(url: url, format: format, password: password) {
            try ArchiveReader.openForFinder(url: url, options: .kaitoFinder(password: password))
        }
    }
}
#endif
