# KaitoFinder 設計書(2026-09-10 初版)

## 1. 要件

KaitoFinder は「書庫を一覧できる圧縮ソフト」ではなく、**名前空間が書庫の中身で
あるファイルマネージャ**として作る。Finder と同じ外観・操作感が第一の要件であり、
他のすべてはそれに従属する。

既定は操作ごとに「すぐに書き込む」。一般設定で明示的に選ぶ「保存時にまとめて書き込む」は、
Finder の即時操作からの opt-in の例外とする。`ArchiveSaveBehavior` を文書の生成時に一度だけ読み、
開いている文書では切り替えない。「次に開くアーカイブから有効になります。」と設定画面に示す。
単一ファイルに加え、M5 では番号付きバイト分割セットも保存時モードで編集できる。
即時モードの分割編集は M6、ZIP 本来の分割出力は M7 とする。

- Finder と同じ見た目・操作感で、書庫内のフォルダ / ファイル構成を表示する。
- 書庫内の項目を Finder や他アプリへ **drag & drop** と **copy & paste** で取り出す。
- 他アプリから書庫へ **drag & drop** と **copy & paste** で追加する。
- 対象は Apple Silicon のみ、deployment target は macOS 26.0(ホストは macOS 27)。
- 可能な限り macOS らしい技術で作る。
- 読み取りエンジンは KaitoKit(解凍Kit)。改造してよいが他の KaitoKit
  利用ソフト(cooViewer)へ影響を出さない。
- 書き込みは GyoshukuKit(凝縮Kit)として独立した framework にする。
- 配布は cooViewer と同じ non-sandbox + hardened runtime + Developer ID +
  notarization。App Store は目標にしない。
- 書き込み対応は **ZIP → tar → 7z → LHA/LZH** の順に進め、拡張しやすい形にする。

> **Requirements.** KaitoFinder is not "a compressor with a file list" — it is a
> file manager whose namespace happens to be the inside of an archive. Looking and
> behaving like Finder is the first requirement, and everything else is
> subordinate to it: a Finder-shaped browser over an
> archive, moving items out by drag & drop and copy & paste and taking items in
> the same two ways. Apple Silicon only, deployment target macOS 26.0, built on
> native macOS technology, engine is KaitoKit (extendable, but without affecting
> cooViewer), shipped unsandboxed and notarized like cooViewer, with write
> support arriving in the order ZIP, tar, 7z, LHA/LZH.

## 2. 全体構成

三層に分ける。**それぞれ独立したリポジトリ**にする。

| 層 | リポジトリ | 役割 |
|---|---|---|
| `KaitoKit`(解凍Kit) | shunnag/KaitoKit(既存) | 読み取り。**原則として触らない** |
| `GyoshukuKit`(凝縮Kit) | shunnag/GyoshukuKit(新規) | 書き込み。純 Swift |
| `KaitoFinder` | shunnag/KaitoFinder(本 repo) | アプリ本体。AppKit |

解凍(KaitoKit)と凝縮(GyoshukuKit)を対にする。書き込みを KaitoKit の
中の target にせず**別リポジトリとして独立**させることで、「他の KaitoKit
利用ソフトへの影響ゼロ」が文言ではなく構造として成立する。cooViewer が埋め込む
`KaitoKitDynamic` には writer の byte が一切入らない。

GyoshukuKit は KaitoKit と同じ性格で作る。純 Swift、外部依存なし、OS 同梱の
zlib・libbz2・Apple Compression だけをサポートされた形で使う。macOS 26 以上、
Swift 6、MIT。単体で「書庫を作る・書き換える」ライブラリとして成立させ、
KaitoFinder 専用の作りにしない。

### 2.1 GyoshukuKit は KaitoKit に依存するか

**依存させる。** 書庫の更新(削除・改名・追加)は、生き残る entry を
再圧縮せずに運ぶために既存書庫を読む必要があり、そのための堅い parser を
KaitoKit が既に持っている。二つ目の ZIP parser を書くのは危険で無駄。

依存の向きは `GyoshukuKit → KaitoKit` の一方向だけ。KaitoKit は
GyoshukuKit を知らない。SwiftPM の package 依存として
`.package(path: "../KaitoKit")` を持ち、release では tag 参照へ切り替える。

### 2.2 checkout の配置と参照

関係する checkout は `~/Github/` へ揃えてある(2026-09-10 に移動)。

```
~/Github/KaitoKit     解凍。読み取り
~/Github/GyoshukuKit  凝縮。書き込み
~/Github/cooViewer    KaitoKit.framework を埋め込む別アプリ
~/Github/KaitoFinder  本 repo
```

すべて兄弟なので、`.xcodeproj` からは `../KaitoKit` と `../GyoshukuKit` で
解決する。この二つを **SwiftPM の local package として参照**し、静的に link
する。GyoshukuKit の `.package(path: "../KaitoKit")` と cooViewer の
`Scripts/build-kaitokit-framework.sh` の `$REPOSITORY_DIR/../KaitoKit` も
同じ並びで成立する。

cooViewer は `Scripts/build-framework.sh` が作る universal framework を
`Frameworks/` へ ditto して embed する。**KaitoFinder はこれを踏襲しない。**
その script が組み立てる `KaitoKitDynamic` に writer は(意図どおり)入らず、
かといって二つ目の dynamic product を足す素直な解決策は壊れるからだ ——
SwiftPM の `.dynamic` product は依存 target を **dylib の中へ静的に畳み込む**ため、
`GyoshukuKit.framework` が `KaitoKit` の二つ目の複製を抱え、
`KaitoKit.framework` と link / load 時に衝突する。

cooViewer 側の framework 経路は、その script のコメントどおり「書庫エンジンを
差し替えて検証する」ために存在する。KaitoFinder にその要件は無いので、
複雑さを引き継ぐ理由も無い。**cooViewer の構成は一切変えない。**

> **Layering.** Three layers in three separate repositories: the untouched
> read-only `KaitoKit` (解凍Kit, "extraction kit"), the new `GyoshukuKit`
> (凝縮Kit, "compression kit") for writing, and the KaitoFinder app. Keeping the
> writer in its own repository rather than as a target inside KaitoKit makes
> "zero impact on other KaitoKit users" structural rather than merely asserted —
> not one byte of writer code enters the `KaitoKitDynamic` product cooViewer
> embeds. GyoshukuKit is built with KaitoKit's own character: pure Swift, no
> external dependencies, only OS-bundled zlib, libbz2 and Apple Compression
> through supported APIs, macOS 26+, Swift 6, MIT — and it stands on its own as
> an archive-writing library rather than being shaped around KaitoFinder.
>
> GyoshukuKit does depend on KaitoKit, in one direction only: updating an archive
> means reading the existing one to carry surviving entries across without
> recompressing them, and KaitoKit already has the hardened parser for that. A
> second ZIP parser would be both dangerous and wasteful. KaitoKit never learns
> about GyoshukuKit.
>
> On checkout layout: every related repository sits side by side under
> `~/Github/` (consolidated 2026-09-10), so `../KaitoKit` and `../GyoshukuKit`
> resolve from the `.xcodeproj`, which references both as local SwiftPM packages,
> linked statically. The same sibling arrangement is what makes GyoshukuKit's
> `.package(path: "../KaitoKit")` and cooViewer's framework build script work. KaitoFinder deliberately does not copy cooViewer's embedded
> universal-framework route: that framework carries no writer, and adding a second
> dynamic product would fold a duplicate copy of `KaitoKit` into it and collide at
> link time. cooViewer's own configuration is left completely untouched.

### 2.3 ソースの配置(2026-09-28)

`KaitoFinder/` の下は責務ごとの directory に分け、file 名は中の主な型の名前に合わせる。
`.xcodeproj` は synchronized group なので、file の移動に project の編集は要らない。
一つの directory は一文の規則で言い切れる範囲に収める。

| directory | 規則 |
|---|---|
| `App/` | アプリ委譲と Sparkle。メニューバーの組み立て（`MainMenuBuilder`）とサービスの入口、起動のしかたの判定（`AppEnvironment`） |
| `Documents/` | `NSDocument` としての文書。開く前処理、undo manager、文書の後始末、アプリの `NSError` domain |
| `Model/` | 層をまたぐ小さな道具。error の文言、進捗の取消し検査、背景での解放、`ExtractionFailure` |
| `Model/Session/` | 「何が開いていて、まだ同じ byte か」。reader を抱える actor、capabilities、同一性、巻の配置、パスワード |
| `Model/Editing/` | 「何が変わり、表現できるか」。保存時モードの変更集合、予約の検証、名前の索引と規則、undo の複製、移動計画の一つの定義（`ArchiveMovePlanning`。即時 mode と保存前 mode が共有） |
| `Model/Listing/` | 「利用者に何が見え、何が読めるか」。entry の木、名前の一致、読取可否、path の分割、形式名 |
| `Model/Preferences/` | 設定の store と機器の値。読み取りと展開に使う資源の方針（`ArchiveExecutionPolicy`）、形式と方式ごとに選べるレベルと `WriterOptions` への対応の表（`CompressionCapability`） |
| `Diagnostics/` | 計測と試験の観測点。区間の時間、予約の event、DEBUG の計数。本番の判断には使わない |
| `Editing/` | 既存書庫の変更。追加・削除・改名・新規フォルダの計画、取り込みの衝突、公開境界、保存の再生、出力の照合と進捗。updater の四経路（圧縮 tar・tar・LHA・7z）は一つの骨格 `runUpdaterRoute` に形式ごとの open・commit・失敗の読み替えだけを渡す。進捗の ledger は必須で、擬似 progress の経路は無い。一括追加の通知は `ArchiveAdditionBatch` を新規作成と共有する |
| `Creation/` | 新しい書庫の作成 |
| `Extraction/` | 取り出し。展開の条件（`ExtractionRequest`）、展開先の生成、file promise と drag の行の順番（`ArchivePromiseSchedule`）、プレビュー用の実体化（`EntryMaterializer`）、一括展開、並列展開、一時領域、隔離属性 |
| `SplitVolumes/` | 分割書庫の公開部品。staging と journal、臨界区間、回復、巻の計画と分割、公開の結果（`PublishedVolumeSet`）、分割保存の pipeline と失敗 |
| `Persistence/` | Application Support に残す台帳と vault。未完了の作業、回復索引、staging の台帳、巻の metadata、パスワード。台帳の排他と JSON の読み書きは `LockedJSONFile` |
| `UI/` | AppKit。ウインドウとシート、outline、toolbar、履歴、書式、プレビュー（Quick Look の panel 制御と polling は `ArchiveQuickLookCoordinator`）、ようこそ画面。`ArchiveWindowController` は選択と表示の状態を持ち、操作の始め方と終わり方（`ArchiveWindowOperation`、§5）、一覧の絞り込みの要求と適用（`ArchiveListFilterCoordinator`）、部品の配置（`ArchiveWindowLayout`）は別の型に任せる |

依存の向きは `UI/`・`Documents/` → `Editing/`・`Extraction/`・`Creation/`・`SplitVolumes/` → `Model/`・`Persistence/` を基本とし、
`Model/` は AppKit と QuickLookUI を import しない。`Persistence/` は `SplitVolumes/` の fd ベースの
directory 操作(`VolumePublishDirectory` / `VolumePublishFS`)を借りる。

分割書庫の型は接頭辞で層を示す。`VolumePublish*` は engine の内部(staging・journal・transaction・recovery)、
`Volume*` は呼出側に見える値型、`ArchiveVolume*` は文書から見た巻 set の model と metadata、
`ArchiveSplit*` は文書向けの保存 pipeline と結果。二つの台帳は役割が違う:
`PendingWorkRegistry` は Foundation の path で作業領域の名前だけを記録し、`RecoverableWorkIndex` は
fd と巻の UUID で unmount 中の巻の手がかりを残す。台帳の排他と JSON の読み書きは二つの helper に集める:
path 系（`PendingWorkRegistry`・`StagingRegistry`）は `Persistence/LockedJSONFile`（`ExtractionFailure`、壊れた台帳の扱いは policy で指定）、
fd 系（`RecoverableWorkIndex`・`ArchiveVolumeMetadataStore`）は `VolumePublishFS.withSupportLock`（`VolumePublishError`）。二つの系は error 型が違うので分けたまま。

試験だけが使う継ぎ目は `…ForTesting` と `#if DEBUG` で本番の型に置く。一つの型に hook が多いときは
`+Testing.swift` の extension に集める(例: `Editing/ArchiveImportTransaction+Testing.swift`)。
試験だけが呼ぶ薄い wrapper（`ArchiveSession.remove` / `rename` / `entries()`、`ArchiveCapabilities.inspect(url:…)`）は、
可視性を広げずに済むよう、その型の file の末尾に `#if DEBUG` の extension として置く。
7z の header が暗号化されているかは、開いた reader の `sevenZipHeaderIsEncrypted()` から読む。編集用の header の形を持たない
分割セットと連結した書庫だけは、パスワードなしで開き直して調べる。`ArchiveSession.willProbeEncryptedHeadersForTesting` は、
この開き直しに error を差し込む。調べられなかったときは、開くときは open の失敗、公開後の再読込では公開前に決めた出力方針の維持として扱う。

`KaitoFinderTests/` も同じ考えで分ける。機能ごとの `App`・`Extraction`・`Editing`・`Updaters`・`DeferredSave`・`Split`・
`Password`・`UI` に test class を置き、file 名と class 名を一致させる。環境変数で有効にする計測と書き出しの harness は
`Probes/`、複数の test が使う fixture・oracle・gate・待機・外部ツールの path(`ExternalTool`)・環境変数の一覧
(`TestEnvironment`)は `Support/` に置く。一覧にない計測用の変数もあり、[UI の回帰テスト](ui-integration-testing.md#テストで確かめる範囲)に挙げる。
待機は `Support/Waiting.swift` の `waitUntil`（起きることを待つ）・`assertStays`（起きないことを待ちの間ずっと確かめる）・
`waitUntilStable`（値が動かなくなるまで待つ）を、固定時間の sleep や手書きのループの代わりに使う。
Tools/verify_*.py はクラス名とテスト名で選ぶ。

## 3. KaitoKit への変更(追加のみ、3 点)

既存の振る舞いを変えないことを条件に、次の 3 点だけを入れる。いずれも
source-compatible で、cooViewer の再ビルドを要求しない。

### (i) `reopen()` に `sending` を付ける

```swift
public func reopen() throws -> sending ArchiveReader
```

Swift 6.4 で実測した結果、これが無いと actor で包んだ session から並列 worker へ
reopen した reader を渡せない。戻り値へ `sending` を足すのは呼び出し側の義務を
**緩める**方向なので source-compatible。

### (ii) 親ディレクトリ open の leaf fallback

`FileByteSource.openDescriptorAnchoredToParent` は書庫の**親ディレクトリ**を
`O_DIRECTORY` で開く。権限の無いディレクトリに置かれた書庫が開けない。
EPERM / EACCES のときだけ leaf を直接 open し、directory anchor を nil にする
fallback を足す。`RARVolumeLocator` は anonymous origin を既に
`unsupportedMethod` で扱うので、multi-volume だけが穏当に縮退する。
non-sandbox でも実利があり、将来 sandbox を検討する際の前提条件でもある。

公開初期化子 `FileByteSource(url:)` も同じ private 関数を通るため、
**`openDescriptorAnchoredToParent` の中**へ入れる。片方の経路にだけ入れない。

### (iii) 生 payload 範囲の公開(ZIP 更新のため)

削除・改名は書庫の作り直しになるが、生き残る entry を**再圧縮せずに**運びたい。
`ZipReader` は `localHeaderOffset` / `dataOffset` / `compressedSize` / `method` /
`flags` を private に持っているので、これを読み出す追加 API を用意する。

形式に依存しない形にする。ZIP の `method` や `flags` を struct の field に
持たせると tar / LHA で意味を失うので、形式固有の値は `formatSpecific` と同じ
文字列辞書へ逃がす。

```swift
public struct RawEntryRecord: Sendable {
    /// そのまま運ぶべき範囲。ZIP なら [LFH][name][extra][payload] に
    /// bit 3 が立っていれば data descriptor まで含む。
    public let recordRange: Range<UInt64>
    /// 検証用。圧縮データ本体だけの範囲。
    public let payloadRange: Range<UInt64>
    /// 形式固有の値(ZIP なら method、flags など)。
    public let formatSpecific: [String: String]
}
public func rawRecord(of entry: ArchiveEntry) throws -> RawEntryRecord?
```

**終端の算出は KaitoKit にやらせる**のが要点。ZIP の data descriptor は
signature の有無と ZIP64 かどうかで 0 / 12 / 16 / 20 / 24 byte と変わり、
`ZipReader` が今持っている `dataEnd` は payload までしか見ていない。
呼ぶ側にこの算術をやらせると、writer と reader で解釈がずれる。

**local record 全体をバイト列としてそのまま運ぶ**ことが重要で、local と
central の extra field 長は正当に異なる(ditto は 16 / 12、Info-ZIP の 0x5455 は
9 / 5)。central から local header を再構成してはならない。

対応しない形式では `nil` を返す。ZIP・tar・LHA が対象で、7z の solid folder は
`nil`。これは reader の**追加**であり、既存の解析経路と出力は変わらない。

updater 側には併せて**三つの門番**を置く。**SFX 付き ZIP は編集しない**
(prefix があると central directory の offset 基準がずれる)。**EOCD の後ろに
trailing data がある ZIP も編集しない**。そして **EOCD.cdOffset が
`PK\x01\x02` を指さない ZIP も編集しない** —— これは実測で見つけた実在の罠で、
`ditto`(Finder の「圧縮」)は 4 GiB 超の entry を ZIP64 なしで書き、
uncompressed size / compressed size / EOCD の CD offset を mod 2^32 で切る。
その状態で descriptor を算術で探すと deflate stream の途中を指し、編集が
静かに壊す。詳細は `Documentation/verification/2026-09-10-ditto-zip64.md`。
いずれも読み取りは従来どおり行い、read-only の理由を UI で言う。

> **KaitoKit changes — additive only, three of them.** (i) `reopen()` gains a
> `sending` return type; measured on Swift 6.4, without it an actor-wrapped
> session cannot hand a reopened reader to a parallel worker at all, and
> relaxing a return type is source-compatible. (ii) A leaf-open fallback inside
> `openDescriptorAnchoredToParent` for when the parent `O_DIRECTORY` open fails
> with EPERM/EACCES, leaving the directory anchor nil so multi-volume degrades
> gracefully — placed in the private function so the public `FileByteSource(url:)`
> inherits it too. (iii) A new `rawPayload(of:)` accessor exposing the byte range
> of an entry's stored payload, so that rebuilding an archive can move surviving
> entries without recompressing them; it returns nil for formats where that is
> meaningless. The whole local record must be copied verbatim, because local and
> central extra fields legitimately differ in length.

## 4. 書庫モデル

### 4.1 仮想フォルダ

実測(2026-09-10):`tar --no-recursion` と `zip -D` の書庫には **directory entry が
一つも無い**。KaitoKit はそのまま file だけを返す。

```
$ kaito list nodirs.zip
0  5  file  stored  plain  sub/deep/c.txt
1  6  file  stored  plain  sub/b.txt
2  6  file  stored  plain  a.txt
```

Finder の見た目を名乗る以上、木は必ず作る。`pathComponents` から中間ディレクトリを
**合成**し、`isVirtual` を立てる。合成しただけのフォルダは書庫に実体を持たないので、
属性とタイムスタンプの変更は許さない。`isVirtual` が編集動詞を塞ぐ。

tar は `./a.txt` のように `./` を付ける。表示名は `./` を落として正規化し、
展開に使う raw name は保持する。

### 4.2 entry の同一性

`ArchiveEntry.index` は書庫内の位置であり、**書き込みのたびに振り直される**。
drag の promise は drag が終わってから発火するので、index を握った payload は
その間に書き換えが起きると別の entry を指す。よって:

- promise / pasteboard の payload には `(archive URL, generation, index, path)` を持たせる。
- `generation` は書庫を書き換えるたびに増やす。発火時に generation が違えば
  即時モードでは path で引き直し、見つからなければエラーで完了させる。
- 保存前モードの予約は `(index, expectedName, baseGeneration)` または安定した追加 UUID を参照する。
  世代不一致の投影・保存は拒否し、index を別の項目へ付け替えない。表示は基底へ予約を重ねた一覧から
  `EntryNode.tree(from:)` を作る。既存 planner 用の連続 index は origin へ戻して予約に翻訳する。
  フォルダの改名は planner が子孫ごとの明示予約へ展開する。投影はその予約だけを適用し、
  祖先の旧名による prefix の補完はしない。子を元のパスへ戻す予約も尊重する。
- 保存前モードの読み取り payload は `(generation, revision, origin)` も保持する。
  予約・取り消し・やり直しで revision が変われば、読み始める前の promise は選択変更エラーにする。
  名前での引き直しは行わず、改名の交換でも基底 index または追加 UUID の本文だけを返す。
  展開・コピー・ドラッグアウト・Quick Look・Open・サムネイル・比較は同じ投影を読み、
  改名した基底は reader の本文と投影の名前、追加は staging、混在フォルダは両方から実体化する。
  Option コピーもこの実体を新しい追加として退避する。プレビューとサムネイルは版ごとに無効化する。
  読み始めた promise は複製 reader と投影の値を保持して完走する。staging の read lease が
  残る間、Save / Revert / close の cleanup は削除を待つ。破棄開始後の新しい lease は拒否する。
  追加するファイルの mode と秒単位の mtime は即時追加と一致させる。directory は即時追加と同じ
  0755 とし、mtime は予約時に確定して読み取りと保存の両方へ渡す。新規フォルダも同じ規則。
  Finder タグ・resource fork など writer が格納しない xattr は保存前の展開にも付けない。
  quarantine は原本を優先し、なければ最初の追加元の印を使う、保存後と同じ規則で全項目に伝える。

### 4.3 capabilities

書庫ごとに一つ `ArchiveCapabilities` を計算し、メニュー項目の有効・無効と
drop 後の処理をここから駆動する。drop のハイライトは、在位編集または新規書庫への
変換提案につながることを示す。書けない書庫も受け入れ、元の書庫を変えない
変換を提案する。使えない編集動詞は、どの形式制限が原因かを言う。

単一ファイル用の公開経路では分割書庫を拒否する。3 桁以上の数字拡張子は同じ親の先頭巻などの存在で、
ZIP の `.z01` / `.zx01` 系は名前だけで、終巻の `.zip` / `.zipx` は先頭巻の存在で判定する。
兄弟の存在は `lstat` で確かめ、symlink の参照先や内容は読まない。単独の `.001` は従来どおり扱う。
`inspect` では一時コピーの次に検査し、公開処理の開始時と置換の直前にも再検査する。
開いた後に兄弟が現れた場合は編集と Undo を拒否し、一巻だけを書き換えない。

保存時モードでは `.numbered` の 7z / tar / tar.gz / tar.bz2 / tar.xz / LHA / ZIP に
`ArchiveCapabilities.splitSave` を立てる。ZIP 本来の分割、書けない内側の形式、未認証の暗号化、
表現できない項目、いずれかの巻または親の書き込み権限不足は拒否する。通常の単一ファイル publisher の
名前による分割拒否は残し、必ず M2 の `VolumeSetPublication` を通す。

#### 即時編集と別名で保存の分割出力（M6）

「すぐに書き込む」では、番号付き・巻サイズが一様なセットの書き込み可能な形式を
`splitIrreversible` として編集できる。保存済みの `.single` / `.explicit` / `.uniform` 予定表は
推定サイズより優先し、即時編集と「元と同じ」の別名保存でもそのまま使う。不揃いで保存済み予定表がない場合は、
まず形式・暗号化・権限・表現可能性を検査し、保存時モードなら編集できるものだけ設定変更を案内する。
ZIP 本来の分割は読み取り専用のまま。

追加・ペースト・ドロップ、削除、改名、移動、新規フォルダ、⌥コピー、パスワード変更、衝突時の置き換えの
すべてで「分割アーカイブへの変更は取り消せません。」を確認する。説明は
「すべての巻を書き直して、同じ巻サイズで分割し直します。」、ボタンは「変更」「キャンセル」（既定）。
「今後、このアーカイブでは確認しない」は開いているアーカイブだけに保持し、別名保存の文書切り替えで消す。
確認前に全巻の同一性と capabilities を検査する。即時モードの外部変更は `archiveChanged` で開き直しを案内し、
保存時モード専用の「変更を破棄して読み直す」は出さない。親フォルダの移動は同一性を証明して追跡する。
保存済み単一巻・明示予定表では確認の説明もその選択に合わせる。
各編集の一時的な予約を M5 と共通の `ArchiveSplitSavePipeline` へ渡し、begin → W → publish を一度だけ実行する。
W は `ArchiveSplitWorkProducer` に任せ、rewriter の volumeSet 照合や `.zip.001` の連結 → updater を共有する。
単一ファイル publisher は通さない。`canUndoNextMutation=false`、willPublish で clone せず、成功時に
`recordMutation(nil)` 相当で履歴を消す（.001 だけの退避は禁止）。証明済みの即時 rollback でも古い Undo slot と登録を消す。
FAT/exFAT・ネットワーク・同期フォルダの同意は M5 と共通のシートで得るが、保存先の canonical directory・volume identity・
hazard 種別を鍵にする。別の保存先への失敗した別名保存の同意を原本の編集に流用せず、文書切り替え時には消す。
即時編集の旧巻は S10 検証と durable done の後に、live set と old/ の内容を再証明して fd 相対で直接除去する。
保存時モードは従来の Trash 優先を保つ。`VolumeOldDisposalPolicy` を publication ごとに選び journal に保存するため、
即時編集のクラッシュ回復も Trash を増やさない。旧 journal は従来の Trash 動作。不確かな唯一のコピーは削除しない。
ZIP 再圧縮・cleanup pending・旧巻残留・メタデータ記録失敗の通知は両モードと別名保存で表示する。

「別名で保存」の付属ビューに「分割:」を追加する。「しない」、一様または保存済み予定表のある分割元の「元と同じ（サイズまたは予定表）」、
「サイズを指定…」（数値＋KB/MB/GB、最低64 KiB）から選ぶ。分割元は「元と同じ」、単一ファイル元は「しない」が既定。
行は既存のグリッドに置き、数値欄は無効化で切り替えて自然な高さを保つ。新規アーカイブのパネルには追加しない。
分割出力は選んだ名前に `.001` からの番号を付け、M2 の new-set target で作る。計画された全巻と次の番号の占有を
パネル確定・begin・公開時に共通の占有検査を行い、衝突は「同じ名前の分割ファイルが既にあります。」で拒否する。
保存パネルには実出力の `.001` を示し、delegate の filename callback（標準 Replace 確認の前）も `.001` に揃える。
書かない裸の stem の上書きを確認しない。transaction へ渡す時だけ末尾の `.001` を除く。
無効な指定サイズは NSError の localizedDescription で「64 KB以上のサイズを指定してください。」を示し、128巻の上限も確認する。
ZIP は通常の ZIP のバイト分割。保存時モードでは予約を含め、元セットを変えず、新しい gate（分割なしなら単一ファイル）へ文書を切り替える。
新セットもネイティブ xattr / AppleDouble ボリューム上のアプリ所有ストアという M5 のメタデータ規則を使う。
別名保存の numbered 入力は一度だけ各巻を読み、fd・パス・stamp を前後で確認しながら連結コピーを生成する。
入力の SHA-256 は `usesHashes` が真の置換時だけ計算する。別名保存は常に偽で、計算しない。
作業領域の固定コピーを rewriter へ渡すため、FAT/exFAT 元巻の重複した全文 hash 検査を行わない。各 chunk で Progress の取消しを検査し S5 前に中止できる。
エラー文言は保存時置換・即時置換・新セット作成を区別する。新セットの rollback/held は原本が不変であることと再試行または
保存先の Finder 確認を案内し、原本の復元・原本を開き直すような案内や source document の held 状態を作らない。

#### 分割セットの保存（M5）

予約・投影・staging・undo・保存後の change-count token は単一ファイルの保存時モードと共通。
M4 の取り出し・Quick Look・file promise は組み立て済み reader と staging を使う。
巻サイズが一様なら S を保ち、不揃いなら保存シートで次のいずれかを選ぶ（閉じる・終了からの保存でも同じ）。

- 元の巻サイズ: i < n は Li、以後は max(L(n−1), Ln)。
- 最も多い巻サイズ: 同数なら大きい方。
- 1 ファイル: `<stem>.001` のみ。次回も単一巻にする選択として保持する。
- 指定サイズ: KB / MB / GB は 1024 の累乗、最小 64 KiB。

選択は文書を閉じるまで保持し、公開した予定表は再オープン時にも復元する。128 巻を超える見込みなら
begin 前のサイズシートで選び直す。実際の W が上限を超えた場合は S5 前に失敗し、サイズの選択を次の保存に
持ち越す。一つの保存で begin を二度呼ばない。FAT/exFAT、ネットワーク、file provider・同期フォルダでは
中断時の回復と他アプリが新旧の巻を混在して読む可能性を説明し、保存先と hazard 種別ごとに明示的な同意を得る。
既定のボタンはキャンセル。同意も巻サイズも begin 前に確定する。

`ArchiveSplitWorkProducer.produce(source:workURL:mode:password:options:plan:progress:verifyAssembledInput:)`
は出力の stem・命名・予定表と独立して W を生成する。rewriter の `volumeSet` を publication の
`verifyAssembledInput` で照合してから replay する。`.zip.001` は `ArchiveVolumeInput.copy(to:progress:)`
で各巻の fd・パス・同一性を前後に照合しながら連結し、Updater で既存項目を再圧縮せず編集する。
Updater の構造上の拒否（gatekeeper / invalidArchive / nonRelocatableEntry）は ZIP rewriter へ切り替え、保存後の通知欄で知らせる。
切り出したセットを S4・S10 で KaitoKit から開き、予定した名前の集合と照合する。
S4 の全文 hash が W と同じ byte の巻を証明するため、W 自体の開き直しは行わない。
S4・S10 の最初の全文 hash と reader の照合、次巻名の不在（hash の前後と reader の後）、
reader 失敗時の全文 hash、旧巻を削除する直前の新セットの証明、回復時のすべての証明は残す。
reader 成功後の再照合だけは、hazard のない APFS で dev・inode・size・mtime（秒と ns）の stamp を比べる。
全文 hash 前に採取した全巻の stamp が、hash 後の別の stat で記録した `newProof` とも一致することを要求する。
これにより hash の最終 path 検査から証拠の stat までの間の、stamp を変える書き込みも再照合の対象になる。
一巻でも違えば従来の全文 hash に戻す。HFS+・FAT/exFAT・ネットワーク・file provider は全文 hash のまま。
xattr が変える ctime は stamp に含めない。同じ inode・size への書き込みは mtime を更新する場合に検出する。
writeback 前の `MAP_SHARED` の store など、byte が変わっても mtime が更新されない書き込みや、
mtime を意図して戻す書き込みは検出しない。2026-09-26の反証レビューでは、検証した APFS 上で `msync` なしの store が `read()` の返す byte を変え、
`munmap`・close の2秒後も inode・size・mtime（ns）が同じだった。`pwrite` と `F_PUNCHHOLE` では stamp が変わった。
これは既存の `newMatches` / `oldProof` および APFS の旧巻の照合と同じ信頼の範囲である。
stamp の利用可否は journal に保存せず、回復には使わない。

全文 hash の証明（S4、S10、旧巻を削除する直前）は、保存先が hazard のない APFS で、載せている装置がすべて solid state だと
名乗るときだけ、巻を並べて計算する（`hashesConcurrently`、`DispatchQueue.concurrentPerform`）。一つの保存で同じ巻を三度読み、
一つずつでは SHA-256 の計算が一 core の速さで頭打ちになるためである。回転する disk では、並べた読み取りが順に読むより遅くなりうる。
装置の種類は `VolumePublishFS.isSolidState` が IORegistry の親をすべてたどって調べ、disk image や USB の変換器のように
媒体の種類を答えない装置と、調べられない volume では一つずつ計算する。HFS+・FAT/exFAT・ネットワーク・file provider と、
回復時の証明も一つずつ計算する。この判断も journal には残さない。
並べても、証明の内容と失敗の選び方は変えない。各 worker は一巻の hash の直後にその巻の証拠の stat を採り、結果は巻の番号順に反映する。
複数の巻が合わなければ番号の一番小さい巻の失敗を返し、それより後の巻の計算は省く。次巻名の不在は、すべての巻の前後で確かめる。
証拠の stat を後から採り直すと、hash の後の書き込みまで証明済みになるので採り直さない。逆に、旧巻を削除する直前の証明では、
hash を終えた巻への書き込みをほかの巻の計算中に検出しない。これは一つずつ計算する場合も同じである。
時間は縮むが CPU 時間は増える。測定は[リファクタリングの検証記録](verification/2026-12-30-refactoring.md#分割保存の証明)に置く。
巻を塊ごとに読む処理（hash・分割・入力の連結）は、page 境界に揃えた 1 MiB のバッファ一つを使い回す `forEachChunk` を共有する。

入力連結の SHA-256 は `usesHashes` のときだけ計算し、fd・path・stamp の前後の照合は常に行う。

調整の presenter は必ず ArchiveDocument 自身。取得待ちは S5 の外にあり、時間切れは原本を変えず失敗する。
公開中の presentedItemDidMove は無視し、終了時に fileURL を元の gate URL の綴りへ戻す。
reader が `/private/var` を `/var` に正規化しても文書の URL は置き換えない。成功後は新 gate の mtime を採用する。
公開が commit まで済んだ `PublishedVolumeSet`（`cleanupFailure`・`metadataWarning` による後片付けの警告を含む）は、保存成功として予約・staging・undo を消す。rolledBack は失敗として
全巻の復元を証明して reader・identity を再接続し、予約・世代・dirty を保って Save と別名で保存を許可する。rollbackIncomplete / held / publishedReaderFailed /
publishedVerificationPending も失敗として予約を保持し、再オープンまで編集を無効にする。残った staging には
「Finderで表示」を提供する。ownerAlive は原本を変えず再試行の案内。

APFS/HFS+ では gate に `com.shunnag.KaitoFinder.volume-layout`（stem / width / schedule の JSON）、各巻に
`com.shunnag.KaitoFinder.volume-set`（setUUID / generation / index / count / totalSHA256 の JSON）を書く。
`totalSHA256` は巻順の各巻の SHA-256 を 32 byte に戻して連結した列の SHA-256 とする。
旧版の「W 全体の SHA-256」から意味だけを変え、JSON の key・型・64 桁の小文字16進の書式を保つ。
この値は旧版・新版とも書式だけを検査し、内容の一致や mixed の判定には使わない。
新版と旧版のセット・journal・store は相互に受理できる。内容の証明は引き続き必須の巻別 `NewVolume.sha256` で行う。
旧属性の読み取りと世代上限の拒否は切り出し前に行い、巻別 digest からの導出は切り出し後・xattr 書き込み前に行う。
一巻に縮んでも gate の予定表を読んで再分割できる。setUUID・世代・巻数・順序の不一致は読み取りを残して編集を拒否する。
他ツールの印のない巻は印の比較から除く。

M2 の `usesAppleDouble` が真のファイルシステムでは KaitoFinder の二つの xattr だけを書かない。
quarantine と旧巻が持っていた他の属性は公開巻にも継承する。属性のない旧巻にアプリの印だけの `._*` は作らない。
Application Support/KaitoFinder/volume-metadata.json は volume UUID + volume-relative gate path + gate inode +
gate size + 先頭・末尾各 64 KiB の SHA-256 を鍵にした任意のキャッシュ。古い形式や一致しない記録は無視する。
flock と fsync 済みの atomic JSON 置換を使い、16 MiB の上限前に古い項目を間引く。journal に新旧の記録を含め、
done 後または完全な旧セットの復元後に保存する。書き込み失敗は警告で、commit や回復を保留しない。
quarantine はストアとは独立して実巻に残る。名前を揃えて変更・複製したセットは mixed にせず、古い layout の名前を無視する。
FAT32 で見積もり W が UInt32.max 以上なら、作業開始前に他の形式のディスクへの保存を案内して拒否する。

開く controller は既存文書を最初に選ぶ。gate が保存中に staging に隠れていても同じセットのウインドウへ戻す。
その後で同じ stem の未完了 journal を探し、live owner の staging は中断と扱わない。`read(from:)` も同じ発見を行う。
不整合な同一 stem の journal も「中断した保存を完了して開く」で案内する。controller と read が渡す NSError の
`NSRecoveryAttempterErrorKey` に明示的な NSObject attempter を入れ、Swift bridge の遅延 provider に依存しない。
userInfo をコピーして NSError を再作成しても同期・delegate の両入口を保つ。
AppKit の同期 recovery 入口は false を返して非同期処理を開始し、delegate 入口も同じ処理を使って完了後に返答する。
専用 recovery queue で回復後 gate を開く。done、または全旧巻と次巻の不在を証明した abandoned は開くのを妨げない。
後片付けだけの失敗は回復成功と残留通知にし、元の回復機構で再試行する。HELD は staging の「Finderで表示」を提供し、
文書が key になっても外部変更の偽警告を出さない。HELD の別名で保存は無効。read 内で回復・rename はしない。
fileModificationDate は Foundation と正確に等しい Date（reference date 基準で算出）を使い、別名で保存後は FileManager から読む。
文書の fileURL は綴りを変えず、親フォルダが移動した場合は新しい親で全巻の同一性と次巻の不在を証明して追跡する。

reader が返す `volumeSet` から巻順・入口・巻サイズの予定表を `ArchiveVolumeLayout` に保持し、
分割の判定にも使う。`ArchiveSetIdentity` は全巻の名前・ボリューム UUID（取得できない場合は device）・
inode・size・mode・mtime（秒とナノ秒）と、次の番号の名前が存在しないことを照合する。
開くときは reader の保持 fd の属性とも一致させ、読み出し・別名で保存・公開・Undo で外部変更を検出する
（Undo は従来どおり mode を除く）。一括展開後のゴミ箱移動も全巻を先に照合し、一巻でも変わっていれば
何も移さない。成功した分割セットは全巻を移し、途中の移動が失敗したらそこで止めて残りを残す。

```swift
struct ArchiveCapabilities: Sendable {
    var canEdit: Bool // 追加・削除・改名・移動の共通門番
    var readOnlyReason: String?      // 「RAR 書庫は変更できません」
}
```

> **Archive model.** Measured: a `tar --no-recursion` or `zip -D` archive carries
> no directory entries at all, so the folder tree must be synthesized from
> `pathComponents` and marked virtual. A folder that exists only as a synthesized
> node has no record in the archive, so attribute and timestamp edits are refused
> on it. Entry `index` is a position, not an identity, and every write
> renumbers it, so drag payloads carry `(archive URL, generation, index, path)`
> and re-resolve by path when the generation has moved on. One
> `ArchiveCapabilities` value per archive drives every menu item's enablement and
> the action after a drop. A drop highlight means the action leads to an edit or
> an offer to create a new archive; read-only archives offer conversion while
> leaving the original unchanged.

## 5. UI 構成

**AppKit を主にする。** Finder 自身が AppKit と SwiftUI の両方をリンクし、
NSBrowser / NSCollectionView / NSOutlineView / NSTableView / NSPathControl /
NSSplitViewController / NSToolbar / NSSearchField を使っている。column view と
ラバーバンド選択は SwiftUI にどの availability にも存在しない。

| 部品 | 実装 |
|---|---|
| 全体 | `NSDocument` + `NSSplitViewController`(sidebar / content / inspector) |
| サイドバー | `NSOutlineView`(`style = .sourceList`) |
| リスト表示 | `NSOutlineView`(sortable / resizable column、`autosaveTableColumns`) |
| アイコン・ギャラリー | `NSCollectionView` |
| カラム表示 | item-based `NSBrowser` |
| パスバー・ステータスバー | `NSSplitViewItemAccessoryViewController`(macOS 26 新規) |
| タブ | `NSWindow` tabbing |
| 設定 | `NSWindowController` + `NSTabViewController`(`tabStyle = .toolbar`) |
| 情報を見る・inspector | `NSHostingView` で SwiftUI |

上表はサイドバー・複数の表示形式を含む拡張構想。現在の文書ウインドウは
`NSWindowController` + `NSOutlineView` のリスト表示で、パスバーは `NSPathControl`、
ステータスは `NSTextField` を下端に配置する。`fullSizeContentView` とスクロールビューの
自動インセットで標準ツールバーの背後まで内容を広げ、列見出しと先頭行の表示領域を確保する。
パスバーは標準の高さを使い、細い区切り線で一覧と分ける。

**設定**: アプリメニューの「設定…」(⌘,)から、一般 / 圧縮 / 展開の三つのタブを持つ
単一のウインドウを開く。新規書庫の既定形式は保存パネルと共有し、ZIP の方式・レベル・
圧縮済みファイルの無圧縮格納、tar.gz の gzip レベル、tar.bz2 の bzip2 レベル、tar 系の所有者 ID 保存を変更できる。
7z は LZMA2、LHA は -lh5- の固定エンコーダーを使う。操作ごとに UserDefaults へ保存し、
新規作成・形式変換・開いている書庫の追加や編集へ即時反映する。展開先・フォルダ作成方針・
展開後のアーカイブのゴミ箱移動も保存し、一括展開から参照する。
設定専用の標準ツールバー (`toolbarStyle = .preference`) と、システム色の `NSBox` で関連項目をまとめる。
全タブは翻訳に必要な幅を共有し、高さだけを内容に合わせる。切り替え時は上辺を保ち、
画面下端を越える場合は画面内へ移す。「視差効果を減らす」が有効ならサイズ変更をアニメーションしない。
設定の全タブを 26 言語 × ライト / ダークで描画し、実ツールバーの action による切り替えも検査する。

**書庫のタブ**: 一般の「アーカイブを開くとき:」は `ArchiveOpeningBehavior` に
`system`（既定）/ `newTab` / `newWindow` を保存する。関連付け・開く・履歴の共通入口である
`ArchiveWindowController.showWindow` の初回表示直前に読み、`NSWindow.tabbingMode` を
`.automatic` / `.preferred` / `.disallowed` にする。表示後は `.automatic` に戻し、既存ウインドウを
後からタブに結合できるようにする。設定変更自体では既存タブを分離・再配置しない。
同じ URL の再オープンは `NSDocumentController` が既存文書を選び、そのタブを前面にする。
タブの切り替え・分離・結合は AppKit がウインドウメニューへ追加する標準 action を使う。
ドラッグ中は、別のタブの上で約0.6秒待つとそのタブを選択する。`NSWindowTab.accessoryView` の
表示領域を持たないビューから、公開 accessibility role で標準タブを見つけ、ドラッグ専用の透明な
ビューを重ねる。`hitTest` は通常のマウス操作を標準タブへ通し、クリック・並べ替え・閉じる操作を保つ。
file URL と file promise を受け、静止中にも動く common run-loop mode のタイマーで選択する。
タブからの離脱、ドラッグ終了、ビューの取り外しで待機を取り消し、発火時にも対象の所属・受信可否を確認する。
タブ上では書庫を更新せず、切り替え後に一覧へドロップした時だけ既存の追加処理を実行する。

**一括展開**: ファイル›「アーカイブを展開…」で複数のアーカイブを選ぶか、
Finderのサービス「KaitoFinderで展開」から、文書を開かずに同じ`ArchiveBatchExtractor.run`を使う。
展開先が「毎回確認」なら開始前に全体で一度だけフォルダを選び、「同じフォルダ」なら各原本の隣へ展開する。
`ArchiveBatchPlan.destinationFolder`は設定の「常に」「最上位に複数項目があるときだけ」「作成しない」に従い、
アーカイブの拡張子を除いた名前のフォルダを必要な場合だけ作る。既存名は「名前 2」「名前 3」と避ける。
入力順に逐次展開し、アーカイブごとに進捗の子を一つ持つ。パスワードは保管庫を先に参照し、必要なら
単独の進捗パネルに名前付きの入力シートを出す。破損や入力のキャンセルはそのアーカイブの失敗として次へ進む。
進捗のキャンセルは全体を止め、処理中のアーカイブが作った出力だけを回収し、完了済みの出力を残す。
展開成功後だけ設定に従って原本をゴミ箱へ移す。移動の失敗でも展開した内容は残す。
失敗は最後に名前と理由を一つのアラートにまとめ、すべて成功した場合は通知も表示先の変更もしない。
展開には画面の「すべて展開」と共通のペイロードと`ExtractionService`を使い、安全性検査と隔離属性の伝播を引き継ぐ。

即時モードの `NSDocument` は**読み取り専用の器**として使う。`readFromURL:ofType:` を
override して super を呼ばない(継承実装は NSFileWrapper 経由で書庫全体を
memory へ載せ、KaitoKit の遅延読みを潰す)。`isEntireFileLoaded` は NO、
`autosavesInPlace` / `preservesVersions` は NO、`writableTypesForSaveOperation:`
は空配列。書き換えは NSDocument の保存機構ではなく後述の atomic replace で行い、
`session.reloadAfterMutation()` で同期し直す。
保存前モードは `save(to:ofType:for:completionHandler:)` と `revert(toContentsOf:ofType:)` を使う。
Viewer 役の文書では標準の検証が Save を拒否するため、Save / Revert を明示的に検証する。
`writableTypes(for:)` は保存経路で参照されないという実測に従い、両モードで空のままとする。
保存開始時の change-count token と公開後の fileModificationDate を両方更新して完了する。
後着した変更数を消す `.changeCleared` は Save では使わない。

日本語 UI の語彙は Finder 自身の `ja.lproj/*.strings` に合わせる(項目、など)。
文字列は `.xcstrings`。

ツールバー `ArchiveToolbar` は unified / iconOnly で「展開」「追加…」「新規フォルダ」「削除」「クイックルック」、伸縮スペース、「検索」の順に並べ、カスタマイズと配置の自動保存を許可する。展開は選択がなければ書庫全体を対象にし、追加はファイル・フォルダの複数選択を表示中のフォルダへ取り込む。ボタンの可否と理由は既存メニューと共通にし、読み取り専用書庫への追加・ペーストは変換提案へ進める。一覧の空白部分の右クリックには「新規フォルダ」「ペースト」、区切り、「すべて展開…」、区切り、「新規書庫…」「書庫を Finder に表示」を出す。行の右クリックは既存の行メニューを使い、未選択の行ならその行を選択する。

既定の配置は通常スペースで「展開」「追加・新規フォルダ・削除」「クイックルック」を分け、
macOS 26 / 27 の標準ツールバーがグループのマテリアルを描く。
展開には `tray.and.arrow.down` を使い、メニューバーとコンテキストメニューの共通操作も
同じ SF Symbol で示す。動的に入力欄が変わるウインドウはキービューループを自動再計算する。
保存フォーム・ウインドウ・ようこそ画面の macOS 26 / 27 対応と検証範囲は
[インターフェース検証記録](verification/2026-09-17-interface-polish.md) を参照。

Quick Look は `QuickLookUI.QLPreviewPanel` を window controller の responder chain から（data source と delegate、制御期間の監視は `ArchiveQuickLookCoordinator` が担い、controller は forwarding だけ）
制御する。Space は `NSOutlineView` の `keyDown(with:)` で受ける。独自の
`QLPreviewItem` は書庫内パスをタイトルにし、未展開時の URL は nil とする。
選択全体を data source に公開しても、実体化するのは `currentPreviewItemIndex` の一項目
だけ。solid 群の先読みを避け、移動・選択変更・終了で古い要求を取り消す。
panel が key window の間の上下矢印は、単一選択なら coordinator が一覧の `keyDown(with:)` へ渡して
選択を動かし（Finder と同じ）、選択変更の通知で panel を組み直す。複数選択では panel 自身の
項目移動に任せ、修飾キー付きの矢印と Space 以外は panel に返す。
成功したコピーは generation / index / path を含む payload をキーに文書内でキャッシュし、
選択やパネルを閉じる操作をまたいで再利用する。文書の終了・世代変更時には要求を停止して
終了を待ち、文書の一時コピーを background で削除する。コピー用 pasteboard の寿命とは別に扱う。
非対応の行へ受動的に選択を移した場合、パネルは空の状態になり alert を出さない。
Space / メニューの明示的な実行には理由を表示する。可否判定は翻訳文字列から分離した enum を使う。
Open / Open With も同じ遅延実体化処理を使い、実名と拡張子を保持する文書別一時領域へ
既存の安全な展開層を通して書く。M1 は公開前にコピーを読み取り専用にし、書庫には
保存されないことを UI に常時表示する。32 MiB 以上またはサイズ不明なら既存の進捗と
Cancel を使う。詳細と自動検証・手動確認の境界は
`Documentation/verification/2026-09-10-quicklook-open.md` を参照。

**reader の使い回し。** 一項目の実体化は `EntryMaterializer`（文書ごとに一つの actor）が行い、サイドバー、Quick Look、サムネイル、
Open / Open With が共有する（追加の衝突の比較は、自分の actor を別に持つ）。矢印キーやサムネイルは同じ書庫の項目を
続けて読むので、最後まで読めた reader を二つまで残し、次の読み取りで使う。最後に読み終えてから 15 秒で手放し、
文書を閉じるときにも手放す。

| 書庫・項目 | 残すか | 理由 |
|---|---|---|
| 7z | 残さない | reader が solid folder の途中の復号器を持ち続ける。並列の復号器は「worker の数 + 1」単位の予約を手放さず、256 MiB の block（辞書 64 MiB）では 10 worker で約 3.5 GiB になる。予算は物理メモリの半分なので、メモリの少ない Mac では次の reader が並列に復号できなくなる。残した reader の分け前に上限を設ける案は、大きな block の後ろの項目の最初のプレビューを遅くしたので採らない |
| RAR の solid group の項目 | 残す | 続きの項目を、group の先頭から復号し直さずに読める。直近に復号した出力も持ち、近くの前の項目に戻るときと、同じ項目を開き直すときにも復号し直さない |
| RAR のほかの項目 | 残さない | 独立に復号するので速くならず、続く項目の先読みだけがメモリに残る |
| ほかの形式 | 残す | 書庫を開き直す費用が要らなくなる。復号の予約を持ち続けるのは DMG の chunk だけ |
| 保存前の変更がある文書 | 残さない | 読み出し用の投影と、退避物を消させない lease を要求ごとに取り直すため、reader だけが同じ版である保証がない |

- 使えるのは、一覧の世代とパスワードの版が開いたときと同じ reader だけ。空いている reader がなければ、ほかの読み取りを待たずに新しく開く。
  同じ solid group を最後に読んだ reader を優先する。StuffIt X の reader は途中まで読んだ group の状態をすべて持ち続けるので、
  一つの reader には一つの group だけを読ませる。
- 失敗した読み取りと取り消した読み取りの reader は、途中の状態が分からないので残さない。使い回した reader での失敗は、新しい reader で
  一度だけ読み直す。reader には前の項目で使った出力量と鍵の導出の上限が積み重なっており、読める項目と失敗の理由を、
  要求ごとに開くときと同じにするためである。
- RAR の solid group を読む reader が持つ出力は、一つの reader に 4 MiB まで、すべての文書で 16 MiB まで（`FinderArchiveLimits.previewSolidHistory`）。
  約 4 MiB 以上の項目と、暗号化した項目がある書庫では働かない。復号した出力をすべて写すので、戻らない読み取りは約 1〜3 % 遅くなる。そのため、展開・drag・検証の
  reader には渡さない。持つのは CRC を確かめた項目だけなので、読める項目は変わらない。この出力から読むときは書庫を読まないので、I/O エラーや、
  大きさも更新日時も変わらない書き換えには、reader を手放すまで気付かない。
- 編集や再読込の直後は、残した reader が古いファイルを次の読み取りか 15 秒の期限まで開いたままにすることがある。

効果のある形式と順番、残す間のメモリは[リファクタリングの検証記録](verification/2026-12-30-refactoring.md#続けて開くプレビュー)と、[0.15.1 の記録](verification/2026-12-31-followup.md#前の項目に戻るプレビュー)に置く。

**ウインドウの操作の状態。** 新規フォルダ・削除・名称変更・移動・追加・別名で保存・読み取り専用書庫の変換・パスワードの変更・取り出しは、
ウインドウごとに一つの `ArchiveWindowOperation` で動かす。Task、`Progress`、取消しの監視、進捗シートをその中だけで持ち、
一度に動かす操作は一つにする。
どの操作も終わり方は同じで、進捗シートを閉じる → 失敗を知らせる → 後片付け → 監視・シート・Task を外す → 続きの処理、の順に進む。
続きの処理（切り替えた書庫の表示など）を最後に置くのは、次の操作を始められる状態にしてから行うためで、取り消した操作では行わない。
取消しの後に投げられた失敗は知らせないが、追加だけは知らせる。パスワードの入力中に退避させる進捗シートは取り出しのものだけ。
衝突の確認のために閉じた進捗シートは、すべての回答が済んでから出し直す。

> **UI.** AppKit is the primary framework, mirroring what Finder itself does — it
> links both AppKit and SwiftUI, and neither column view nor rubber-band
> selection exists in SwiftUI at any availability level. SwiftUI is used through
> `NSHostingView` for Settings, Get Info and the inspector. `NSDocument` serves
> as a read-only shell in immediate mode whose `readFromURL:ofType:` deliberately does not call
> super, because the inherited implementation loads the whole archive into memory
> through `NSFileWrapper` and defeats KaitoKit's lazy reader; mutation happens
> out of band through atomic replacement, followed by `session.reloadAfterMutation()`.
> Opt-in deferred documents use the NSDocument Save and Revert entry points, explicitly
> validate their Viewer-role menu actions, and synchronize both the save token and file mtime.
> Japanese vocabulary follows Finder's own `.strings`.
>
> Quick Look uses QLPreviewPanel through the window controller's responder chain;
> Space is handled by NSOutlineView.keyDown. A custom preview item reports its
> archive path as title and nil URL until ready. The data source exposes the full
> selection but materializes only currentPreviewItemIndex, cancelling old work on
> navigation, selection changes and closure. While the panel is key, Up/Down with a
> single selection are forwarded to the outline view's keyDown so the selection moves
> and the panel follows (as in Finder); a multi-selection keeps the panel's own item
> navigation. Successful copies are cached by the
> document using the generation/index/path payload, surviving selection and panel
> changes. Document closure or generation replacement drains work and deletes the
> document's copies in the background, independently of pasteboard lifetime. Passive
> navigation onto unsupported rows leaves an empty panel without alerts; explicit
> actions still report the reason. Capability decisions use stable enum values,
> separately from translated messages. Open and Open With share this lazy
> materialization through the existing safe extraction layer, preserving real
> filenames and extensions in per-document temporary storage. M1 copies become
> read-only before publication, with a persistent notice that changes are not saved
> to the archive. The existing progress sheet and Cancel apply at 32 MiB or unknown
> size. The M1c verification record distinguishes automated logic checks from
> remaining manual integration checks.
>
> `EntryMaterializer` keeps up to two readers for 15 seconds so that consecutive
> previews of one archive do not reopen it. 7z readers are never kept, because a
> parked parallel decoder holds its whole reservation; RAR readers are kept only for
> entries of a solid group; documents with pending changes reopen on every request. A
> reader is reused only for the same listing generation and password revision, is not
> kept after a failed or cancelled read, and a failure on a reused reader is retried
> once on a fresh one.
>
> A window runs one operation at a time through `ArchiveWindowOperation`, which owns
> the task, progress, cancellation watcher and sheet. Every operation ends the same
> way: close the sheet, report a failure, clean up, release the state, then run the
> follow-up unless the operation was cancelled.

### 5.1 書庫内の編集(削除・改名)の UI

M3 で載せる操作。判断の根拠は §7.6(取り消し)と
`Documentation/verification/2026-09-10-index-identity.md`。

**確認ダイアログは取り消せないときだけ出す。** Finder が削除で確認を出さないのは
undo があるからで、確認の有無は「危険だから」ではなく「戻せるか」で決まる。
`canUndoNextMutation` が真なら即削除する。偽になるのは clone slot を作れない
とき — 非 APFS ボリューム(exFAT の USB、SMB 共有)で `clonefile` が ENOTSUP を
返す場合 — で、そのときだけ「取り消せません」と明示して確認する。
選択行ごとにモーダルを出すことはしない。
保存前モードはメモリ上の予約をいつでも取り消せるので、削除の確認は出さない。
追加の退避は Application Support/KaitoFinder/Staging/<lease UUID>/<batch UUID>/<item UUID>/<元の名前> に
clone または取消し可能な chunk copy で作る。旧 lease の読み取り待ち中も別の UUID を割り当てる。
フォルダ列挙から `.KaitoFinder-*` を除く。履歴が参照する退避物は Save / Revert / close まで保持する。
コピー後の退避物だけから BSD flags と ACL を除く。即時 writer もこれらを格納しないため、
flags/ACL の保存用記録は持たず、元の項目には触れない。解除できない system flag を複製しないよう
flag 付き入力は本文をコピーする。旧退避物の削除も flags/ACL を解除して再試行し、symlink は辿らない。
file provider の保護 xattr など、非必須属性の EPERM/ENOTSUP は予約全体の失敗にしない。
tar の「所有者 ID を保持」は追加元の lstat の uid/gid を記録して使う。現在の公開 writer API は
明示的な uid/gid を受け取れないため、保存前モードだけは自分で生成した非圧縮 tar の数値欄へ渡し、
既存 rewriter で目的の tar 形式へ書き出す。directory の ID は即時 addDirectory と同じ 0。
取消した予約の部分コピーは即座に回収して台帳から外し、次回起動の孤立通知には残さない。
台帳は別ファイルの flock と atomic JSON、所有者は文書ごとの lock file を開いて flock を保持する。
起動時に所有者のいない退避物をゴミ箱へ移し、一度通知する。唯一のコピーかもしれないため削除はしない。
台帳の inode と一致して lock file だけが消えている場合も、所有者なしとして扱う。
予約確定前に投影全体の形式表現性を probe し、ZIP は最初の予約時に updater の CD 照合も行う。

**検証は UI で先に行う。** 衝突する名前を打った利用者には、フィールドを編集状態の
まま検証メッセージを見せる。commit してからエラーシートを出すのは設計ではなく
フォールバックであり、`ArchiveEditError` が型入力から出てきたらこの層の漏れである。

ただし「編集状態のまま」の実現方法は AppKit の制約で決まる。表のインライン編集は
`editColumn(_:row:with:select:)` で始める(`makeFirstResponder` を直接使うと、
key でないウィンドウで field editor の生成が同期的に確定せず、自分で始めた
セッションを自分で取り消す競合になる)。その代償として `NSTableView` が編集
セッションを所有するため、`control(_:textShouldEndEditing:)` が false を返しても
編集の終了は止められない。したがって Return は `doCommandBy` の中で検証して
first responder を手放さない形にし、focus 喪失は拒否せず、終了直後に同じ行へ
再入して入力と理由を残す。実測は
`Documentation/verification/2026-09-10-inline-rename.md`。

**カスケードは呼出側が明示する。** GyoshukuKit は削除も改名も子孫へ波及させない。
仮想フォルダ(`EntryNode.isVirtual`、子の接頭辞としてのみ存在するフォルダ)の削除は
子孫の複数 entry 削除であり、実在するディレクトリ entry の削除は自身と子孫を
まとめて消す。でないと孤児が残る。ディレクトリの改名は全子孫の接頭辞を書き換える。

**index は信用しない。** `remove(entriesAt:)` は updater 自身の open 時 index を
取るが、呼出側が持つのは `ArchiveSession` の別の open から来た index である。
`ArchiveUpdater.entryNames` と突き合わせ、一つでも違えば操作全体を拒否する。
照合では正規化しない(Swift の `String ==` は正準等価を折り畳む)。

**削除後の選択**は次の兄弟へ、最後の子を消したなら親へ移す。改名後は
改名した項目を選択したままにする。undo / redo では tree が作り直され世代が
上がるので、消えた node を掴んだままにしない。

**同じ書庫の一覧内のドラッグは移動**とし、⌥ を押したときはコピーにする。
別の書庫へのドラッグは、別ウインドウ・同じウインドウの別タブとも file promise によるコピー。
同一性は物理的なウインドウの枠ではなく `draggingSource === outlineView` で判定する。
選択された祖先がある項目には provider を作らず、フォルダに含まれる子の二重送信を防ぐ。
各 provider で全選択を走査せず祖先だけを調べ、コピー・展開・ステータスの集計も同じ親選択の規則を使う。
`ArchiveIncomingFiles` は drop の同期呼び出し中にすべての promise 受信を開始し、全 callback を
待ってから一度だけ `document.append` へ渡す。一件でも受信に失敗したら書庫を書き換えない。
受信 callback は AppKit が指定の `OperationQueue` で実行するため、明示的に `@Sendable` にする。
MainActor の initializer から隔離を継承させると、実ドロップ時に Swift の executor 検査が trap する。
同じ親フォルダ、自分自身や自分の子孫への移動は受け付けない。
移動先の名前が衝突した場合は、追加・貼り付けと共通の比較シートで置き換え／スキップを選ぶ。
複数項目とフォルダの全子孫は一括で公開し、「移動」一回で取り消せる。
成功後は移動先を展開して選択を移し、スキップした項目は元の場所に残す。

**同名項目の確認は書き込みの前に完了する。** `ArchiveConflictResolution` は正準等価のパスで
既存の部分木と入力を束ね、選ばれた入力と削除する既存 record の一覧だけを返す。
同じ追加操作に同名の入力が複数ある場合も比較し、後の入力を採用したときは前の入力を重ねて書かない。
通常ファイルだけに「残りのファイルにも適用」を使い、フォルダ・型違い・同名 record の混在は個別に確認する。
フォルダを置き換える場合は、仮想フォルダの子孫と明示 record をすべて削除してから追加し、暗黙に併合しない。
resolver を渡さないモデル呼び出しは、従来どおり衝突を拒否する。

`ArchiveSession.append` と `move` は回答待ちで actor を譲るが、その間は updater を開かない。
回答後に世代と原本の identity を照合し、追加元は lstat の device / inode / mode / size / mtime / ctime を
圧縮前後と公開前に照合する。updater 自身の entryNames も照合してから既存 record を削除する。
削除と追加は一つの作業コピーで実行し、キャンセル・失敗・全件スキップでは公開も undo 登録も行わない。

**file promise の改名を利用者の選択にすり替えない。** AppKit は複数の同名ファイルを `same.txt` /
`same 2.txt` にする。また、一つの drag の全 receiver に同じ保存先を渡す必要がある。
アプリ内では drop の同期呼び出しで元のパスを捕捉し、共通領域への受信完了後、各ファイルを個別領域へ
元の名前で移す。入力順・元の場所・内容を保持したまま比較する。Finder の file URL は元の URL を直接使う。

`ArchiveConflictPrompt` は NSAlert のシートに双方の属性を並べる。Return はスキップ、Escape は操作全体のキャンセル。
`ArchiveConflictPreview` は QLPreviewView を左右に配置し、書庫側だけ EntryMaterializer で読み取り専用に展開する。
比較画面を閉じると抽出を取り消して一時コピーを回収し、文書を閉じた場合も回答の continuation を一度だけ解放する。
確認シートの間は進捗を点滅させず、全回答の後に圧縮が続く場合だけ進捗を再表示する。

> **Editing inside an archive.** Confirmation is gated on reversibility, not on
> danger: Finder does not ask before deleting because undo exists, so this app
> asks only when `canUndoNextMutation` is false — that is, on a volume where
> `clonefile` returns ENOTSUP and no slot can be taken. Typed names are validated
> before the library is called, with the field left editing on rejection, because
> a commit-then-refuse is a leak in this layer rather than the intended path.
> Cascading is explicit: GyoshukuKit deliberately does not propagate to
> descendants, so deleting a directory — real or virtual — collects its subtree
> here, and renaming one rewrites every descendant's prefix. Indices are never
> trusted across two independent opens of the same file; they are checked against
> `ArchiveUpdater.entryNames`, without normalisation, since Swift's `==` folds
> canonically equivalent names and would hide the very divergence being checked.

### 5.2 暗号化書庫とパスワード

実測は `Documentation/verification/2026-09-10-encrypted-archives.md`。

**入力を求める瞬間は二つある。** ZIP(従来型 PKWARE / WinZip AES)と本体だけを
暗号化した 7z は、一覧はでき、初回読み取りで `passwordRequired` になる。
7z の `-mhe=on` と RAR のヘッダ暗号化は **open 自体が失敗する**。しかもその
open は `ArchiveDocument.read(from:ofType:)` の中で、`nonisolated` かつ AppKit の
並行読み込み経路なので UI を出せない。そこで `.locked(URL)` 状態で開き、
コントローラ側で入力を得てから `unlock(password:)` で本開きする。

**`PasswordProvider` は使わない。** KaitoKit の同期 `Sendable` コールバックで、
復号中の任意スレッドから呼ばれる。ここで入力を求めると背景スレッドをメインの
モーダルで塞ぐことになり、取り消せず、「キャンセル」と「拒否」も区別できない。
`ReaderOptions.password` だけを使い、再試行は操作の境界に置く。UI はメイン、
復号は背景、塞ぐ橋を作らない。

**正しさの判定は照合値では足りない。** ZipCrypto の照合値は 1 byte で、実測では
誤ったパスワード 4000 個のうち 15 個(≒1/267、理論値 1/256)が `stream()` を
開けてしまう。`stream()` が開けたことをもって「正しい」と判定すると、
**約 0.4% の確率で誤ったパスワードを受け入れる**。CRC / HMAC まで読んで確定する。

**パスワードは session が持ち、`reloadAfterMutation` にも渡す。** 書き換えは毎回
inode を差し替えて開き直すので、渡さないと「追加した後に暗号化項目を展開
できない」が静かに壊れる。`reopen()` は options と password を自前で引き継ぐ。
`close()` で nil にする。

**保管は選択式、既定はオフ。** Archive Utility は保存せず、それが macOS らしい
既定である。設計は cooViewer の `PasswordVault` から借りた — Keychain には
マスターキー 1 本だけ置き(per-item 保存は ad-hoc 署名の Debug でビルド毎×
書庫毎に許可ダイアログが出る)、本体は AES-GCM で封緘する。封緘できなければ
書かず、読めない庫は上書きしない。キーは JSON 配列で持つ(区切り文字はパスに
合法に現れるので連結は非単射)。

ただし **inode ではなくパスで引く**。cooViewer は書庫を書き換えないので inode で
引けるが、KaitoFinder は commit のたびに inode が変わるため、踏襲すると最初の
編集で保存済みパスワードが孤児になる。

> **Encryption.** There are two moments a password can be needed, not one: ZIP and
> payload-encrypted 7z list fine and fail at first read, while 7z `-mhe=on` fails at
> *open* — inside a `nonisolated` document read that cannot present UI, hence the
> locked state. `PasswordProvider` is deliberately unused: it is a synchronous
> callback invoked on the decoding thread, so prompting from it would block a
> background thread on a main-thread modal. Correctness is decided by CRC/HMAC, not
> by the check byte: measured, 15 of 4000 wrong passwords open the stream, so a
> check-byte verdict would accept a wrong password roughly 0.4% of the time.
> Persistence is opt-in and off by default, and follows cooViewer's vault design —
> one Keychain master key, an AES-GCM file, never write plaintext, never overwrite a
> vault that cannot be read — except that entries are keyed by path rather than
> inode, because every commit here replaces the inode.

### 5.3 ようこそウインドウ — 2026-09-15

`AppDelegate` が単一の `WelcomeWindowController` を保持する。内容領域は 720 × 440 pt、
中央配置、サイズ変更・最小化なし、閉じるボタンと Escape で閉じられる。
アプリアイコン、ようこそのタイトル、バージョン、左右同幅のドロップ領域、左下の起動時表示チェックを置く。
ドロップ領域は角丸・破線枠と薄い塗りで示し、受け入れ可能なドラッグではアクセント色の実線と 1.02 倍の拡大に切り替える。
「視差効果を減らす」が有効なら拡大のアニメーションを省く。色はライト・ダークに対応する意味色を使う。

| 状況 | 動作 |
|---|---|
| ファイル指定なし・文書なし・起動時表示オンで起動 | メインキューの次の処理でようこそを表示 |
| 既存のファイルパスを起動引数で指定 | 非同期で開く処理を予約し、ようこそは表示しない |
| 「-」で始まる起動引数の直後に、「/」を含まず実在もしない引数がある（`-ApplePersistenceIgnoreState YES` など） | オプションの値とみなして無視し、アラートを出さない。実在するファイルは開く。「/」を含む存在しないパスと、オプションの直後でない存在しない名前はエラーを表示する |
| LaunchServices が起動時に文書を登録済み | ようこそは表示しない |
| 関連付けから書庫を開く要求 | 表示設定にかかわらずようこそを表示せず、表示済みの場合も閉じる |
| 起動時表示オフで起動 | ようこそは表示しない |
| ウインドウがない状態で Dock をクリック | 起動時表示の設定にかかわらず表示し、通常の再オープン処理を抑止 |
| ウインドウが見えている状態で Dock をクリック | 通常の再オープン処理へ渡す |
| ウインドウ › ようこそKaitoFinderへ（⇧⌘1） | 同じようこそウインドウを再表示 |
| アーカイブのウインドウがメインになる | ようこそを閉じる。設定などのウインドウでは閉じない |
| 最後のアーカイブを閉じる | ようこそは自動で再表示しない |
| XCTest の起動 | 既存の環境変数ガードにより起動時表示しない |

「アーカイブを開く」はクリックで標準の開くパネルを出す。ドロップは全 URL が
`ArchiveBatchExtractionController.archiveContentTypes()` のいずれかに準拠するファイルのときだけ受け入れ、
各 URL を `NSDocumentController` で開く。フォルダ、非アーカイブ、その混在は強調せず拒否する。
「アーカイブを作成」はクリックで既存の新規作成へ進み、ファイル・フォルダのドロップは
圧縮サービスと同じ `ArchiveCreationController.createAndOpen` を使う。
保存パネルはようこそに付属するシートとなり、取り消した場合はようこそを残す。
マウス移動が 4 pt を超えた操作をクリックにせず、Space / Return / VoiceOver のプレスでも同じ操作を呼ぶ。
両領域は手形カーソル、フォーカスリング、見出しと説明によるアクセシビリティ情報を持つ。

`ArchiveShowsWelcomeAtLaunch`（既定 true）は `ArchivePreferencesStore` に保存し、
ようこそ左下の「KaitoFinderの起動時にこのウインドウを表示」と設定 › 一般の
「起動時にようこそウインドウを表示」を `didChange` で即時同期する。
追加の 8 文言を含め全 26 言語を収録し、固定サイズのようこそと設定 › 一般は両外観で描画監査する。
検証結果は [ようこそウインドウ検証](verification/2026-09-15-welcome.md) に記録する。

「最近使った項目を開く」は `RecentDocumentsMenu.xib` の標準 `recentDocuments` メニューを
ファイルメニューへ組み込み、履歴の更新・再オープン・消去を `NSDocumentController` に任せる。
通常の `NSMenu` に消去 action だけを置いても履歴は表示されない。
[履歴メニューの検証](verification/2026-09-17-recent-documents.md)では、メニューを実際に表示し、
生成された項目から文書を再オープンする回帰テストを記録している。

### 5.4 対応言語 — Wave D、2026-09-15

`Localizable.xcstrings` の全 292 キーと Finder の二つの Services メニューを、以下の 26 言語で提供する。
Wave D は 16 言語・4,672 訳を追加し、既存 10 言語の 2,920 訳とカタログのキー・メタデータは維持した。

| 区分 | 言語コードと名称 |
|---|---|
| 既存 | `en` 英語、`ja` 日本語、`de` ドイツ語、`fr` フランス語、`es` スペイン語、`it` イタリア語、`pt-BR` ポルトガル語（ブラジル）、`zh-Hans` 中国語（簡体字）、`zh-Hant` 中国語（繁体字）、`ko` 韓国語 |
| Wave D | `th` タイ語、`vi` ベトナム語、`id` インドネシア語、`ms` マレー語、`hi` ヒンディー語、`ru` ロシア語、`nl` オランダ語、`pl` ポーランド語、`tr` トルコ語、`sv` スウェーデン語、`da` デンマーク語、`nb` ノルウェー語（ブークモール）、`fi` フィンランド語、`uk` ウクライナ語、`cs` チェコ語、`pt-PT` ポルトガル語（ポルトガル） |

- 提供された Apple 用語集 `tier1-glossary.json` を基準とし、Archive Utility、Finder、AppKit の
  文脈と句読点に従う。用語集の `no` / `pt_PT` を、カタログ・lproj・`knownRegions` では
  `nb` / `pt-PT` に対応させる。`Archive` の動詞訳を名詞ラベルへそのまま流用しない。
- 用語集にない「別名で保存…」は AppKit `Document.loctable`、「圧縮」と「変更日」は
  Finder の言語別リソースを参照した。一部の未翻訳の Undo / Redo は Finder のメニュー訳を補う。
  ウェルカム文は用語集の文型を使い、Apple 内部の活用指定や書式マーカーは表示文字列に入れない。
- 名前の引用符は ru / uk / nb が `«…»`、pl が `„…”`、cs が `„…“`、sv / fi が `”…”`、
  nl が直線の `'…'`、他の追加言語は `“…”`。省略記号は語に続けて `…` を付ける。
  タイ語は文末の句点なし、ヒンディー語は `।`。欧州ポルトガル語は `palavra‑passe` の
  改行しないハイフンを維持する。警告文の整形はこれらの句点を重複させない。
- `LocalizationAcceptance.languages` は 26 言語で共通化し、文体・全訳の引数順序・Services・
  バンドル内リソース・設定の用語をテストする。設定、保存アクセサリ、パスワードシート、
  ようこそ、警告、進捗、ステータスバーの描画監査にも同じ一覧を使用する。
  ウインドウ幅を増やす前に、長いラベルと文字体系に応じた折り返し・行高を確認する。
- 未対応言語では英語にフォールバックする。切替手順は
  [手動検証 §8.1](manual-verification.md#81-言語)、実行結果と sandbox 制約は
  [Wave D 検証](verification/2026-09-15-languages.md)を参照。

### 5.5 対応形式の宣言 — 2026-09-16

`Info.plist` の `CFBundleDocumentTypes` は、KaitoKit が読む全形式を次の識別子で宣言する。
今回 StuffIt / StuffIt X / Zstandard を追加した。文書の role はすべて `Viewer`、
クラスは `ArchiveDocument`。実際の形式は KaitoKit が内容から判定し、これら三形式は
`ArchiveCapabilities` の共通経路で読み取り専用になる。

| 文書形式 | LSItemContentTypes | LSHandlerRank |
|---|---|---|
| ZIP | `public.zip-archive`、`com.winzip.zipx-archive` | Alternate |
| tar / tar.gz | `public.tar-archive`、`org.gnu.gnu-zip-tar-archive` | Alternate |
| gzip | `org.gnu.gnu-zip-archive` | Alternate |
| bzip2 | `public.bzip2-archive` | Alternate |
| XZ | `org.tukaani.xz-archive`、`org.tukaani.tar-xz-archive` | Alternate |
| LZMA | `org.tukaani.lzma-archive` | Default |
| UNIX compress | `public.z-archive` | Alternate |
| 7-Zip | `org.7-zip.7-zip-archive` | Default |
| RAR | `com.rarlab.rar-archive` | Default |
| LHA | `public.lha-archive` | Default |
| ISO 9660 | `public.iso-image` | Alternate |
| cpio | `public.cpio-archive` | Alternate |
| ar / deb | `com.shunnag.KaitoFinder.ar-archive`、`org.debian.deb-archive` | Default |
| xar | `com.apple.xar-archive` | Alternate |
| Installer Package | `com.apple.installer-package-archive` | Alternate |
| CAB | `com.microsoft.cab` | Default |
| RPM | `com.redhat.rpm-archive` | Default |
| StuffIt | `com.stuffit.archive.sit` | Default |
| StuffIt X | `com.stuffit.archive.sitx` | Default |
| Zstandard | `org.zstandard.zstd-archive` | Default |
| LZ4 | `com.shunnag.KaitoFinder.lz4-archive` | Default |
| Apple Disk Image | `com.apple.disk-image-udif` | Alternate |
| UDF | `com.shunnag.KaitoFinder.udf-image` | Alternate |
| WIM | `com.shunnag.KaitoFinder.wim-archive` | Default |
| Compound File | `com.shunnag.KaitoFinder.msi-archive`、`com.microsoft.msi-installer` | Default |
| CHM | `com.shunnag.KaitoFinder.chm-archive` | Default |
| ARJ | `com.shunnag.KaitoFinder.arj-archive`、`cx.c3.arj-archive` | Default |
| MacBinary | `com.apple.macbinary-archive` | Alternate |
| AppleSingle | `com.apple.applesingle-archive` | Alternate |
| BinHex | `com.apple.binhex-archive` | Alternate |
| lzip | `com.shunnag.KaitoFinder.lzip-archive` | Default |
| Brotli | `com.shunnag.KaitoFinder.brotli-archive` | Default |
| pbzx | `com.shunnag.KaitoFinder.pbzx-archive` | Default |

Archive Utility が開ける形式は Alternate、macOS に標準の開き手がない形式は Default とする。
ISO 9660 は Finder がマウントするので Alternate を維持し、Installer Package / xar も
Alternate とする。この方針を戻す場合は各文書型の `LSHandlerRank` を変更する。

The Unarchiver が export する `org.tukaani.tar-xz-archive`（`.txz`）、
`com.winzip.zipx-archive`（`.zipx`）、`org.debian.deb-archive`（`.deb`）は
既存の宣言型に準拠しないため、拡張子の関連付けで優先される環境でも Finder の
「このアプリケーションで開く」に出るよう、XZ / ZIP / ar の別識別子として追加した。
未インストールの環境でも意味を持つよう、三識別子を `public.data` / `public.archive` に
準拠する imported type として、それぞれの拡張子とともに宣言する。
既存 import の `txz` / `zipx` / `deb` はフォールバックとして残す。
Zstandard も同じ準拠先で import し、`zst` / `tzst` を登録する（`.tar.zst` は `zst` で対応）。
StuffIt は CoreTypes の識別子を参照し、`sit` / `sea`、`sitx` の import も明記する。
`.tbz2` / `.tbz`、`.jar`、`.cbz` は既存型への準拠で対応するため変更しない。

開発用 Mac で Release ビルドを `lsregister -f` により登録した後、拡張子ごとに
KaitoFinder が開き手の候補に出るかを実測した。識別子・候補・既定アプリの表と CAB の
識別子修正は [LaunchServices の実測記録](verification/2026-09-16-document-types.md)を参照。
オーケストレータは CAB 修正後に Release を再ビルドして `lsregister -f` で再登録し、開発用 Mac で `.cab` → `com.microsoft.cab` の開き手 6 アプリに KaitoFinder が含まれ、既定アプリも KaitoFinder であることを確認した（`.zst` / `.sit` / `.deb` は変化なし）。

関連付けには macOS 側の制約がある。`.pkg` の識別子は CoreTypes で `apple-internal` のため、
宣言が登録されても「このアプリケーションで開く」にはインストーラだけが出る。
宣言は維持し、「ファイル > 開く…」または Dock のアイコンへのドラッグで開く。
`.taz`（tar.Z）は動的な型に解決され、import の拡張子一覧でシステム型 `public.z-archive` の
`z` / `Z` を拡張できないため、「ファイル > 開く…」から開く。
`.001` / `.zNN` / `.zxNN` の分割ボリュームと `.exe` の自己解凍アーカイブも関連付けの対象外とする。
分割巻はアプリ内の「開く…」「アーカイブを展開…」とドロップの判定で
`ArchiveVolumeSet.parse(fileName:)` を併用する。`ArchiveDocumentController` は起動時に
最初の文書 controller として生成し、通常の型に文書クラスがない分割巻だけを内部型
`com.shunnag.KaitoFinder.split-volume` で開く。この型は `public.data` / `public.archive` に
準拠する exported type で、Viewer / `LSHandlerRank = None` とし、拡張子タグを宣言しない。
Finder / LaunchServices の実ファイルの関連付けは増やさない。途中の番号付き巻は同じ桁幅の
先頭巻（桁が増えた名前では `.001` も探す）、`.zNN` / `.zxNN` は最終 `.zip` / `.zipx` に
入口を揃えてから開き、同じ文書と最近使った項目を共有する。入口が lstat で存在しなければ
同じ stem の未解決 journal があれば回復を提案し、それもなければ元の URL を渡す。
一括展開も同じ入口を使う。即時モードの番号付き分割は上記 M6 の条件で編集し、ZIP 本来の分割セットの変更拒否は維持する。

展開サービスの `NSSendFileTypes` は全 `LSItemContentTypes` の集合と一致させる。
内部の分割巻型も集合に含めるが、その型を持つ実ファイルがないので Finder のサービス対象は増えない。
`archiveContentTypes()` も全宣言を参照し、パネルの delegate とドロップ判定が分割巻の名前を補う。
「開く…」と一括展開のパネルは content type による絞り込みを外し、delegate がフォルダへの移動と
宣言型に準拠するアーカイブ・分割巻を有効にする。選択確定時はそれ以外を標準エラーで拒否する。
拒否・変換の形式名は `Model/Listing/ArchiveFormatName.swift` の `ArchiveFormat.displayName` で統一し、
圧縮 tar の magic による名前と既存の tar / 7z / SFX ZIP の扱いは維持する。
Finder の登録・ダブルクリックの実機確認は [手動検証 §13](manual-verification.md#13-finder-のこのアプリケーションで開く)を参照。

2026-09-22: KaitoKit 0.8.0 の新形式 12 件を表と文書型に追加した（使用 checkout は
0.8.1 のレビュー修正込み）。DMG は DiskImageMounter、UDF は Finder、MacBinary / AppleSingle /
BinHex は Archive Utility の開き手を尊重して Alternate とする。これら旧 Mac 形式と DMG は
CoreTypes の識別子を参照し、追加の import は作らない。`.bin` も既存 CoreTypes 宣言の範囲で扱う。
自前 import は UDF (`udf`)、WIM (`wim` / `swm`)、Compound File (`msi`)、CHM (`chm`)、
ARJ (`arj`)、lzip (`lz`)、Brotli (`br` / `tbr`)、pbzx (`pbzx`) の 8 件で、
`public.data` / `public.archive` に準拠する。`.doc` / `.xls` / `.ppt` / `.msg` と拡張子のない
pbzx Payload は関連付けない。`tlz` は従来の LZMA import を維持し、内容の署名で判定する。

展開サービスも同じ全識別子へ更新した。パネルとようこその判定は既存の共有実装から追従する。
新形式は読み取り専用、圧縮 tar の編集拒否は `tar.lz` / `tar.br` の外側の名前を表示する。
一覧だけで読めないと分かる項目はプレビュー・オープンを拒否し、stream 内の制限は読み取り時に報告する。

表示用 reader は `ReaderOptions.kaitoFinder` で `appleDoublePolicy: .expose` を指定する。
既定の `.merge` による sidecar 除去・resource fork 擬似項目化・index の詰め直しを避け、
GyoshukuKit の削除 index と編集能力の entry 数照合を一致させる。Finder 製 ZIP の一覧は
0.1.0 と同じに保つ。[今回の検証記録](verification/2026-09-22-kaitokit-0.8.0.md)を参照。

2026-09-22 追補: オーケストレータが export した 0.2.0 の app を引数付きで起動したところ、
`.arj` / `.msi` は `NSDocumentController` の型不一致で開けなかった。この Mac では他アプリの
exported 型 `cx.c3.arj-archive` / `com.microsoft.msi-installer` が自前の imported 型より優先され、
既存の `LSItemContentTypes` のどれにも一致・準拠しないためである。`.txz` / `.zipx` / `.deb` と
同じ方式で、ARJ / Compound File の別識別子として追加する。自前識別子は残し、追加した二識別子も
`public.data` / `public.archive` に準拠する imported type として `arj` / `msi` とともに宣言する。
これにより、他アプリが未インストールの環境でも識別子が意味を持つ。説明はそれぞれ ARJ / Compound File、
文書型の数は 33 件を維持し、展開サービスも全 39 識別子へ揃える。
この Mac で動的な型に解決される `udf` / `wim` / `swm` / `chm` / `lz` / `br` / `tbr` / `pbzx` の宣言は変更しない。


## 6. 取り出しと取り込み

### 6.1 実測で決まったこと

`Documentation/verification/2026-09-09-pasteboard-promise.md` に記録した実測で、
copy & paste の設計は確定した。

- `NSFilePromiseReceiver.receivePromisedFiles` は **drag 操作中しか呼べない**。
  外から呼ぶと AppKit が `NSInternalInconsistencyException` で拒否する。
  つまり paste の受け側は原理的に promise を受け取れない。
- `.fileURL` の遅延供給は動くが、**reader が居なくても書いた直後に引かれる**。
  遅延を前提にした設計は成立しない。

### 6.2 drag out — file promise

`NSFilePromiseProvider`。`outlineView(_:pasteboardWriterForItem:)` で選択行ごとに
一つ返し、`setDraggingSourceOperationMask(.copy, forLocal: false)` を必ず呼ぶ
(これが無いと Finder への drag が黙って何も起きない)。`.copy` だけを出す。

- **フォルダは 1 個の provider** にする(`fileType = UTType.folder.identifier`)。
  KaitoKit の hard link は「同じ reader で、同じ出力 root へ、先に本体を展開」が
  条件で、root を変えると provenance が消える。部分木を N 個の promise に割ると
  この条件を満たせない。
- delegate は `@MainActor`、ただし `writePromiseTo` は **`nonisolated`**
  (ヘッダの `NS_SWIFT_NONISOLATED`)。main actor の状態に触らない。必要な物は
  4.2 の Sendable payload として promise 作成時に確定させ、書き込み中は
  `reopen()` した専用 reader を使う。completion handler は全経路で必ず一度呼ぶ。
- `NSFilePromiseProvider.delegate` は **weak** で、`writePromiseTo` は drag が
  終わってから発火する。provider と delegate を drag session をキーに保持し、
  書き込み完了後に解放する。**受け取られなかった場合の解放経路**も用意する
  (drag session 終了 + 猶予で掃く)。さもないと fd ごと漏れる。
- `operationQueue(for:)` を必ず実装する。既定は **main queue** なので、
  実装しないと main thread で展開される。書き出しは promise の queue では行わず、一回の drag で共有する
  `ArchivePromiseExtractionQueue` に渡す。

一回の drag の行は並列に書き出す。どの行を、どの順番で、どの worker に、いくつの thread で始めるかは値型の `ArchivePromiseSchedule` が決め、
`ArchivePromiseExtractionQueue` は行の分類と書き出しだけを行う。
worker は reader を一つずつ持ち、版が同じ間は次の行へ引き継ぐ。保存前の変更がある文書では、行ごとに開く。

- 同時に使う thread の合計は、電力の設定を反映した自動の圧縮並列数（`ArchiveExecutionPolicy.promiseThreads`）を超えない。展開の辞書上限を
  1 GiB より大きくしたときは、物理メモリをその上限で割った数までにする。圧縮の並列数の設定には従わない。
- 同じ solid group の行は書庫順に一つずつ流し、同じ worker に戻す。遅れて届いた行も同じ。新しい group は、受け持つ group の一番少ない worker に渡す。
- 並列に書けるフォルダ（64 ファイル・8 MiB 以上など、drag でない展開と同じ条件）は、書庫の順番によらず小さい行より先に始める。行の thread の数は
  始めた後には増やせず、小さい行を先に始めると、大きいフォルダが残りのわずかな thread で最後まで書くことになるためである。
  thread は、一緒に書ける小さい行に一つずつ（多くても半分まで）残し、並んだフォルダで等分する。
  書き出し中の小さい行が終われば分け前に届くフォルダがある間は、小さい行に次の thread を渡さない。
- 待っている小さい行は、同じ条件を待つものどうしで一つの列にまとめ、列の先頭だけを調べる。行が一つ終わるたびに待っている行を
  すべて調べると、数千行の drag が遅くなる。
- AppKit は行ごとに別々に要求するので、10 ms 分をまとめてから順番を決める。書き出しは thread を長く塞ぐため、
  Swift concurrency の共有の thread ではなく GCD の thread で行う。

そのため行の完了の順番は書庫順にならない。所要時間と CPU 時間は[リファクタリングの検証記録](verification/2026-12-30-refactoring.md#多数の項目の-drag)に置く。
フォルダの選択を解決する索引は `ArchiveSession` が一覧の世代ごとに一度だけ作り、行ごとには作らない。

### 6.3 copy out — 明示的な展開

promise は使えないので、⌘C で temp へ**展開してから**実 file URL を pasteboard へ
置く。遅延を装わない。サイズが閾値を超えるときは進捗シートを出し、
取り消せるようにする。展開先はアプリ専用の temp サブディレクトリで、
起動時に background task で掃く(pasteboard はアプリより長生きしうる)。UI の起動は待たせない。
一時領域名にプロセス固有の UUID prefix を付け、今回の起動後に作った領域は掃除から除外する。

> Launch cleanup runs in a detached background task without delaying the UI. A
> per-process UUID prefix excludes newly created temporary directories from the
> sweep, preventing cleanup from racing new copy or preview requests.

### 6.4 drop in / paste in

- `NSFilePromiseReceiver.readableDraggedTypes` + `.fileURL` を registerForDraggedTypes。
  **`NSFilePromiseReceiver` を `NSURL` より先に**見る(promise の方が高精度)。
  これで Photos や Mail からの drag も受かる。
- drop 先はツリーの**そのフォルダ**。`setDropItem(_:dropChildIndex:
  NSOutlineViewDropOnItemIndex)` で folder 行そのものを狙う。
- paste の可否判定に `readObjects` を投機的に呼ばない。`pb.types` か
  `canReadObject(forClasses:options:)` を使う(pasteboard privacy 対策)。
- `ArchiveTabSpringLoading` がタブ上の静止による切り替えを扱う。`NSOutlineView` は drag 中にフォルダを自動展開する。

> **Moving items out and in.** The empirical spike settled copy & paste:
> `receivePromisedFiles` is refused by AppKit outside a drag operation, so no
> paste destination can receive a promise, and a "lazy" `.fileURL` provider is
> pulled by the system the instant it is written. Therefore drag-out uses
> `NSFilePromiseProvider` — one provider per selected row, a whole folder as a
> single directory promise (forced by KaitoKit's hard-link provenance rules), a
> `nonisolated` write method, providers retained past the drag with a sweep for
> promises that are never called in, and an explicit background
> `operationQueue(for:)` because the default is the main queue. Copy-out instead
> extracts explicitly into an app-owned temp directory and puts real file URLs on
> the pasteboard, with a progress sheet above a size threshold. Drops accept
> `NSFilePromiseReceiver` in preference to `NSURL`, target the folder row under
> the cursor, and never probe the pasteboard speculatively.

## 7. 書き込み(GyoshukuKit / 凝縮Kit)

### 7.1 方針

**純 Swift で書く。** システムの libarchive は `archive_write_set_format_zip` /
`_7zip` などを実際に export しており dlopen で解決もできるが、SDK に
`archive.h` が無い(実測)。ヘッダの無いシステムライブラリに prototype を
手書きして依存するのは、KaitoKit から引き継ぐ「外部依存なし・OS 同梱
ライブラリをサポートされた形でだけ使う」という GyoshukuKit の性格と合わない。さらに libarchive には
**in-place update が無い**ので、書庫内編集という中核機能のためにどのみち
自前の updater が要る。二つの writer が同じ ZIP を別々の作法で書く方が危険。

圧縮は zlib(`deflateInit2_`、raw deflate は windowBits `-15`)。実測で Apple の
Compression framework は `COMPRESSION_ZLIB` が zlib level 5 相当に固定され、
level を選べない。既定は Info-ZIP と同じ **level 6**、設定で変更可。

### 7.2 ZIP(第一段)

- `version made by = (3 << 8) | 63`。host 3 (UNIX) でないと POSIX mode と
  symlink が尊重されない。
- 新規 entry は常に general purpose **bit 11** を立てて UTF-8 名を書く。
  NFC へ正規化する。既存の CP932 書庫を更新するときは、既存 entry の名前バイトと
  flag を**そのまま**運ぶ(混在は正当)。
- data descriptor は**書かない**(seek して local header を patch する)。ただし
  **読む側は必須**。ditto、つまり Finder の「圧縮」は deflate entry すべてに
  bit 3 を立てる。descriptor の位置は central directory の compressed size から
  算術で求め、`0x08074b50` を走査して探さない。
- external attributes は `(unixMode << 16) | dosByte`。ディレクトリには
  MS-DOS 0x10 も立てる。symlink は stored entry として target path を格納し、
  上位 16 bit を `0xA1ED`。追加時は `stat` ではなく **`lstat`**。
- extra field 0x5455 は local 9 byte / central 5 byte で**長さが違う**。
- ZIP64 は sentinel をフィールドごとに判定する。local header の 0x0001 は
  **常に両サイズを載せ、offset は載せない**(APPNOTE 4.5.3)。
- ZIP 暗号化は AES-256 を既定にし、ZipCrypto は「互換性優先、安全性は低い」と表示する。
  CTR は CommonCrypto の AES-ECB + 手動 little-endian counter(CommonCrypto の
  CTR は BE のみ)。KaitoKit の `WinZipAES.swift` の逆をやる。salt は entry ごとに
  新しい乱数。

### 7.3 更新アルゴリズム

1. 同一ボリュームの `.itemReplacementDirectory` へ書庫を **APFS clone** する
   (実測 300 MB で 0.002 s、サイズ非依存)。
2. clone を書き換える。追加は末尾の central directory を上書きして local record を
   足し、生き残る entry は **local record 全体をバイト列で**運ぶ。
3. central directory は**全部作り直す**。offset が 0xFFFFFFFF を跨ぐと 0x0001 が
   増えて CD が伸びるため、offset の部分修正では閉じない。
4. `FileManager.replaceItemAt` で差し替える。**直後に POSIX permission を
   復元する**(実測:replacement 側の mode が勝つ)。`replaceItemAt` は Finder tag
   と xattr と作成日は保つが `com.apple.quarantine` は落とす。
5. reader は捨てて `ArchiveReader.open(url:)` で**開き直す**。`reopen()` は
   置き換え前の inode を掴んだままなので使わない。

改名は、新旧の名前バイト長が違えば全書き直し。同じなら local と central の
両方を in-place で patch する。

### 7.4 tar 以降

- **tar**:bsdtar に合わせた restricted pax。ustar で表せない値のときだけ
  typeflag `x` を出す。数値あふれは pax record を真とし、ustar 側は base-256。
  macOS metadata(`SCHILY.xattr` pax record、および経路によっては `._`
  AppleDouble member)は**既定で書かない** —— Apple の bsdtar は既定で書き、
  それが Mac 製書庫が Windows で嫌われる主因。実測(2026-09-10): xattr を
  二つ付けた 5 byte のファイル一つを `bsdtar -cf` で固めると 4608 byte、
  `--no-mac-metadata --no-xattrs` を付けると 2560 byte になり、
  `SCHILY.xattr` が 2 箇所現れる。なおこの経路で出るのは pax record の方で、
  `._` member は現れない。
  uid/gid は既定 0、uname/gname は空。
- **gzip / bzip2 / xz**:gzip は zlib windowBits 15+16 と `deflateSetHeader`。
  bzip2 は既存の `CBzip2` systemLibrary をそのまま使う。xz は当面
  `COMPRESSION_LZMA`(実測で `xz -t` を通る本物の container、ただし check なし・
  level 6 固定・単一 block)。zstd は macOS に無いので対象外。
- **7z**:Apple の Compression framework が出す `.xz` から **LZMA2 payload を
  そのまま抜き出して** 7z の coder として使えることが実測で分かっている
  (props 0x16、終端 0x00 込み)。LZMA encoder を書かずに non-solid の 7z writer を構成する。AES-256 とファイル名の暗号化も選択できる。比率は 7-Zip 本家に劣る。
- **LHA**:`-lh5-` を書く。member が独立(`solidGroup == -1`)なので更新は素直。
- **書けない形式**:RAR は license が明示的に禁じている
  (「cannot be used to develop RAR (WinRAR) compatible archiver」)。CAB / RPM /
  ISO / xar も書かない。drop されたら**最初から read-only と分かる UI**にし、
  「この .rar は変更できません。中身と新しいファイルで archive.7z を作りますか?」
  という**変換**を逃げ道として出す。

### 7.5 SFX は作らない

Windows のアーカイバでは定番だが、macOS では成立しない。data を追記した Mach-O は
正しく署名できず、ad-hoc 署名の実行ファイルは Gatekeeper に拒否され、quarantine が
付けば Apple Silicon では SIGKILL される。作っても相手の Mac で動かない。
代わりに `hdiutil` の `.dmg` を macOS 版の等価物として置く。SFX の**読み取り**は
KaitoKit が既に対応しており、これは残す。

> **Writing.** Written in pure Swift. The system libarchive does export
> `archive_write_set_format_zip`/`_7zip` and resolves under dlopen, but the SDK
> ships no `archive.h` (measured), and hand-declaring prototypes against a
> header-less system library contradicts KaitoKit's zero-dependency character —
> and libarchive has no in-place update, so a hand-written updater is needed for
> in-archive editing regardless; two writers emitting the same ZIP by different
> conventions is the worse risk. Compression uses zlib directly, because Apple's
> Compression framework is measurably locked to zlib level 5. The ZIP section
> records the field-level decisions (UNIX host byte, always bit 11 with NFC
> names, never writing data descriptors but always parsing them because ditto
> emits them, `lstat` not `stat`, per-field ZIP64 sentinels, AES-256 by default).
> Updates clone the archive with APFS, rewrite the central directory wholesale,
> commit with `replaceItemAt`, restore POSIX permissions afterwards because the
> replacement's mode wins, and reopen the reader from scratch because `reopen()`
> would keep reading the replaced inode. tar follows bsdtar's restricted pax but
> deliberately omits macOS metadata by default. 7z becomes feasible without
> writing an LZMA encoder by lifting the LZMA2 payload out of Compression
> framework `.xz` output. RAR is never written — its license forbids it. SFX
> creation is dropped outright: an appended-data Mach-O cannot be validly signed,
> so a created SFX would not run on the recipient's Mac.

### 7.6 取り消し(undo)モデル — 決定(2026-09-10)

M3(書庫内の削除・改名)には取り消しが要る。Finder にはファイル操作の undo があり、
Finder を名乗る以上期待される。一方 `NSDocument` の編集機構は止めてあるので Cmd-Z が無い。
実測(`Documentation/verification/2026-09-10-undo-model.md`)の上で以下に決めた。

**単一ファイルの即時モードの単位は書庫ファイルそのもの。** `commit()` は必ず inode を差し替えるので、
編集前のファイルが自然な undo 単位になる。当初案の `NSFileVersion` は
ファイル全体を複製するため 4 GiB 級の書庫で破綻し、entry model 上の undo stack は
削除された byte を持たないので rename にしか使えない。即時モードではどちらも採らない。
保存前モードでは基底の byte が原本に残るため、値型 `ArchivePendingChanges` の入れ替えが正しい undo になる。
既存の grouping helper を通して登録し、Undo / Redo はディスクへ書かない。成功した Save の後は
基底 index が変わるので履歴を消す。

**退避は `clonefile(2)`、置き場所は同一ボリュームの temp。**
`replaceItemAt` の直前に、原本を `.itemReplacementDirectory` 配下の undo slot へ
clone する。実測で 1 GiB が **0.2 ms・空き容量の減少 0 MiB**。実コストは編集で
分岐した extent だけ。`backupItemName` + `.withoutDeletingBackupItem` は
コピー無しで同じ効果を出せるように見えるが、**退避物が原本と同じディレクトリに
生える**ことを実測で確認したので採らない(ユーザーの書庫の隣に `~` ファイルが
見え、クラッシュすれば残置される)。temp に置けば残骸は OS が回収する。

**undo は同じ commit 経路の逆再生。** `replaceItemAt(原本, withItemAt: slot)` の後、
`ArchiveSession.reloadAfterMutation()` を通す。世代が上がり、reader が URL から
開き直され、capabilities と quarantine が読み直される — 通常の commit と同一の経路で、
既に検証済みの mode 復元と quarantine 復元をそのまま再利用する。redo は対称に、
undo の直前に現状態を clone してから戻す。

**stack は有界、document 単位、セッション限り。** 件数(10)と退避総 byte の両方で
上限を持ち、古いものから捨てる。document を閉じたら全部消す(Quick Look の
後始末と同じ `@concurrent` 経路)。Finder の undo もアプリ終了を跨がない。

**即時モードだけ dirty 状態を抑制する。** `NSUndoManager` に登録すると `NSDocument` が
`updateChangeCount` を呼び、実測で `isDocumentEdited` が true になる。即時モードは
`writableTypes` が空 — commit は即ディスクに落ちるので「未保存」という状態が
存在しない — なので、dirty になると閉じる際に**満たせない「保存しますか？」**が出る。
即時モードの `updateChangeCount(_:)` だけを no-op にする。保存前モードは super を呼び、
通常の保存確認に従う。即時モードでは実測で dirty は立たず、
`canUndo` / `canRedo` / メニュー項目名(「取り消す — 削除」)は生きたままになる。

**clone できない書庫は undo を持てない。** 非 APFS ボリューム(exFAT の USB、SMB 共有)
では `clonefile` が ENOTSUP を返す。その場合は undo slot を作らず、
**commit の前に**「この操作は取り消せません」と明示して確認を取る。
黙って全体コピーに落として 4 GiB を焼くことはしない。

UI 層でこれに伴って決めておくこと:

1. **undo / redo でも世代を上げ、Quick Look の cache を捨てる。** commit 後と同じ罠で、
   `reloadAfterMutation()` を通す限り自動的に満たされるが、テストで固定する。
2. **ディレクトリの削除は子孫を巻き込む。** 仮想フォルダの削除は複数 entry の削除であり、
   実在するディレクトリ entry の削除も子孫を道連れにしないと孤児が残る。
3. **改名の検証は UI 側でも先に行う。** GyoshukuKit が弾くもの(衝突、`..`、絶対パス、NUL)は
   ライブラリを呼ぶ前に UI で弾き、「commit してから拒否された」ではなく
   検証メッセージを見せる。

> **Undo.** For single-file immediate edits, the unit of undo is the archive file itself, because every commit
> replaces the inode anyway. Both originally-surveyed options were dropped:
> `NSFileVersion` copies the whole file into `.DocumentRevisions-V100`, which is a
> disk bomb for the >4 GiB archives we already know exist, and an in-memory entry
> stack cannot undo a deletion because it does not hold the deleted bytes. Instead
> the pre-edit archive is `clonefile`d into a same-volume temp slot immediately
> before `replaceItemAt` — measured at 0.2 ms and **zero** disk for 1 GiB, since
> APFS shares the unchanged extents. `backupItemName` was rejected on measurement:
> it puts the retained file **next to the user's archive**, where it is visible in
> Finder and survives a crash. Undo replays the same commit path in reverse and
> goes through `reloadAfterMutation()`, so it reuses the already-verified mode and
> quarantine restoration. The stack is bounded by count and bytes, per document,
> and dies with it. Registering with `NSUndoManager` gives real Cmd-Z and Edit-menu
> titles, but it also makes `NSDocument` mark itself edited — measured — which
> would raise an unsatisfiable save prompt on a document whose `writableTypes` is
> empty, so immediate mode overrides `updateChangeCount` to a no-op. Deferred mode preserves normal dirty tracking. On a non-APFS volume
> there is no slot, and the user is told the operation is irreversible *before* it
> commits rather than being charged a 4 GiB copy silently.

### 7.7 全面書き直しによる更新 — 決定(2026-09-14)

ZIP だけが在位更新(`ArchiveUpdater`:生き残る record を byte のまま運び、
中央ディレクトリを作り直す)を持つ。tar / 7z / LHA にも同じ在位更新を書くのは、
形式ごとに「生 record の範囲」を KaitoKit から引き出す改造が要り、solid 7z では
そもそも成立しない。代わりに **全面書き直し**を一つ書く:

- `GyoshukuKit.ArchiveRewriter` — KaitoKit が読める**どの形式**の書庫でも
  開き、削除・改名・追加を予約し、`commit()` で生き残る entry を全部
  `ArchiveWriter` へ流して、書ける形式(`.zip/.tar/.tarGzip/.sevenZip/.lha`)の
  新しい書庫を作る。`output` を与えれば原本を触らず別ファイルへ書く(= **形式変換**)。
  与えなければ原本を atomic に置き換える(= **更新**)。
- `ArchiveUpdater` と同じ面(`ArchiveEditing`)を持たせ、KaitoFinder の公開境界
  `publish` は形式で実装を選ぶだけにする。取り消しは同じ `willPublish` で
  clonefile の slot を取るので、そのまま効く。
- **代償を隠さない**:触っていない entry も再符号化される(`-lh7-` は `-lh5-` に、
  solid 7z は non-solid になる)。既知のパスワードとファイル名の暗号化設定は引き継ぐ。所要時間は
  変更量でなく書庫の大きさに比例する。KaitoFinder は capability に
  `.rewrite` を持たせ、通知欄に「編集すると書庫全体を再圧縮します」と出し、
  変換時は保存パネルで出力の暗号化設定を選べる(§7.9)。
- 生き残る entry は index 昇順に一つの reader から読む。KaitoKit は solid 群の
  decoder を連続した `stream()` 呼び出しの間で保持する(7z は folder ごとの
  coordinator、RAR は `solidState`)ので、この順なら solid 群を一度しか復号しない。
- `.tgz` は KaitoKit が `format == .tar` と報告し、外側の gzip を区別しない
  (実測 2026-09-14)。KaitoFinder が先頭 magic を嗅ぎ、`1f 8b` なら `.tarGzip`、
  なしなら `.tar`、bzip2 / xz なら読み取り専用(変換で逃がす)にする。

### 7.8 表示用の隠しファイルと保存操作 — 2026-09-15

- 隠し項目の表示は **完全なツリーに対する view filter** とする。末尾の名前が `.` で
  始まる項目、`__MACOSX` とその子孫を、検索と組み合わせて表示から除く。
  表示メニューの ⇧⌘. と設定 › 一般は同じ `ArchiveShowsHiddenFiles` を保存し、
  `didChange` で全ウインドウに反映する。既定は非表示。フォルダの展開状態は保持する。
  ステータスバーは表示対象の件数を数え、検索時だけ「絞り込み件数/表示対象の総数」にする。
- 編集では常に **完全な root** を使う。表示から消えた `.gitignore` との名前衝突を
  見逃さず、フォルダの削除・移動・改名や展開・ドラッグアウトで隠し子孫を落とさない。
  表示フィルターで元の node や `children` を縮めない。
- 追加時の除外は別の設定。`.DS_Store` の除外は既定で有効、隠し項目全体の除外は
  既定で無効。`ArchiveImportPlan.Options` を、文書のスレッド安全な設定スナップショットと
  作成 plan から渡す。最上位の選択と再帰列挙の両方に適用し、展開や既存項目の変換には適用しない。
  macOS の Foundation `contentsOfDirectory(at:)` は AppleDouble (`._*`) を列挙しないため、列挙経由の追加には除外設定に関係なく含まれない。
- 共通の保存パネルに圧縮レベルを置く。ZIP は「圧縮しない」(stored)、速い(1)、標準(6)、
  高い(8)、最高(9)。tar.gz / tar.bz2 は 1/6/8/9、tar.xz / 7z / LHA は標準で固定、tar は非圧縮のため
  レベルを変更できない。設定値に最も近い段階から開始し、同距離なら高い方を選ぶ。
  形式を変えるとその形式の設定から選び直す。レベルの選択は今回だけに適用する。
- ファイル › 別名で保存…(⇧⌘S) は、`ArchiveCreationTransaction` で新しい保存先へ変換し、
  保存前モードでは削除→循環を一時名で断った改名→任意パスへの追加・新規フォルダを同じ replay plan で反映する。
  保存前に全 replay の占有と基底の件数・名前・世代、staging の stamp を検証する。
  ZIP の通常 Save は Updater、書き直し形式と暗号化変更は Rewriter により一作業コピー・一公開とする。
  空に畳み込める計画は公開しない。出力の新しい鍵は公開成功後にだけ採用する。
  完了後に同じ文書の `fileURL`・型・session・capabilities・identity を更新する。
  Quick Look、実体化、サムネイルと旧 undo 履歴を破棄し、空の undo stack を用意する。
  保存前モードでは予約・staging・変更数も消す。最近使った項目にも登録する。元ファイルは変更せず、同一ファイル(path / symlink / hard link)
  への保存は拒否する。読み取り専用形式からも利用できる。暗号化された入力は既知の鍵を保存パネルの両欄へ
  入れ、暗号化を初期選択する。出力の鍵で新しい session を開く。ドロップによる変換は従来どおり別の文書を開く。
- 未対応言語の fallback は `Info.plist` の `CFBundleDevelopmentRegion = en` で指定する。
  プロジェクトの開発言語とカタログの sourceLanguage は `ja` のままとする。

### 7.9 パスワードの設定・変更・削除 — 2026-09-15

- 新規アーカイブ(⌘N)、Finder の圧縮サービス、ドロップからの形式変換、別名で保存は
  `ArchiveSavePanel` の同じ暗号化行を使う。既定はオフ、ZIP は AES-256、7z のファイル名暗号化はオフ。
  ZIP は ZipCrypto も選べる。tar（圧縮 tar を含む）/ LHA は暗号化できず、チェックボックスを無効にして理由を示す。
  形式を切り替えても両パスワード欄の値は保ち、出力形式で有効な設定だけを `WriterOptions` へ渡す。
  `NSOpenSavePanelDelegate.panel(_:validate:)` が空欄と不一致を拒否し、保存パネルを開いたままにする。
- ファイルメニューの「別名で保存…」の直後に「パスワードを設定…」「パスワードを変更…」
  「パスワードを削除」を常に表示する。ZIP / 7z の開いた編集可能な文書だけが対象。
  設定は暗号化項目がないとき、変更・削除は暗号化項目があり鍵が既知のとき有効。ロック中・処理中は無効。
  RAR 等や tar / LHA は形式変換を案内するツールチップを出す。
- 設定・変更シートは `ArchivePasswordPrompt` とアクセサリのレイアウト規則を共有する。
  変更では古い鍵を再入力させない。空欄・不一致をインラインで表示し、確定ボタンを無効にする。
  削除は対象名と、暗号化せず書き直す説明を含む確認シートを出す。
- 三操作とも `ArchiveDocument.updatePassword` → `ArchiveSession.updatePassword` →
  `ArchiveImportTransaction.publish(mode: .rewrite(format))` を通る。mutate は空で、`commit()` が
  全項目を読み直す。入力の復号鍵は `password`、出力の鍵は `options.password` として分離する。
  削除は出力の鍵を nil にする。identity 照合、取消し、属性・quarantine の保持、進捗は通常編集と共通。
  鍵の採用・capabilities の再計算・一覧の再読込は公開成功後に行う。
- 通常編集は鍵が既知なら許可する。ZIP は `.inPlace` で既存 record を保持し、追加項目に同じ鍵を使う。
  既存の暗号化項目がすべて ZipCrypto なら追加も ZipCrypto、それ以外は AES-256。
  7z は `.rewrite(.sevenZip)` で同じ鍵とファイル名の保護を維持する。KaitoKit の entry metadata に
  header 暗号化フラグはないため、パスワードなしで一覧を開けるかを検査する。
  鍵が不明なら「暗号化されたアーカイブを変更するにはパスワードが必要です。」で拒否する。
  誤った既知の候補でも書き込まないよう、編集前に CRC / HMAC まで検証する。
- `writerOptions` のクロージャは従来の preferences snapshot を基礎とし、session が公開時に鍵を重ねる。
  worker は UserDefaults を読まない。平文入力への通常編集は平文を維持する。
- Undo スロットは clonefile の原本に対応する鍵・方式・header 設定をメモリ内に持つ。
  Undo / Redo は byte と鍵を一緒に入れ替え、7z の header も再び開ける状態にする。
  設定・変更・削除は専用の取り消し名を使う。パスワードは診断文やスナップショットに含めず、
  文書を閉じると session と履歴を破棄する。変更時は旧来の記憶済み鍵を除き、新しい鍵を自動保存しない。
- 保存パネルと全三シートは 26 言語で描画・`UISnapshot.overflowViolations` の対象とする。
  保存パネルでは形式・レベル・パスワードのラベル列を共有する。ZIP / 7z のパスワード欄は
  暗号化がオンのときだけ表示する。On / Off は保存パネルのコンテンツビューの
  `NSView.displayLink` を時計にし、描画コールバックを抜けてから main queue でサイズを反映する。
  0.24 秒の ease-in/ease-out を目標に高さと透明度を更新する。XPC ホストと実パネルに反映済みの
  高さから 8 pt より先へ要求を進めず、反映が遅れた場合は完了まで更新を続ける。
  透明度も反映する高さに合わせ、時刻だけで先に入力欄を消さない。途中の高さは整数ポイントに揃え、
  シートでは増分を偶数ポイントにして中央の丸めによる往復を防ぐ。終点は自然な高さに合わせる。
  `fittingSize` は現在要求している高さを返し、最終サイズの計測中に先にパネルを伸縮させない。
  アクセサリの原点は AppKit に任せる。フォームの上端は、XPC ホストの遅れて届く `bounds` ではなく、
  実際の `NSSavePanel.frame` とアクセサリ以外の高さから計算する。
  `NSWindow.didResizeNotification` でも即座に配置を更新し、内側の位置にはアニメーションを付けない。
  アクセサリ自身は要求中の高さでクリップせず、保存パネルのホストに表示範囲の切り取りを任せる。
  これにより、縮小要求が実ウインドウより先に反映された瞬間にも先頭行を欠けさせない。
  一覧を開いたパネルはアクセサリの縮小分を一覧へ割り当てるため、パネル自体の高さも合わせて更新する。
  この場合は、パネルの表示領域を先に更新してからアクセサリのサイズを反映する。
  同期再描画は強制せず、ウインドウを画面内に収める。画面の高さを超える場合は即時に切り替え、
  一覧の領域調整を標準パネルに任せる。
  一覧の開閉と手動リサイズの開始時は、進行中の切り替えを確定して基準の高さを測り直せる状態にする。
  連続操作では現在の高さから再開する。世代番号で古い描画更新とキュー内の処理を無効にし、
  再表示・再フォーカスを防ぐ。「視差効果を減らす」が有効なら即時に切り替える。
  保存待ちの終了と解放時には display link を停止する。
  入力中の検証メッセージの高さは確保し、エラーの有無ではレイアウトを動かさない。
  長い翻訳ではラベル・popup・チェックボックスの固有幅からフォーム幅を決める。
  アクセサリの外枠は標準保存パネルの幅に合わせて伸縮し、内側のフォームを中央に配置する。
  暗号化の解除や非対応形式への切り替えでは、入力フォーカスを有効なコントロールへ移す。
  オフの間は入力検証メッセージを消し、入力済みの値は再度オンにするまで保持する。

## 8. 並行性

`ArchiveReader` は thread-safe ではない。

- `actor ArchiveSession` が閲覧用の primary reader を一つ持つ。
- 並列展開は `reopen()` した reader を worker ごとに配る(§3(i) の `sending`)。
- `solidGroup >= 0` が同じ entry は**同じ worker へ書庫順で**渡す。`-1` は自由。drag の行の割り当ては §6.2。
- プレビュー用の `EntryMaterializer` は、一つの reader を一つの読み取りだけに持たせる。残す条件は §5。
- `EntryStream` は非 Sendable。isolation 境界を跨がせない。read loop は
  一つの domain に閉じる。
- UI へ渡すのは Sendable な snapshot だけ(`ArchiveEntry` は既に Sendable)。
- Approachable Concurrency は**有効にする**。アプリ target に
  `SWIFT_APPROACHABLE_CONCURRENCY = YES` と main actor 既定 isolation を設定し、
  重い展開・圧縮だけを `@concurrent` にする。設定は module 単位なので
  KaitoKit package 側は現状のままでよい。Swift 6.4 の既定は OFF で、
  そのままだと `nonisolated async` が暗黙に main actor を離れる。後から
  有効化すると意味が反転するため、最初に決めて動かさない。
- 進捗は `Foundation.Progress`。`ProgressManager` は macOS 27 なので使えない。

## 9. 安全性

- **path traversal**:KaitoKit は名前を verbatim で返す(`../escape.txt`、
  `/abs.txt`、重複名を含む)。展開層で必ず、先頭 `/` を落とし、`..` 成分を拒否し、
  解決後の実パスが出力 root の内側にあることを確認する。root を出る target を
  持つ symlink も拒否する。
  tar 系（外側の圧縮を問わず reader が tar）の名前は `/` だけで分け、`\` と先頭の `C:` もそのまま保つ。
  ZIP と他形式は従来どおり `/` と `\` で分け、先頭の drive 文字を外す。
  tar でも `\` で分けた片に `..` がある名前は拒否する。出力先の成分検査でも同じ条件を確認し、
  directory descriptor に相対な `openat` / `mkdirat` と `O_NOFOLLOW`、葉の `O_EXCL` を保つ。
  選択・保存前の snapshot・並列展開・file promise・Quick Look・コピーも同じ構文を使う。
  出力名の重複判定は成分を `/` で結んだ NFC を鍵にし、最初の entry を優先する。
- **変換時の受信名**: 読み取り専用の書庫へのドロップでは、出力形式を選ぶ前の promise の葉は
  ファイルとして置ける一成分かだけを検査する。保存パネルで選んだ形式の規則は
  `ArchiveCreationTransaction.run` が作業領域を作る前に適用する。
- **quarantine**:書庫の `com.apple.quarantine` を展開物へ**伝播**させる。
  やらないと KaitoFinder が Gatekeeper 迂回路になる。`replaceItemAt` は
  quarantine を落とすので、書庫自身の印も編集後に付け直す。
  作成・追加時は選択した項目だけでなく**取り込む全ファイルとフォルダ**を調べ、最初に
  見つかった印を生成物に写す。追加では原本の印があればそれを優先する(2026-09-16。
  印のないフォルダに入れた印付きのダウンロードや、子フォルダだけに印のある項目でも
  迂回路にならない)。
- **格納されていないパーミッション**: 通常の展開ではファイル 0666 / フォルダ 0777 に起動時の umask を適用する。
  合成フォルダは子の作成中は 0700 とし、完了時に既定 mode を適用する。
- **ファイルを書く順番**（`ExtractionDestination.createExclusiveFile`）: 一つの descriptor で次の順に行い、途中で失敗・取消しがあれば
  出力を消す。
  1. `O_CREAT | O_EXCL | O_NOFOLLOW` で 0600 のファイルを作る。既存の項目は上書きしない。
  2. quarantine を付ける。本文を書く前なので、印のない内容が見える間がない。
  3. 空き容量の予約を確かめながら本文を書き、CRC などの検証を終える。
  4. プレビューと外部オープンの一時コピーなら、一時コピーの印（xattr）を付ける。
  5. 日時と mode を付ける。mode が広がるのは検証の後になる。
  6. 一時コピーなら 0400 にする。
  7. 保存前の退避物から読んだときは退避物が変わっていないことを確かめ、取消しを調べてから、dev と inode を記録する。

  印を mode より先に付けるのは、所有者の書き込みを含まない mode（0444 など）にした後は xattr を書けないためである。
- **フォルダを仕上げる順番**（`ExtractionService`）: 日時と mode は、中身をすべて書いた後に一番深いフォルダから付ける。格納された mode
  （0644 など）が検索を許さないと、その下のフォルダへ届かなくなるためである。書庫に entry のないフォルダも深さの順に混ぜ、
  それより浅いフォルダより先に仕上げる。取消しの後でも、書いたフォルダはすべて仕上げる。
- **表示名の制限**: 表示名の双方向制御文字・不可視文字は加工しない。
- 展開結果の宣言サイズを信用しない。Archive Utility は 4 GiB 以上を
  ZIP64 無しで mod 2^32 で書く(実測:5 GiB が 1 GiB)。
- 破損書庫の救済(`recoverDamagedArchives`)で得た byte は認証されていない。
  UI 上で明示する。
- **操作中の終了(2026-09-16)**: AppKit の quit は、非 dirty の文書では
  `reviewUnsavedDocuments` も `canClose(withDelegate:)` も呼ばず、`terminate:` →
  `_closeForTermination` → `ArchiveDocument.close()` → `exit` と進む(lldb で実測)。
  `close()` は取消しと後始末を非同期 Task に投げるだけなので、そのままでは途中まで書いた
  展開物、アーカイブの隣の `.KaitoFinder-add-*` / `.KaitoFinder-new-*`、undo スロット
  (`TemporaryItems/NSIRD_KaitoFinder_*` のアーカイブ全体の clone)が残る。
  `applicationShouldTerminate` が唯一の終了前フックなので、そこで
  (1) 展開・公開・作成・一括展開が進行中なら「KaitoFinderを終了してもよろしいですか？」で
  確認し、(2) 終了なら全てを取り消して `.terminateLater` を返し、各文書の
  `prepareForTermination()`(取消し → Task の完了待ち → undo スロットの破棄)と
  app レベルの Task を待ってから `reply(toApplicationShouldTerminate: true)` する。
  (3) 進行中の仕事が無くても undo スロットがあれば確認なしで同じ待ちをする。
  (4) 何も無ければ `.terminateNow`(状態復元の経路に触れない)。待ちは 10 秒で打ち切る —
  ネットワークボリュームで止まった後始末が終了を阻むより、残骸を許す方を選ぶ。
  即時モードの ⌘W は確認しない: 長い操作は全て進捗シートを窓に付けるので、閉じるボタンも ⌘W も
  シートが塞ぐ。記録は `verification/2026-09-16-quit-during-work.md`。
- **保存前モードの終了（2026-09-23 実測）**: AppKit の review → canClose → save → completion →
  close / removeDocument → applicationShouldTerminate の順。未保存なら標準の Save / Don't Save / Cancel に従う。
  close は二度呼ばれても何もしない。既に documents から外れた文書の staging cleanup を
  `DocumentCleanupRegistry` に登録し、終了時にプロセス全体で待つ。
  保存・別名で保存中は予約 UI、undo / redo、戻す、別名で保存、展開系を停止する。
  quit は公開前の保存パネル・書き込み・退避コピーを取り消して後始末を待ち、公開後は完了を待つ。
  外部変更シートの「変更を破棄して読み直す」も Revert と同じ直列化入口を通し、await の前に取得した
  change-count token でだけ変更数を更新する。後着の編集要求は戻す処理の完了後に予約する。
  先に送られた予約要求は保存完了後に新しい予約として扱う。main actor の Task を使い modal run loop でも進める。
  公開の rename 境界から文書の同期完了まで M2 の臨界区間カウンタを保持し、10 秒の期限も取消しも越える。
  外部変更は予約時・窓が key になったとき・Save 開始時に ArchiveSetIdentity で照合する。
  自分の公開中は main actor からの照合を止め、外部の新しい内容へ予約を自動的に混ぜない。
  保存前モードの mode だけの変更は contentEquals で許し、公開側には新しい mode を渡す。
  NSDocument が追跡した単一ファイルの Finder 移動は inode・volume・size・mtime を確認して追随する。
  公開後の reload 失敗は既存の読み直し失敗状態と通知にし、自分の公開を外部変更とは表示しない。

## 10. マイルストーン

| | 内容 | 出来上がるもの | 状態 |
|---|---|---|---|
| **M0** | repo、`.xcodeproj`(buildable folder 構成)、`../KaitoKit` への SwiftPM 依存、`NSDocument`、`NSOutlineView` 一覧、仮想フォルダ合成 | 書庫を開いて中身が見える | **完了** `163fafd` |
| **M1a** | 安全な展開エンジン(path traversal、quarantine 伝播、取り消し、fd 相対書き込み) | 展開の土台 | **完了** `5458eaf` / `4456df4` |
| **M1b** | drag out(file promise)、copy out(明示展開)、世代付き識別、進捗と取り消し | Finder へ取り出せる | **完了** `1871791` |
| **M1c** | Quick Look、Space、Open / Open With、遅延実体化 | 中身を見られる | **完了** `0902444` |
| **M2** | `GyoshukuKit` を起こす + ZIP writer、append、drag in / paste in | 書庫へ入れられる | **完了** |
| **M3** | 削除・改名・atomic replace、undo | 書庫内編集 | **完了** — GyoshukuKit `7fb2585` / `141469f`、取り消し基盤 `def0666`、モデル層 `fdb8b03`、UI `fac4b91`。新規フォルダ作成は M4 へ送った |
| **M4** | アイコン / カラム / ギャラリー表示、パスバー、タブ、絞り込み、サムネイル、暗号化書庫の鍵管理 | Finder らしさ | **完了(表示形式の切替は見送り、§10.1)** — 暗号化書庫 `576ef4d`、パスワードの記憶 `71decb2`、新規フォルダと絞り込み `53e534b`、ツールバー検索・パスバー・タブ・サムネイル `db72975`(検証 `2026-09-15-display.md`、描画は `manual-verification.md` §5) |
| **M5** | tar writer、7z writer、LHA writer、全面書き直しによる更新、形式変換 | 書ける形式が増える | **完了** — GyoshukuKit に tar + gzip `efba3cc`、7z `d0138b9`、LHA `2a9663a`。`ArchiveRewriter` `0c1ee85`(§7.7、検証 `2026-09-14-archive-rewriter.md`)。KaitoFinder の再圧縮モード編集 `846ceed`(検証 `2026-09-14-rewrite-mode.md`)。形式変換は M6 `1491bce` で実装 |
| **M6** | 新規書庫の作成 — ⌘N、Finder のサービスメニュー、読み取り専用書庫からの変換。作成元に quarantine があれば書庫へ伝播 | ファイルを圧縮できる | **完了** `1491bce`(検証 `2026-09-15-archive-creation.md`)。保存パネル・サービス・変換ダイアログの実挙動は `manual-verification.md` §4-5 / §6 |
| **M7** | ユーザー要望(2026-09-15): 同一ウインドウ内ドラッグの移動、ブランク領域の右クリック、ツールバー、設定ウインドウ(圧縮 / 展開)、一括展開、文言の macOS 化(書庫→アーカイブ、取り出す→展開、標準メニュー) | Finder の作法と日常のアーカイブ操作 | **完了** — 移動 `906c0e1`、右クリックとツールバー `76b2d66`、設定 `dfac011`、文言 `8df2ad6`、一括展開 `37ec1fc`。クラッシュ修正 `4135e04` / `2d05b22` / `d8e9d72`(いずれも @MainActor の ObjC 面を AppKit / QL がバックグラウンドから呼ぶ型) |
| **M8** | リリースに向けた磨き込み(2026-09-15): プロセス内スナップショット基盤とはみ出し監査、パスワード UI の修正、ロック状態・設定・進捗・ステータスバーの Finder 化、10 言語対応(Apple の語彙に追随)、実運用シーンのテスト | 出荷品質 | **完了** — 監査基盤 `c1da7e1`、UI 洗練 `cdac130`、10 言語 `d7b9067`、シーンテスト 28 件と 8 件の修正 `6046b80`(検証 `2026-09-15-scenarios.md`)。`6046b80` が持ち込んだ回帰(identity の ctime 照合 → 文書を開くと LaunchServices の拡張属性で全読み取りが拒否)は `3b93b4b` で修正。ウインドウのカスケード、エラー文言の 10 言語化(`ArchiveErrorText`)、スナップショットの世代管理(検証 `2026-09-15-cascade-error-text.md`) |
| **M9** | ユーザー要望(2026-09-15) 第 2 弾: 英語フォールバック、隠しファイル、圧縮レベル、別名で保存、暗号化 UI、ようこそウインドウ | 日常操作の追加と形式変換 | **Wave A 完了・検証済み** — ユーザーのシェルで XCTest 544 件、失敗 0、スキップ 0、Release smoke 成功(ユーザー報告)。[Wave A 検証](verification/2026-09-15-wave-a.md)。**Wave C 実装完了** — 暗号化付き保存、パスワード設定/変更/削除、既知の鍵による編集と Undo/Redo、10 言語の UI 監査テストを追加。ユーザーのシェルで build 成功。全件実行の順序依存の失敗はテスト用ウインドウのアニメーション待機が原因と判明し、起動時の無効化で 563 件・失敗 0(ユーザーによる追補前の検証)。テスト基盤への恒久対応とエージェントの sandbox 内の検証範囲は [暗号化 UI 検証](verification/2026-09-15-password.md)。**Wave B ウェルカムウインドウ完了** — ようこそ専用 17 テストを追加。補助 XCTest は 49 件中 43 成功・失敗 0・sandbox 制約で 6 スキップ。ようこそと設定の一般タブは 10 言語 × 両外観の 40 描画ではみ出し 0 件。[ようこそ検証](verification/2026-09-15-welcome.md)。**Wave D 実装完了** — 全 292 キーと Services に 16 言語を追加し、計 26 言語。文体・用語テストと描画監査を拡張。ユーザーのシェルで XCTest 598 件・失敗 0(2 回目。1 回目の 1 件失敗は KaitoKit の ZipCrypto 判定が原因、修正済み)、Release 実機で th / ru / pt-PT を確認。全件検証・Release smoke と標準 build / test の sandbox 制約・補助検証の実測は [言語検証](verification/2026-09-15-languages.md) |
| **M10** | リリース準備: README の全面更新、対応形式の宣言(StuffIt / StuffIt X / Zstandard、txz / zipx / deb の別識別子)、形式名の表示、言語の二次レビュー 39 件、CAB の識別子修正、大規模アーカイブの実測(10 万・50 万件) | 現行機能の案内と Finder の形式認識 | 完了(検証: オーケストレータ、LaunchServices 実測) |

M1 が read-only のまま**全形式で有用**なのが要点。ここで sandbox 周りと
promise 周りの実地確認を済ませてから書き込みへ進む。

M1 は三つに割った。安全側の中核(M1a)を先に単体で固め、UI を被せる前に
敵対的レビューへかけたためで、実際に 21 件の候補から 5 件の実在する欠陥が出た
(`Documentation/verification/2026-09-10-extraction-safety.md`)。

### 10.1 完成の定義(2026-09-14)

「KaitoFinder の完成」を次の三つで判定する。どれか一つでも欠けていれば未完成。

1. §10 の各行が **完了** か、理由付きの **見送り** になっている。
2. §12 の各項が **解決** か、ユーザーが実機で行う確認手順が
   `Documentation/manual-verification.md` に書かれている(この環境では画面収録も
   Accessibility も使えないので、描画とドラッグの実挙動は自動化できない)。
3. 自動テストが三つのリポジトリで全件通っている。
4. 作った app を fixture 付きで起動し、ウインドウが出て正常終了する(§11.5 の Release ビルドで)。

Developer ID による署名と notarize はこの環境に鍵が無く、ユーザーの Mac で行う(§11.5)。

**書き込み時の暗号化は実装済み**(ZIP AES-256 / ZipCrypto、7z AES-256 とファイル名暗号化)。UI と取り消しの扱いは §7.9、今回の検証範囲は [検証報告](verification/2026-09-15-password.md)。

**見送り(ユーザーが覆せる)**:

| 項目 | 理由 |
|---|---|
| bzip2 / xz で包んだ tar の作成・更新 | 2026-09-18 に writer と設定・編集を追加。実画面の保存確定を含む検証状況は [圧縮 tar 検証](verification/2026-09-18-compressed-tar.md) |
| アイコン / カラム / ギャラリー表示 | Finder らしさの中核はリスト表示で満たしている。描画をこの環境で確認できないため、パスバー・タブ・サムネイルまでを実装し、表示形式の切替は後回し |
| 動画・音声のサムネイル | 画像のみ。動画は `QLThumbnailGenerator` が entry の実体化を要求し、遅延実体化の設計と衝突する |

## 11. 検証方針

KaitoKit の作法を引き継ぐ。

- writer は**参照実装との差分テスト**。書いた ZIP を `unzip -t`、`7zz t`、
  `ditto -x`、Windows の Explorer で開く。書いた tar を `bsdtar -tvf` と
  GNU tar で読む。**書いたものを KaitoKit 自身で読み直す**往復も必ず行う。
- clean-room の byte 表からテスト入力を組み立てる(`ArArchiveBuilder` と同じ形)。
- 実測はすべて `Documentation/verification/YYYY-MM-DD-*.md` に残す。

2026-09-16 の Release ビルドによる[大規模アーカイブの実測](verification/2026-09-16-scale.md)では、
ウインドウ出現までの時間 / dirty footprint は 10 万件で約 1.3 s / 232 MB、
50 万件で約 4.2 s / 924 MB。100 万件は KaitoKit の保持メタデータの合計上限
`maxTotalMetadataSize`(256 MiB)で拒否された。約 25 万件を超える読み込みは
KaitoKit PR #28(`fix/zip-first-candidate-budget`)の修正に依存する。
同日、50 万件の一括展開が書き始めないことから、フォルダ選択の解決が
O(トップレベルのフォルダ数 × 全 entry 数) だったのを線形に直した
([記録](verification/2026-09-16-subtree-resolution.md)。5,000 フォルダ × 20,000 entry で
231 s → 1 s 未満)。続けて、ファイルごとに root から親ディレクトリを開き直していた固定費を
親 descriptor と親の path 検査のキャッシュで下げ、Release の 50 万件の一括展開の CPU 時間を
327 s → 137〜151 s にした([記録](verification/2026-09-16-extract-throughput.md)。拒否理由は
全て不変。キャッシュは「1 インスタンス = 1 つの同期 worker」に依存し、§12-4 の並列展開では
worker ごとに destination を作る)。

### 11.1 2026-09-16 のブラッシュアップ(標準手順と完了の基準)

**標準手順。** (1) Codex に読み取り専用の敵対的レビューをさせる(対象領域と「操作の順序・失敗の
順序・異常入力・外部変更」の観点。候補ごとに所在・引き金・期待と実際・コード経路・確信度・
テストの骨子。既存テストで担保済みの項目は名前を挙げて除外)。(2) オーケストレータが候補を
コードで確認し、確信度「高」だけを仕様にする。(3) Codex が**修正前に失敗するテスト**を先に
書いてから直す。(4) オーケストレータが実際の `xcodebuild test`・実機の起動スモーク・必要なら
stash による「修正前に失敗」の再確認を行い、記録を `verification/` に残して commit する。
仕様の雛形は scratchpad の `specs/kf-review-*.md`。

**完了の基準(候補 1 件につき)。**
- レビュー側の主張ではなく、オーケストレータがコードを読んで経路を確認していること。
- 修正前に失敗し、修正後に通る回帰テストがあること(新しい API に依存して旧コードでは
  コンパイルできないテストは、その旨を記録に書く)。
- 全件の `xcodebuild test` が通り、AppDelegate / 文書に触れた場合は実機の起動スモークを済ませていること。

**同日の反復(候補数 8 → 7 → 9 → 4)。**
- Wave H — ウインドウ状態機械: [記録](verification/2026-09-16-window-state-review.md)。
- Wave I — 作成・別名で保存・一括展開・設定・保管庫: [記録](verification/2026-09-16-creation-batch-review.md)。
  隔離属性の伝播は取り込む全ファイルを見る(§9)。
- Wave J — 取り出し・QuickLook・undo・外部変更・パスワード入力: [記録](verification/2026-09-16-extract-undo-review.md)。
  外部変更の検出の限界は[利用ガイド](user-guide.md#取り消しと外部からの変更)に明記。
- Wave K — Services・設定・最近使った項目・エラー表示・起動引数: [記録](verification/2026-09-16-entry-points-review.md)。
- 操作中の終了(§9)、直列展開の固定費(上記)、クラッシュ残骸の台帳(§12-5)、
  TSan / ASan の全件実行([記録](verification/2026-09-16-sanitizers.md))も同日。
- 追加の[総合レビュー](verification/2026-09-16-comprehensive-review.md)では、作成元の子孫への
  上書き、追加・子フォルダの隔離属性、`./` 付きパスの編集、台帳の起動・プロセス間競合を修正。
  選択変更時の全件集計を表示フィルタ作成時へ移し、大規模改名・削除の検証とGyoshukuKitの予約を
  索引化した。同じpromiseの重複要求の管理と、結合文字によるパス検証のすり抜けも修正した。


**テストプロセスではウインドウの自動アニメーションを無効にする。** 表示されないテスト用
ウインドウでもシート表示・文書の close が `_NSWindowTransformAnimation` を開始し、
`_runBlocking` が GCD ワーカーを占有したまま残る。ユーザーの調査では全件実行中に
`task_threads` が 9 → 96（うち 80 がアニメーション待機）へ増え、プールの枯渇で
`NSDocumentController` の Coordination キューが開始できず、内包書庫の open がタイムアウトした。
テストバンドルの principal class `TestProcessSetup` が全テストより先に
`NSAutomaticWindowAnimationsEnabled = false` を `UserDefaults.standard.register(defaults:)` で
揮発性の登録ドメインへ登録し、アプリの保存済み設定には書き込まない。無効化後は 23 スレッド以下、
全 563 件成功（ユーザー報告）。標準の名前順で末尾の `ZZProcessHealthTests` が登録を確認し、
`task_threads` を一度だけ取得して 48 を超えたら失敗させる。取得した Mach ポートの送信権と配列も解放する。
詳細は [Wave C 検証報告](verification/2026-09-15-password.md#追補テストプロセスのウインドウアニメーション)。

**テストの設定は利用者のものと分ける。** `TestProcessSetup` は `ArchivePreferencesStore.shared` をプロセス専用の suite へ向け、
各テストの前に空にし、全テストの後に plist ごと消す。未完了の作業と staging の台帳もプロセス専用の一時領域へ向ける。
アプリが起動時に作った `AppDelegate` は、差し替える前の store（`.standard`）を持ち続ける。書庫を開く既定の条件
（`ReaderOptions.kaitoFinder` の辞書上限と電力の使用方針）も `.standard` から読むので、これらを変えた Mac ではテストの条件も変わる。
AppKit が `.standard` へ書く autosave 値（一覧の列と並び順、ツールバーの配置、ウインドウの位置）だけは差し替えられないので、
開始時に退避し、各テストの前に消し、全テストの後に戻す。

**検査用ディスク。** FAT32 / exFAT / HFS+ / APFS での公開と編集のテストは、`VolumePublishTestDisk`（`Support/VolumePublishFixture.swift`）が
`hdiutil` でディスクイメージを作って mount する。detach を main thread で待つ間は main run loop を回す。回さないと
diskarbitrationd がテストホストの unmount の承認を 10 秒待ち、一回ごとにその時間が延びる。`hdiutil` は呼び出しごとに 60 秒で止め、
作成は一度だけやり直す。それでも用意できなければテストを skip する。`KAITOFINDER_PROBE_DISK=1` を渡すと、呼び出しごとの時間を出力する。

## 11.5 配布(sandbox なし・notarize 済み)— 2026-09-15

ユーザーの決定は「sandbox なし、notarize して配布」。現状と手順:

2026-09-17 に Sparkle 2 を追加した。単一の `SoftwareUpdateController` が標準の更新 UI とスケジュールを所有し、
設定ウインドウの「アップデート」タブとアプリメニューから操作する。設定の永続化は Sparkle のプロパティを使い、
KVO で画面の状態を追従させる。HTTPS のフィードと Ed25519 公開鍵をアプリに埋め込み、フィードと更新書庫の署名を要求する。
署名鍵の保管、GitHub Releases のフィード、配布物の準備・検証は[自動更新と配布](software-updates.md)に記す。

- **project の設定(確認済み)**: `ENABLE_APP_SANDBOX = NO`、Release は
  `ENABLE_HARDENED_RUNTIME = YES`、`CODE_SIGN_IDENTITY = "-"`(ad-hoc)、
  `MACOSX_DEPLOYMENT_TARGET = 26.0`。entitlements ファイルは無い(sandbox も
  例外的な権限も要らない)。Release ビルドは通り、ad-hoc 署名 + hardened runtime で
  起動・文書オープン・終了まで確認した(`2026-09-15-launch-smoke.md`)。
- **署名環境**: 2026-09-15 の検証環境では Developer ID 証明書がなかった。
  2026-09-17 に現在の Mac で Developer ID 証明書を確認した。Sparkle を使う Release の起動には
  Developer ID または Apple Development の署名が必要で、ad-hoc 署名では Library Validation が読み込みを拒否する。
  notarize は下記の資格情報を用意した配布手順で行う。
- **手順**(Xcode の GUI なら Product › Archive › Distribute App › Developer ID で同等):
  1. `xcodebuild -project KaitoFinder.xcodeproj -scheme KaitoFinder -configuration Release
     archive -archivePath build/KaitoFinder.xcarchive CODE_SIGN_IDENTITY="Developer ID Application: <名前> (<TEAM>)" DEVELOPMENT_TEAM=<TEAM>`
  2. `xcodebuild -exportArchive -archivePath build/KaitoFinder.xcarchive -exportPath build/export
     -exportOptionsPlist <method=developer-id, teamID の plist>`
  3. `ditto -c -k --keepParent build/export/KaitoFinder.app build/KaitoFinder.zip`
  4. `xcrun notarytool submit build/KaitoFinder.zip --keychain-profile <profile> --wait`
     (`notarytool store-credentials` で API 鍵か Apple ID を一度登録しておく)
  5. `xcrun stapler staple build/export/KaitoFinder.app` → `spctl -a -vv` で `accepted` を確認
- **Finder のサービス**: `NSServices` は LaunchServices が app の登録時に拾う。
  `/Applications` に置いて一度起動すれば「KaitoFinderで圧縮」が Finder の
  サービス(クイックアクション)に出る。出ない時は
  `/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/KaitoFinder.app`。
- **KaitoKit / GyoshukuKit の参照**: 現在は `../KaitoKit` へのパス依存(§2.2)。
  配布用の archive はこの checkout 配置のままで作れる。tag 参照へ切り替えるなら
  release ブランチで `Package.swift` の `.package(path:)` を差し替える。

## 12. 未解決事項(実装中に実地で潰す)

1. **Finder は directory promise を実際に満たすか。** API は `public.folder` を
   許すことをヘッダで確認済みだが、Finder の実挙動は未確認。自動化には
   Accessibility 権限が要り、この環境では keystroke 送信が拒否された。**実機で手で
   確認する — 手順は `Documentation/manual-verification.md` §1。** 満たさない場合は、部分木を一つの promise で
   なく、展開済み temp を渡す経路へ落とす(hard link の扱いが劣化する)。
2. ~~**`LSFileQuarantineEnabled` は無条件に付けるのか、伝播するのか。**~~ **解決(2026-09-14、設計判断)。**
   **宣言しない。** `Info.plist` に鍵を置かず、伝播は自前で行う:取り出したファイルには
   書庫の `com.apple.quarantine` を `ExtractionQuarantine` がそのまま写し(M1a)、
   作った書庫には作成元のどれかに付いていた印を写す(M6)。無条件に付けると
   自分で作った書庫にまで印が付き、付けなければ「印付きの app をフォルダごと
   固めて、また取り出す」で印が消える迂回路になる。この二つの伝播で両方を塞ぐ。
   実機での確認は `Documentation/manual-verification.md` に置く。

   外部で開く一時コピーは 0400 と書庫の quarantine を保つが、外部起動前の判定は対応書庫型かどうかだけで、拡張子や項目の種類は検査しない。Terminal の `.terminal` の `CommandString` のようにファイルを読むだけで動く設定、mount する `.sparseimage` / `.cdr`、任意 URL を開く `.webloc` / `.url` / `.inetloc` は、このアクセス権と書庫型の判定では止まらない。handler の選択は LaunchServices に従う。
3. ~~**undo をどう持つか。**~~ **解決(2026-09-10)。** 当初案の 2 つはどちらも採らなかった。
   `NSFileVersion` はファイル全体を複製するので 4 GiB 級で破綻し、entry model 上の
   undo stack は削除された byte を持たない。書庫ファイルそのものを `clonefile` で
   退避する方式に決めた — 1 GiB が 0.2 ms・ディスク 0。`backupItemName` は退避物が
   ユーザーのフォルダに生えるため実測の上で棄却。設計は §7.6、測定は
   `Documentation/verification/2026-09-10-undo-model.md`。
4. ~~**`reopen()` の並列展開は本当に速いか。**~~ **解決(2026-09-10)。** 実測した。
   独立 entry は 8 worker で 6.76x 伸び、`pread` は直列化しない。ただし solid 群を
   分断すると直列より遅く(0.95x)、`solidGroup` で束ねるだけの実装は独立 entry が
   `-1` を共有するため ZIP を直列に落とす(0.99x)。正しい規則と数値は
   `Documentation/verification/2026-09-10-parallel-extraction.md`。
   `ExtractionService` はこの規則で並列に展開する。対象は、ファイルとフォルダだけで、64 ファイル・8 MiB 以上あり、サイズがすべて分かる選択。
   それより小さい選択、hard link や symlink を含む選択、保存前の変更がある文書、辞書上限を 1 GiB より大きくしたときは直列のまま。

5. ~~**クラッシュ・強制終了の残骸。**~~ **解決(2026-09-16、Wave L)。** `.KaitoFinder-add-*`
   (公開の作業コピー)と `.KaitoFinder-new-*`(作成の仮出力)はアーカイブ・保存先と同じフォルダに
   作るため起動時の一括 sweep ができない。`PendingWorkRegistry`(Application Support の台帳)に
   作る前に所有PIDとともに記録し、作った後に dev/ino を記録し、完了で外す。次回起動時に台帳に
   残った項目のうち、生存中の所有プロセスがなく、自分の命名規則・ディレクトリ・dev/ino 一致の
   ものだけを回収する。プロセス内は Mutex、プロセス間は固定ロックファイルの `flock` で、
   読み込みから atomic 保存までを排他する。記録は `verification/2026-09-16-pending-work-registry.md`、
   起動中の新規作業の保護と複数プロセスの検証は `verification/2026-09-16-comprehensive-review.md`。

> **Open questions.** One of the original four remains, and it needs the real app
> rather than a guess: whether Finder actually fulfills a directory promise (the
> API permits it, but synthetic keystrokes are blocked in this environment, so it
> is confirmed by hand — see `Documentation/manual-verification.md`). Quarantine
> was **settled as a design decision on 2026-09-14**: `LSFileQuarantineEnabled` is
> not declared; instead the app propagates the mark itself — archive → extracted
> files (M1a) and quarantined sources → the archive it creates (M6) — which closes
> both the over-marking and the "compress-then-extract" bypass. The other two were
> **settled by measurement on 2026-09-10**.
> Parallel extraction through `reopen()` does scale — independent entries reach
> 6.76x at eight workers because `pread` does not serialize — but splitting a
> solid group is *slower* than serial, and bucketing purely by `solidGroup`
> collapses a ZIP to one bucket because independent entries all share `-1`. The
> engine follows that rule for selections of at least 64 files and 8 MiB made only of
> files and folders with known sizes, and stays serial otherwise. Undo (§7.6) discarded both surveyed designs in favour of cloning the
> archive file itself into a same-volume temp slot: 0.2 ms and zero disk for
> 1 GiB, versus an `NSFileVersion` store that would copy every 4 GiB archive per
> edit and an in-memory entry stack that cannot restore deleted bytes.
