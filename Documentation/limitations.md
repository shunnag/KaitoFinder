# KaitoFinder の制限

KaitoFinder 0.13.0 の利用上の制限です。[対応形式](formats.md)、[利用ガイド](user-guide.md)、[README](../README.md)もご覧ください。

## 制限

- RAR / ISO 9660 / cpio / ar / xar / pkg / CAB / RPM / StuffIt / StuffIt X / ASAR と、単体の gzip・bzip2・xz・Zstandard・LZ4・LZMA・lzip・Brotli・LZFSE・Snappy・UNIX compress、tar.sz は読み取り専用です。
  「別名で保存…」で編集できる形式へ変換できます（既存の Apple Archive は除きます）。その他の読み取り専用形式は[対応形式](formats.md)をご覧ください。
- Apple Archive（`.aar` / `.yaa`）は新規作成と、ほかの形式から Apple Archive への変換だけに対応します。書き直すと拡張属性・ACL・フラグ・作成日時などを保てないため、既存の書庫は読み取り専用で開き、ほかの形式への変換元にもできません。内容を持たない項目（`aa manifest` の出力など）は一覧に表示しますが、読めません。
- Electron ASAR の unpacked 項目（書庫の外の `.asar.unpacked` にある本体）は読めません。
- LZFSE は block header を持つ stream（LZVN の block を含むものも可）だけを読めます。block header のない生の LZVN は開けません。
- 圧縮 tar（tar.gz / tar.bz2 / tar.xz / tar.zst / tar.lz4 / tar.lzma / tar.lz / tar.br / tar.lzfse / tar.sz / tar.Z）は、開くときに内側の tar を一時的に展開します。
  64 MiB を超える場合は、起動ディスクに展開後の tar とほぼ同じ空き容量が必要です。展開中に空き容量が 1 GiB を下回ると、開く操作を中止します。
- 一つのアーカイブは最大1,000,000項目、RAR / `.001` の分割セットは最大128巻です。
  展開サイズは1ファイルあたり最大 1 TiB、全体で最大 4 TiB です。総展開量は、入力サイズの 1,024 倍と 1 GiB のうち大きい方にも制限されます。
  展開先ではボリュームごとに開始時の空き容量の 5% と 1 GiB のうち小さい方を残し、ファイルシステムの単一ファイル上限（FAT32 では 4 GiB − 1 バイト）を超えない範囲で展開します。
  圧縮方式や管理情報の大きさによる追加の上限もあります。
- コーデック辞書の上限は既定で 1 GiB です。物理メモリが 32 GiB 以上の Mac では「設定… › パフォーマンス」の「展開の辞書上限」で 8 GiB を選べます（展開とパスワード確認は直列になります）。RAR5 compression version 1 の書庫のうち、選択した上限を超える実確保量が必要なものは展開できません。
- ファイルのアクセス権が記録されていない場合は、標準のアクセス権を使います。
- 外部で開く一時コピーは読み取り専用（0400）で書庫の quarantine を引き継ぎますが、外部起動前の判定は対応書庫型かどうかだけで、拡張子や項目の種類は検査しません。Terminal の `.terminal` の `CommandString` のように読むだけで動く設定、mount する `.sparseimage` / `.cdr`、任意 URL を開く `.webloc` / `.url` / `.inetloc` は、このアクセス権と書庫型の判定では止まりません。開くアプリは LaunchServices が選びます。
- 表示はリスト形式です。アイコン・カラム・ギャラリー形式への切り替えはできません。
- 表示名の双方向制御文字・不可視文字は加工しません。項目の種類はアイコンと「種類」列（真の拡張子に基づく）で確認してください。
- サムネイルは 8 MiB 以下の画像のみです。暗号化された項目、ソリッド形式の 7z / RAR の項目、動画・音声は対象外です。
- 自己展開形式（SFX）は作成できません。対応する SFX の読み取りはできます。

## English

- RAR / ISO 9660 / cpio / ar / xar / pkg / CAB / RPM / StuffIt / StuffIt X / ASAR, standalone gzip / bzip2 / xz / Zstandard / LZ4 / LZMA / lzip / Brotli / LZFSE / Snappy / UNIX compress streams, and tar.sz are read-only.
  Save As… converts to an editable format (except existing Apple Archives); see [formats](formats.md#english) for other read-only types.
- Apple Archive (`.aar` / `.yaa`) supports creation and conversion from other formats only. Rewriting would lose extended attributes, ACLs, flags, creation times and similar metadata, so existing archives open read-only and cannot be converted to other formats. Items without data (such as `aa manifest` output) are listed but cannot be read.
- Unpacked Electron ASAR items (stored outside the archive in `.asar.unpacked`) cannot be read.
- LZFSE support covers streams with block headers, including those with LZVN blocks. Raw LZVN without a block header cannot be opened.
- Opening compressed tar (tar.gz / tar.bz2 / tar.xz / tar.zst / tar.lz4 / tar.lzma / tar.lz / tar.br / tar.lzfse / tar.sz / tar.Z) temporarily expands its inner tar.
  Above 64 MiB, the startup disk needs roughly the expanded tar size in free space. Opening stops if free space drops below 1 GiB while expanding.
- Each archive supports up to 1,000,000 items; RAR / `.001` split sets support up to 128 volumes.
  Extraction is capped at 1 TiB per file and 4 TiB in total. Total expansion is also limited to the larger of 1 GiB and 1,024 times the input size.
  Each destination volume retains the smaller of 5% of its initial free space and 1 GiB, and files stay within the file system's single-file limit (4 GiB minus one byte on FAT32). Compression methods and the size of archive management information impose additional limits.
- The codec dictionary limit is 1 GiB by default. On a Mac with at least 32 GiB of physical memory, you can select 8 GiB under Settings > Performance > Extraction dictionary limit (extraction and password verification then run serially). RAR5 compression version 1 archives that need a larger allocation than the selected limit cannot be extracted.
- Items without stored permissions use standard permissions.
- Temporary copies opened externally are read-only (0400) and inherit the archive’s quarantine, but the check before external launch only identifies supported archive types; it does not inspect extensions or item kinds. These permissions and the archive-type check do not block settings that act when read, such as `CommandString` in Terminal’s `.terminal` files, disk images mounted from `.sparseimage` / `.cdr`, or arbitrary URLs opened by `.webloc` / `.url` / `.inetloc`. LaunchServices selects the application.
- Browsing uses a list. Icon, column, and gallery views are unavailable.
- Bidirectional control characters and invisible characters in display names are preserved. Check an item’s kind using its icon and the Kind column, which is based on the true extension.
- Thumbnails cover images up to 8 MiB only; encrypted items, solid 7z / RAR items, video, and audio are excluded.
- Self-extracting archives (SFX) cannot be created; supported SFX can be read.
