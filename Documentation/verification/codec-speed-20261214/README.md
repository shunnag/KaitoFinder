# 圧縮・展開の高速化：実験台帳（2026-12-14）

**2026-12-15 引き継ぎ：[最終結果](#最終結果)**（36形式の対応表、既定と速さ優先の差分、再測定コマンド、残課題）。各節には不採用・撤回した案も含む。

ここを次の調査の起点にする。KaitoFinder がリンクする隣の **KaitoKit が読み取り、GyoshukuKit が書き込み**を担当する。実装と回帰テストは各 Kit に置く。アプリだけをチェックアウトしても両 Kit の変更は入らない。バージョン番号だけでなく各作業ツリーの差分も確認すること。

## 基準と再測定

| 対象 | 最初の基準コミット |
|---|---|
| KaitoFinder | `b0ee0d97a8c54d2cc5e9862b41c762e42a467e98` |
| KaitoKit | `6b70d24fcab19d4c7dec1a4e3e2aec3730930950` |
| GyoshukuKit | `9e645ebf24b5ba39631f32b64c9790ca248d1db4` |

Apple M4 Max（P12 + E4、128 GiB）、macOS 27.3 (26C60)、Xcode 27.3 (27C47)、Swift 6.4.4.3.6、arm64。Python 3 の標準ライブラリのみ使用。Kit の `Package.swift`、`Sources`、`Tests` を `git archive` で兄弟配置に取り出し、SwiftPM Release と `swiftc -O` で測定。新しい空の作業ディレクトリを使う。ビルドと実測は同時に走らせない。

```sh
root=$(mktemp -d)
mkdir "$root/KaitoKit" "$root/GyoshukuKit"
git -C ../KaitoKit archive 6b70d24 Package.swift Sources Tests | tar -x -C "$root/KaitoKit"
git -C ../GyoshukuKit archive 9e645eb Package.swift Sources Tests | tar -x -C "$root/GyoshukuKit"
sh Tools/performance/build-probe.sh "$root" "$root/baseline"
sh Tools/performance/build-probe.sh .. "$root/candidate"
python3 Tools/performance/compare.py "$root/baseline" --size 65536 --rounds 1 --runs 1 --output "$root/smoke.tsv"
python3 Tools/performance/compare.py "$root/baseline" --runs 2 --output "$root/mixed.tsv"
python3 Tools/performance/compare.py "$root/baseline" --fixtures "$root/KaitoKit/Tests/Fixtures" --runs 5 --output "$root/fixtures.tsv"
python3 Tools/performance/compare.py "$root/baseline" "$root/candidate" --case compress --case tar-compress \
  --corpus mixed --corpus random --corpus repeat --output "$root/comparison.tsv"
```

- [`CodecProbe.swift`](../../../Tools/performance/CodecProbe.swift) の `--list` で書き込み条件を列挙。`--case` 省略時は全条件。`--threads 0` は両 Kit に `nil` を渡す自動選択。圧縮を省略するヒューリスティックは無効。ファイル名 `payload.bin`、mtime 1700000000、0644。`mixed` は 4 KiB ごとに連番ログ 48 行、疑似乱数 512 B、残りをゼロ。`random` は同じ SHAKE256 seed、`repeat` は `A`。標準は 4 MiB。
- [`compare.py`](../../../Tools/performance/compare.py) は標準で 2 周（順・逆）、各プロセスで先頭をウォームアップとして除外し残り 3 回、合計 6 標本。`--output` は上書き不可。書込は作成から finish、読取は open と全通常ファイルの stream の合計（圧縮 tar では open も重要）。単位 ns。`readMedianNS` は各回の和の中央値。`writeNS`、`openNS`、`streamNS` に生値を保存。事前確保したメモリへ最大 128 KiB ずつ展開。ハッシュ・照合・後片付けは時間外。アプリのファイル出力、属性復元、UI、コールドキャッシュの時間ではない。
- 毎回、往復では元の 1 ファイルとのバイト一致を要求。読取専用は 64 MiB までの通常ファイル列の連結 SHA-256、総バイト数、ファイル数、形式、方式集合を各試行と比較。これは独立した正解ではなく、entry 名、境界、resource fork、リンク、属性などの検証は Kit のテストが必要。`packedSHA256` は別に記録。書庫メタデータ等が一定とは限らないため自動失格にはせず、`varies` やサイズ変化は個別に確認する。

## 対象範囲と基準測定

- [64 KiB の疎通](smoke.tsv)、[4 MiB の混合入力](mixed.tsv)：単体 10、tar 11、ZIP 7、7z 6、LHA 4、Apple Archive 1、LZMA レベル 6 の追加 4、7z solid の追加 4、計 47 条件。solid はここでは単一ファイル。`auto` が実際にフィルタを選ぶとは限らない。
- [既存の 82 標本](fixtures.tsv)：[`fixtures.txt`](../../../Tools/performance/fixtures.txt) は KaitoKit の `Tests/Fixtures` 相対。外装用 gzip は外してから計時。`asar/app.asar.b64` は外部 unpacked 本文がなく `unsupportedMethod` のため最後まで読める `asar/root-link.asar.b64` に変更。`pbzx/payload-raw-xz.pbzx.b64` は cpio と判定されるため、単独の `pbzx/text.pbzx.b64` も別途測定して末尾に追加した。両表の `format` は合計 36 種。**全形式での通過は全方式・設定・サイズの性能改善を意味しない**。短い標本は主に経路の確認用。
- 最初の優先順位：`.Z` の展開 102 ms、7z Delta:4 の展開 51 ms（通常の LZMA2 21 ms）、LZMA 系の圧縮 479–820 ms、PPMd の展開 176–195 ms、bzip2 圧縮の単体 / ZIP 50–51 ms と tar / 7z 165–167 ms の差。差は仮説の入口であり単独の処理コストとはみなさない。

## UNIX compress：単体と tar.Z

`KaitoKit/Sources/KaitoKit/Codecs/LZW/LZWDecoder.swift` と `GyoshukuKit/Sources/GyoshukuKit/Compression/LZWStreamEncoder.swift`。各段は前段に追加。表は `.Z` の中央値 ms、元データと tar.Z は各 TSV を参照。

| 比較 | 混合 圧縮 / 展開 | 乱数 圧縮 / 展開 | 反復 圧縮 / 展開 |
|---|---:|---:|---:|
| [基準 → window](lzw01.tsv) | 28.91→27.83 / 102.13→67.91 | 58.41→54.65 / 276.97→141.65 | 25.47→26.07 / 約34→約34 |
| [window → phrase](lzw02.tsv) | 27.41→23.34 / 67.34→10.27 | 53.28→28.39 / 137.29→16.25 | 24.89→25.54 / 33.86→6.37 |
| [phrase → reuse](lzw03.tsv) | 23.06→21.33 / 10.03→9.51 | 27.93→28.53 / 16.02→16.36 | 26.40→4.09 / 5.71→0.42 |
| [基準 → delta 内の LZW](lzw-final.tsv) | 28.34→21.48 / 100.76→9.61 | 56.67→28.67 / 275.75→16.18 | 25.34→3.74 / 34.43→0.38 |

1. `window`：8 コードごとの読み出しを File/Data に限り最大 64 KiB に集約。未知の ByteSource は今までの粒度。幅変更・CLEAR ではキャッシュ全体でなく旧グループの余白だけを飛ばす。ビット単位のループを 2–3 byte のシフト・マスクに変更。圧縮側は 2 語を作業領域に書き、有効長だけを従来の境界で出力。単独では反復入力のボトルネックが残る。
2. `phrase`：prefix・長さ・先頭・末尾を 6 B に収め、逆順スタックを通さず出力末尾から埋める。未定義コードを拒否し、次の 1 件だけは直前列＋先頭として登録してから使う。辞書参照は常に登録時より小さい番号へ戻る。最長は非 block の 65,281 B。圧縮は最初の 2 byte を直引きする表（128 KiB 追加）、長い列だけハッシュ。CLEAR 時は両方初期化。
3. `reuse`：直前列が同じ出力内にある自己参照だけ直接コピー。圧縮は 16 B 以上の直前列と続く入力が完全一致するときだけ prefix を再利用し、末尾に続く判定は通常の辞書へ戻す。CLEAR・入力チャンク・16 KiB ごとのキャンセル確認を跨がない。乱数で前段比約 2% 遅いが基準の約半分、反復の大幅な短縮を優先。
4. `delta`：さらに出力境界を跨ぐ列の一時領域を倍増再利用（辞書上限まで）。本比較の全 6 条件で各段とも圧縮後 SHA-256 まで一致。小分割は `SingleFileFormatTests`、旧実装との逐次完全一致と CLEAR 数は `FilterSpeedDifferentialTests`、外部ツールは `LZWStreamEncoderTests` で確認する。

## 7z Delta

`KaitoKit/Sources/KaitoKit/Codecs/SevenZipFilters/DeltaFilterDecompressor.swift`。先頭 distance 分だけ環状履歴と合成し、以後は出力済みの位置を参照、次回用に末尾だけ保存。短い read は環状履歴の続きを使う。入力には残り宣言長・出力容量・256 KiB の最小値だけ渡す。一時配列・コピーと byte ごとのプロパティ更新を削除。[基準 → scalar（実行名 delta）](delta01.tsv) は 7z solid Delta:4 の展開が混合 51.30→27.97 ms、乱数 26.10→3.87 ms、反復 26.57→1.84 ms。圧縮側は変更なし。

LZMA2 等と分離した [Delta 単体](delta-kernel.tsv) も測定。4 MiB + 31 B、出力を 1 B ずらし、1 回 131071 B、ウォームアップ後 9 回。距離 1 / 4 / 16 の中央値 ms：

- `original` 23.71 / 約25 / 約25 → `scalar` 7.19 / 3.21 / 1.30。
- `blocks` 1.07 / 0.60 / 0.20 を採用。距離 1 は局所変数で累積し、2・4・8・16 は同じ幅の SIMD で直前の和を繰り越す。17 以上は 16 バイトずつ距離分前からロード、他は scalar。非整列・端数も処理。
- `prefix` 不採用。距離 1〜15 を SIMD16 の可変レーン並べ替え・ゼロマスク・前ブロックの繰り越しによる並列累積和にすると 21.42 / 13.04 / 0.19。コンパイル時に `.zero` の曖昧さを `0` で解消。
- `fixed` 不採用。距離 1・2・4・8 のシフトをリテラルに固定しても 19.85 / 7.82 / 0.20。中間距離を直下の 2 のべき乗幅で処理する案も、距離 3 で約4→8.07 ms と逆効果。

```sh
src="$root/KaitoKit/Sources/KaitoKit"
swiftc -O -whole-module-optimization -swift-version 6 -module-cache-path "$root/ModuleCache" \
  Tools/performance/DeltaProbe.swift "$src"/Core/{Checked,KaitoError}.swift "$src/Codecs/Decompressor.swift" \
  "$src/Codecs/SevenZipFilters/DeltaFilterDecompressor.swift" -o "$root/blocks"
"$root/blocks"
```

[基準 → blocks（実行名 vector）](delta-final.tsv) は 7z solid Delta:4 が 51.10→25.58 / 26.29→1.18 / 26.71→1.22 ms（混合 / 乱数 / 反復）。書庫 SHA-256 は一致。`SevenZipFilterTests` で距離 1〜256 と短い read を比較。`SingleFileFormatTests` と合わせ 36 件成功。

## bzip2：中サイズの 7z と tar.bz2

`GyoshukuKit/Sources/GyoshukuKit/{SevenZip/SevenZipWriter,Compression/ParallelBzip2Compressor,Compression/ParallelBzip2StreamEncoder,Writer/ArchiveWriter}.swift`。level 9、通常は自動並列数。目的は手持ちの並列 codec 枠を余らせないこと。圧縮率や外側の stream 境界を変えない。

1. `bzip01`：非 solid・filter なし 7z で、5 block 以下の項目も空き枠で内部並列化。tar は最初の未提出 chunk のみ、追加終了・EOA・finish で既存の単一 stream splice を使用。強制切断を避けるため chunk 全体を最後の write で渡す。外側 worker との二重並列化はしない。[vector との比較](bzip01.tsv) では 4 MiB 混合が 7z 165.28→50.66、tar 164.92→50.82 ms。一方、反復は 21.92→23.72 / 21.74→23.03 ms で走査が損。
2. ここから `--files N` を追加。N > 1 では一つあたり `--size` byte、先頭最大 8 byte を little endian の連番で置換、`payload-00000000.bin` から順にまとめて追加。同名の probe は同時指定不可。`entrySHA256` は通常ファイルの名前・方式表示・展開長を順に JSON 化した SHA-256。元データとの照合は境界を含み、batch は名前と順序も照合する。旧版の TSV は最終列がない。比較する両実行ファイルに同じ probe を使う。[4 個 × 4 KiB の疎通 36 条件](batch-smoke.tsv)。`ref` は最初の基準、`bz-batch` は `bzip01` の再リンク。
3. 上記の 7z 案は不採用。8 個 × 2 MiB の混合で [自動](bzip-batch-0.tsv) 88.10→129.73 ms、[4 枠](bzip-batch-4.tsv) 170.37→211.49 ms。先に来た項目が枠を占め、後続を待たせる。[単一 1 MiB](bzip-1m.tsv) も 37.05→38.72 ms。
4. `bz-wait`：7z は先頭の中サイズ項目を準備済みのまま次の追加または終了まで保持。後続が来れば各項目 1 枠、単独で終了なら推定片数と予算の小さい方。両形式とも `125000 × level` byte 未満や先頭末尾 1 KiB を除き同一 byte の入力は対象外。閾値は速度のヒューリスティックであり block 境界を決めない。7z の保留中も進捗の未出力分に計上。tar のテスト用外側 encoder 注入時は従来経路。

| [4 MiB 単一](bzip-wait.tsv)、圧縮中央値 ms | 混合 | 乱数 | 反復 |
|---|---:|---:|---:|
| 7z ref → bz-wait | 165.73 → 50.83 | 262.56 → 65.45 | 21.76 → 21.22 |
| tar.bz2 ref → bz-wait | 167.33 → 50.80 | 262.98 → 64.86 | 21.84 → 21.64 |

8 個 × 2 MiB の 7z は [自動](bzip-wait-batch-0.tsv) 87.80→88.39 ms、[4 枠](bzip-wait-batch-4.tsv) 169.84→170.36 ms。1% 未満の差は改善とはみなさない。全比較で出力書庫 SHA-256 一致。大きな tar の複数 chunk には適用されない。

```sh
python3 Tools/performance/compare.py "$root/ref" "$root/bz-wait" --case 7z-bzip2 --case tar-bzip2 \
  --corpus mixed --corpus random --corpus repeat --runs 4 --output "$root/bzip-wait.tsv"
for workers in 0 4; do
  python3 Tools/performance/compare.py "$root/ref" "$root/bz-wait" --case 7z-bzip2 \
    --size 2097152 --files 8 --threads "$workers" --output "$root/bzip-wait-batch-$workers.tsv"
done
```

`swift test --package-path "$root/GyoshukuKit" -j 8 --filter 'Bzip2|SevenZipLongPoleTests|ParallelCompressionLifecycleTests|TarChunkCutterTests'` は 69 件成功、4 件スキップ（計測用 2、大容量 2）。さらに `env GYOSHUKU_LARGE_ENCODER_TESTS=1 swift test --package-path "$root/GyoshukuKit" -c release -j 8 --filter 'testRunsAtAllLevelsAndOffsetsFullSize|testSingleSixteenMiBEntriesUseTwelveCodecsFullSize'` の大容量 2 件も成功。隣接リポジトリへソースとテストを反映し、`cmp` で一致を確認。

## ボトルネックの調査：XZ level 6 と ZIP PPMd

`bz-wait` で圧縮と展開を交互に実行し、macOS の `sample` で採取。以下はスタック先頭に現れた回数で、処理時間やクロック数ではない。短時間の採取で各方向の比率も固定していないため、効果測定には使わない。

```sh
python3 -B -c 'from Tools.performance.compare import payload; import sys; open(sys.argv[1],"xb").write(payload("mixed",4194304))' "$root/profile-mixed.bin"
for scenario in xz-level6 zip-ppmd; do
  "$root/bz-wait" "$scenario" "$root/profile-mixed.bin" 10 1 > "$root/$scenario-profile.jsonl" & worker=$!
  sample "$worker" 2 1 -file "$root/$scenario.sample"
  wait "$worker" || exit 1
done
```

- XZ level 6：`LZMAMatchFinder.treeMatchesPair` 813、`parseNormal` 227、`compound` 80、`matches` 50、`process` 44。まず辞書の更新を調べる。
- ZIP PPMd：`PPMdStreamEncoder.write` のクロージャ 491、`PPMdVarIModel.decodeSymbol2` 178、`PPMdEncodingModel.updateModelI` 138、`kaito_ppmd_scan_large` 100、`PPMdVarIModel.findState` 90、同 `updateModel` 87、`decodeSymbol1` 83。符号化・復号ともモデルの走査と更新が候補。

## LZMA / LZMA2：BT4 の辞書更新

入力を追加。`--corpus words` は GyoshukuKit `LZMAEncoderCorpus.text` の単語と xorshift64、12 語ごとの改行を Python に移植。`--input` は任意のファイル全量を `payload.bin` の内容として使う（名前・時刻や元の権限は引き継がない）。ここでは KaitoKit の初期コミットの `Sources` を tar 化。4,782,080 byte、SHA-256 `ffd9b2e5a09eae24d076edb011fff134c9070b7e507d3dab55ea9c5313238494`。`--require-identical` はウォームアップも含む全書庫 SHA-256 の同一性を追加要求。暗号・時刻などで非決定的になる条件には使わない。

```sh
git -C ../KaitoKit archive 6b70d24fcab19d4c7dec1a4e3e2aec3730930950 Sources > "$root/kaito-sources.tar"
python3 Tools/performance/compare.py "$root/bz-wait" "$root/lz-run" --case xz-level6 --case lzma --case 7z-lzma \
  --corpus repeat --corpus mixed --corpus random --runs 2 --output "$root/lz-run.tsv"
python3 Tools/performance/compare.py "$root/bz-wait" "$root/lz-run" --case xz-level6 --case lzma --case 7z-lzma \
  --input "$root/kaito-sources.tar" --require-identical --runs 2 --output "$root/lz-source.tsv"
python3 Tools/performance/compare.py "$root/bz-wait" "$root/lz-run" "$root/lz-nochild" --case xz-level6 --case lzma \
  --corpus words --size 8388608 --require-identical --runs 2 --output "$root/lz-words.tsv"
```

1. `lz-run` = `bz-wait` + `advanceRun`。現在と直前の同一 byte 列が `niceLen + 7` 以上、hash 3 個とも直前を指す場合のみ、各位置で最初の候補が距離 1 で上限に一致する。左右の子は直前と同じで不変、hash は最後の位置だけ書く。環状表の終端、要求位置数、利用可能長で制限し、正規化直前は逐次に戻す。parser の skip のほか、並列 finder の未延長候補 `(0,1),(0,1),(niceLen,1)` も生成。HC4 は対象外。[4 MiB](lz-run.tsv) 反復は XZ level 6 34.78→4.09、.lzma 42.02→8.21、7z LZMA 34.77→3.22 ms。混合・乱数は ±2% 以内。[ソース](lz-source.tsv) は XZ 687→686、.lzma 415→434、7z 690→693 ms。非反復入力で一律には速くならない。
2. `lz-nochild` = `lz-run` から `treeMatchesPair` だけで両子の `son` の先読みと `sink` 加算を削除。hash 先読みは残した。[4 MiB 混合・乱数およびソース](lz-nochild.tsv) では 0–5% 短縮したが、[8 MiB words](lz-words.tsv) の .lzma で 1290→1378 ms、変更前 1258 ms。長い履歴を使う並列 finder の悪化を避けるため一律の削除は不採用。
3. `lz-select` = `lz-nochild` で比較方向に応じて pointer、長さ、候補、書込先をそれぞれ三項演算子で選択。[結果](lz-select.tsv) は混合で 1% 未満の短縮、乱数・ソースでは逆に 1–2% 増。複雑化に見合わず不採用。両比較とも `--case xz-level6 --case lzma --corpus mixed --corpus random --input "$root/kaito-sources.tar" --runs 2 --require-identical`。ここまでの全比較で同一条件の圧縮結果の SHA-256 は一致した。
4. `lz-compare` = `lz-run` に戻して左右の子と hash の先読みを残し、BT4 の 2 位置同時検索だけ `lzmaTreeCompare` に変更。8 byte が残る間だけ unaligned load し、big endian の大小比較で枝を決め、XOR の先頭ゼロ数から一致長を得る。不一致位置の計算後に 1 byte を再ロードする依存がなくなる。端数は byte 比較。逐次版は独立した比較対象として変更なし。[測定](lz-compare.tsv) は 4 MiB 混合で XZ level 6 777.1→705.5、.lzma 485.7→437.3 ms、words 859.9→824.2 / 527.2→506.4、乱数 314.4→306.9 / 210.1→209.5、ソース 691.9→668.8 / 436.9→415.9。全件で圧縮結果も一致。採用候補。

```sh
python3 Tools/performance/compare.py "$root/lz-run" "$root/lz-compare" --case xz-level6 --case lzma \
  --corpus mixed --corpus random --corpus words --input "$root/kaito-sources.tar" --require-identical --runs 2 --output "$root/lz-compare.tsv"
```

最終的に `lz-compare` を採用。[8 MiB 再測定](lz-final.tsv)：`bz-wait` 比で反復は XZ level 6 68.28→6.02、.lzma 81.14→17.06 ms、混合 1693.6→1536.2 / 1034.6→953.1、words 1998.3→1921.6 / 1260.2→1247.6。すべて圧縮バイトが一致。Debug の下記テストは 32 件中 29 件合格、FullSize の 3 件は既定でスキップ。`LZMAPairedFinderTests` に追加したテストは `niceLen` 5,16,32,64,192,273 ごとに hash、両子、進行位置、候補を逐次版と照合し、折り返し・強制正規化も検証した。テスト後、実体側の 4 ファイルと作業コピーを `cmp` で照合した。

```sh
python3 Tools/performance/compare.py "$root/bz-wait" "$root/lz-compare" --case xz-level6 --case lzma \
  --corpus repeat --corpus words --corpus mixed --size 8388608 --require-identical --runs 2 --output "$root/lz-final.tsv"
swift test --package-path "$root/GyoshukuKit" -j 8 --filter 'LZMAPairedFinderTests|LZMAMultithreadedFinderTests|LZMAEncoderTests|LZMARawWindowSlackTests'
```

## PPMd H（7z / RAR）と I（ZIP）：展開

`pp-index` = `lz-compare` + arm64 で state 数 64 以上の `PPMdStateScan.index` を NEON 化。6 byte × 16 個を 3-way load 2 回で読み、偶数 lane の symbol を抽出し、一致しない lane を 255 として最小 index を取る。端数と小さい表は逐次処理。[結果](pp-index.tsv) は混合 7z 193.3→188.5 / ZIP 172.3→171.3 ms、乱数 987.2→964.8 / 777.4→769.1、words 63.2→63.2 / 72.6→73.1、ソース 281.8→280.8 / 280.4→276.3。単独では差が小さい。Release の `PPMd|RAR4|Rar4` は 112 件中 101 件合格、11 件スキップ。既存テストが count 1…256、全 symbol、重複時の最初の一致、非整列かつ末尾ぴったりの長さを検証する。

```sh
python3 Tools/performance/compare.py "$root/lz-compare" "$root/pp-index" --corpus mixed --corpus random \
  --corpus words --input "$root/kaito-sources.tar" --case 7z-ppmd --case zip-ppmd --require-identical --runs 2 --output "$root/pp-index.tsv"
swift test --package-path "$root/KaitoKit" -c release -j 8 --filter 'PPMd|RAR4|Rar4'
```

`pp-freq` = `pp-index` + H と I の `decodeSymbol2` で 64 state 以上は共通の NEON 集計。1 モデルにつき 256 byte の再利用領域に mask 適用後の各頻度を記録し、range の閾値が確定した後は 16 頻度の和ごとに読み飛ばし、該当 group だけ逐次選択する。escape の場合は選択しない。小さな表、非 arm64 は従来の逐次処理。利用可能 state 数、合計、閾値、区間、arena 範囲の検査は残す。[測定](pp-freq.tsv) は混合 7z 187.9→158.1 / ZIP 168.9→158.6、乱数 965.3→691.3 / 774.6→678.2 ms。words は 63.0→64.2 / 74.1→73.5、ソースは 280.2→282.8 / 279.1→279.1 で微差。既存 RAR4 3.24→3.22、ZIP cutoff 8.36→7.91。全件の展開同一、生成した圧縮結果も一致。

```sh
python3 Tools/performance/compare.py "$root/pp-index" "$root/pp-freq" --corpus mixed --corpus random \
  --corpus words --input "$root/kaito-sources.tar" --case 7z-ppmd --case zip-ppmd \
  --fixture "$root/KaitoKit/Tests/Fixtures/rar4/ppmd_lorem_rar300.rar.b64" \
  --fixture "$root/KaitoKit/Tests/Fixtures/zip-ppmd/random-o16-mem1m-cutoff.zip.b64" \
  --require-identical --runs 2 --output "$root/pp-freq.tsv"
```

### 圧縮レベルのマトリクス

`ref2` と `freq2` はそれぞれ初期基準版と `pp-freq` をレベル選択対応のプローブに再リンクしたもの。[64 KiB 混合の疎通結果](levels-smoke.tsv) は 378 組すべてで展開内容が原本と一致し、同一設定同士で packedSHA256 も一致。ウォームアップ後 1 回の確認で、速度の優劣判定には使わない。レベル指定に対応する全経路を列挙：Deflate 0…9 ×4、bzip2 1…9 ×4、Zstd 1…19 ×3、LH5/6/7 1…9 ×3、PPMd 1…9 ×2、LZMA 系 0…9 × 通常 / extreme ×10。`--files 2` 以上では単体を除いた 280 組。個別には `--case zip-lzma-level9-extreme` のように指定する。任意の辞書サイズや PPMd order / memory の組合せの網羅ではない。

```sh
python3 Tools/performance/compare.py "$root/ref2" "$root/freq2" --levels --size 65536 --runs 1 --rounds 1 --output "$root/levels-smoke.tsv"
awk -F '\t' 'NR==1{next} NR%2==0{digest=$11;next} $11!=digest || $11=="varies"{print $4;bad++} END{print (NR-1)/2,bad+0}' "$root/levels-smoke.tsv"
```

### PPMd 展開の表引きと境界検査

`pp-freq` の Release `PPMd|RAR4|Rar4` も 101 件合格、11 件スキップ。追加した `PPMdStateScanTests.testMaskedFrequenciesAndSelectionAcrossEveryContextSize` は 1…256 state の非整列入力、mask の 0 / 3 / 255、選択可能な区間の最初と最後、合計に達した際の nil、古い頻度値の残留を検査する。

`pp-tbl` = `pp-freq` の 1 回の TBL + 3 回の依存する TBX を、独立な 4 回の TBL と二段の OR に交換。symbol から 0 / 64 / 128 / 192 を 8 bit で引くと、必ず 1 表だけ添字 0…63 になり、他は範囲外で 0 になる。`measure` と `select` は同じ閾値 64 で分岐する。[2 MiB 展開](pp-tbl.tsv)、単位 ms、`lz-compare` → `pp-freq` → `pp-tbl`：混合 7z 99.72 → 82.99 → 80.65、ZIP 88.50 → 82.35 → 80.86、乱数 502.71 → 354.57 → 351.32 / 391.03 → 335.08 → 333.17、words 33.92 → 33.79 → 33.84 / 40.30 → 40.13 → 39.93。後二者の差は小さいが、長い表で微改善する `pp-tbl` を採用。AddressSanitizer 付き Debug の下記 48 件は全件合格。

```sh
python3 Tools/performance/compare.py "$root/lz-compare" "$root/pp-freq" "$root/pp-tbl" --size 2097152 \
  --case 7z-ppmd --case zip-ppmd --corpus mixed --corpus random --corpus words --require-identical --runs 3 --output "$root/pp-tbl.tsv"
swift test --package-path "$root/KaitoKit" -j 8 --sanitize=address --filter 'PPMdStateScanTests|SevenZipFilterTests|SingleFileFormatTests|PPMd7|PPMdVarI'
```

## PPMd H / I：圧縮

- `pp-encode4` = `pp-tbl` + 圧縮の suffix で残りが 4 state を超える間、6 byte 刻みの LE 16 bit 語を 4 個取り、一致がなければ mask 適用後の頻度を一括加算。一致 group と端数は元の逐次ループに任せる。一致後も奇数調整の後に 4 個ずつ加算し 2 個の端数を処理する。最初の [2 MiB とソースの結果](pp-encode4.tsv)：混合 7z 68.04 → 64.34 / ZIP 68.10 → 64.98、乱数 361.95 → 333.38 / 350.47 → 323.39、words 30.18 → 28.23 / 33.56 → 33.75、ソース 168.61 → 171.48 / 178.05 → 178.63 ms。
- `pp-encode2` はその前半・後半をともに 2 個の packed 語に縮小。[3 方式再測定](pp-encode2.tsv) の乱数 7z は基準 → 4 個 → 2 個で 355.80 → 332.93 → 341.57、ZIP 348.68 → 321.82 → 334.53。ソース 7z 167.77 → 169.32 → 164.54、ZIP 178.36 → 178.91 → 179.63。ソースの差は方向が揃わず、乱数では 4 個が優勢。圧縮側の純 Swift 方針から C の NEON 補助関数を増やす案は実装せず。

```sh
python3 Tools/performance/compare.py "$root/pp-tbl" "$root/pp-encode4" --size 2097152 --case 7z-ppmd --case zip-ppmd \
  --corpus mixed --corpus random --corpus words --input "$root/kaito-sources.tar" --require-identical --runs 2 --output "$root/pp-encode4.tsv"
python3 Tools/performance/compare.py "$root/pp-tbl" "$root/pp-encode4" "$root/pp-encode2" --size 2097152 --case 7z-ppmd --case zip-ppmd \
  --corpus mixed --corpus random --corpus words --input "$root/kaito-sources.tar" --require-identical --runs 2 --output "$root/pp-encode2.tsv"
```

- `pp-encode-both` は `pp-encode4` の suffix に加え、first-state fast path 後の通常探索でも残り 5 state 以上で 4 個ずつ先読み。通常の探索では mask は使わず頻度の和を加算。[比較](pp-encode-both.tsv)：乱数 7z が基準 → suffix のみ → 両方で 357.04 → 328.90 → 318.19、ZIP 355.68 → 321.17 → 320.65 ms。ただし words の ZIP が 32.86 → 33.24 → 34.26。短い探索で先読みが無駄な可能性。
- `pp-encode16` は両方の先読みを残り 16 state（96 byte）以上に限定。[6 標本の再比較](pp-encode16.tsv)：混合 7z が基準 → 両方 → 閾値 16 で 66.23 → 61.06 → 60.15、ZIP 67.79 → 64.00 → 63.79。乱数 362.03 → 320.61 → 322.25 / 349.63 → 320.75 → 320.64、words 28.25 → 26.54 → 26.24 / 33.49 → 34.16 → 33.52、ソース 168.85 → 168.55 → 165.39 / 174.81 → 180.35 → 177.39。閾値 16 を選択。ソース ZIP はなお約 1.5% 遅い。全試行で元の内容と圧縮 byte 列の両方を照合。ZIP の EOF は -1 なので UInt8 に丸めず、既存の Int 比較を保つ。符号化区間・モデル更新・取消間隔は変更なし。

```sh
python3 Tools/performance/compare.py "$root/pp-tbl" "$root/pp-encode4" "$root/pp-encode-both" --size 2097152 --case 7z-ppmd --case zip-ppmd \
  --corpus mixed --corpus random --corpus words --input "$root/kaito-sources.tar" --require-identical --runs 2 --output "$root/pp-encode-both.tsv"
python3 Tools/performance/compare.py "$root/pp-tbl" "$root/pp-encode-both" "$root/pp-encode16" --size 2097152 --case 7z-ppmd --case zip-ppmd \
  --corpus mixed --corpus random --corpus words --input "$root/kaito-sources.tar" --require-identical --runs 3 --output "$root/pp-encode16.tsv"
```

### PPMd の確認と速度優先プロファイル

- KaitoKit `pp-tbl` の Release `--filter 'PPMd|RAR4|Rar4'` は 112 件中 11 skip、失敗 0。GyoshukuKit `pp-encode16` の Release `GYOSHUKU_LARGE_ENCODER_TESTS=1`、`--filter 'PPMdEncoderTests|PPMdWriterOptionsTests|LZMAEncoderTests'` は 27 件全て成功（LZMA 18、PPMd 8、option 1、8 MiB 乱数・20 MiB テキストを含む）。
- `--include-speed` で各圧縮条件の直後に `WriterOptions.prefersSpeed = true` 版を測る。`--case xz-speed` のような直接指定も可。旧 probe は非対応のため HEAD のコードを `ref3`、ここまでの変更版を `pp-speed` として再リンク。最初の patch は Swift 側の文脈が合わず Python のみ反映、Swift の指定箇所を確認して追加。[両モード疎通](speed-smoke.tsv) は `--case xz --case zip-ppmd --include-speed --size 65536 --runs 1 --rounds 1 --require-identical`、同じモード同士で圧縮結果も一致。

## bzip2 展開：並列度、再構成と境界探索

外部エンコーダ（Python `bz2`）で単一 stream を 16 個、level の異なる連結 stream を 9 個用意。`--fixture` で reader だけを計測する。比較用に実行ファイル名末尾の `-数字` で run の block 上限だけを変える一時ビルドを用意（`bzwidth-9`、`-6`、`-4`、`-3`、`-2`、`bzw-1` はハードリンク。製品で引数を参照しない）。指定のない試行は `--runs 2 --rounds 2 --require-identical`。

```sh
python3 -B - "$root" <<'PY'
import bz2, sys
from pathlib import Path
sys.path.insert(0, 'Tools/performance')
from compare import payload
root = Path(sys.argv[1])
single, joined = root / 'bz-samples', root / 'bz-joined'
single.mkdir(exist_ok=True); joined.mkdir(exist_ok=True)
for kind, mib in [('mixed',4), ('random',4), ('repeat',4), ('mixed',32), ('words',32), ('random',16), ('mixed',64), ('repeat',64)]:
    data = payload(kind, mib << 20)
    for level in (1, 9):
        (single / f'{kind}-{mib}-l{level}.bz2').write_bytes(bz2.compress(data, compresslevel=level))
for kind, size in [('mixed',4096), ('random',512), ('repeat',16)]:
    parts = [bz2.compress(payload(kind, size), compresslevel=level) for level in range(1,10)]
    for count in (16,256,1024):
        (joined / f'{kind}-{count}.bz2').write_bytes(b''.join(parts[index % 9] for index in range(count)))
PY
fixtures=(); for archive in "$root"/bz-samples/*.bz2; do fixtures+=(--fixture "$archive"); done
python3 Tools/performance/compare.py "$root"/bzwidth-{9,6,4,3,2} "$root/bzw-1" "${fixtures[@]}" --require-identical --runs 2 --output "$root/bzw.tsv"
```

- [幅 9/6/4/3/2/1 比較](bzw.tsv)：level 9 では幅 9 → 1 で混合 4 MiB 43.04 → 13.85 ms、32 MiB 118.03 → 40.11、64 MiB 131.01 → 66.80、乱数 4 MiB 136.61 → 36.58、16 MiB 277.93 → 68.22。level 1 の混合 64 MiB は逆に 58.81 → 71.39、幅 4 なら 58.43。RLE のため block の出力は level × 100,000 B を超え得る。反復 64 MiB、level 9 は 1 block だけでも出力上限 16 MiB を超え、直列へ戻るので 29.65 → 30.30。
- `bzslice`：run ごとに残り全体を再コピーせず `ArraySlice` の窓にして補充時にだけ詰める。先頭の level を読む添字は `startIndex` 基準に変更。再構成は `[UInt8]` → `Data` のコピーをなくし、整列時は一括転送、それ以外は 8 byte の非整列読取 + 1 byte でシフト、末尾のみ逐次。[単一 stream](bzslice.tsv) は `bzwidth-9 bzw-1 bzslice-1 bzslice-4`。乱数 4 MiB level 9 の幅 1 で 37.32 → 34.85、混合 64 MiB 67.24 → 65.20、乱数 16 MiB 65.11 → 67.33 と小差。[連結](bzjoined.tsv) は `bzwidth-9 bzslice-1`、`bz-joined/*.bz2` に差し替え。1024 個の混合 45.75 → 44.68、乱数 45.43 → 44.74 ms。ここでは割り当て削減だけを大きな速度差としない。

### 境界探索・出力確保・最終選択

- `bzindex`：従来の block / EOS 各 8 整列と stream header の個別探索を、4 byte 刻みの単一走査に置換。開始位置 `cursor...cursor+3` に対して共通する `cursor+4` と `cursor+5` は magic 内の完全な 2 byte または BZh + 桁 + magic 先頭の一部。64 KiB の UInt8 表で候補の種類・ずれを特定し、全体を照合。表構築時に異なる候補への衝突がないことを検査する。marker の列は元から順序付き、テスト注入時のみ再整列。9 byte 重なりの窓、CRC、偽の候補から直列に戻す経路は維持。
- [探索単体](bz-scan.tsv) と [保存した計測器で再試行](bz-scan-final.tsv)：25 入力で全位置・種類の一致を要求。比較用の並べ替え込みで交互に 8 回測り、昇順の 5 番目。乱数 16 MiB level 9 は 18.46 → 1.26 ms、再試行 19.15 → 1.28。混合 64 MiB level 1 は再試行 14.36 → 1.01。反復 1024 連結は同 0.050 → 0.076。極小の stream が密なときは探索だけなら旧方式が速い。
- [書庫での探索変更](bzindex.tsv)：`bzslice-1 bzindex-1 bzslice-4 bzindex-4` の順で比較。幅 1 の混合 64 MiB level 1 は 70.74 → 62.79 ms、乱数 4 MiB level 1 は 14.28 → 11.74、同 16 MiB level 9 は 63.52 → 65.54、混合 1024 連結は 44.81 → 44.25。探索の倍率は全体の倍率にならない。
- [出力の遅延確保](bzchunk.tsv)：`bzindex-1 bzchunk-1 bzindex-4 bzchunk-4`。上限（最大 16 MiB）を run ごとに先に確保して切り詰める代わりに、256 KiB ごと、末尾は残り上限までだけ確保。予約額は不変。上限ぴったりの 1 byte 終端検査、入力残量検査、放棄確認を維持。幅 1 で 1024 連結の混合 44.11 → 6.27、乱数 43.87 → 5.01、反復 43.79 → 3.41 ms。混合 64 MiB level 1 は幅 1 で 63.62 → 51.31、幅 4 で 54.72 → 51.26。混合 4 MiB level 9 は幅 1 で 12.91 → 12.52、幅 4 で 41.28 → 40.18。幅 1 固定を採用し、複数 block 用配列と試験用の切替を撤去した。

```zsh
mkdir -p "$root/bz-scan-final"
cp Tools/performance/Bzip2ScanProbe.swift "$root/bz-scan-final/main.swift"
git -C ../KaitoKit show 6b70d24:Sources/KaitoKit/Codecs/Bzip2/Bzip2StreamLayout.swift | sed 's/enum Bzip2StreamLayout/enum ReferenceLayout/' > "$root/bz-scan-final/ReferenceLayout.swift"
swiftc -O -whole-module-optimization -swift-version 6 ../KaitoKit/Sources/KaitoKit/Codecs/Bzip2/Bzip2StreamLayout.swift "$root"/bz-scan-final/*.swift -o "$root/bz-scan-final/probe"
"$root/bz-scan-final/probe" "$root"/bz-{samples,joined}/*.bz2 > "$root/bz-scan-final.tsv"
fixtures=(); for archive in "$root"/bz-{samples,joined}/*.bz2; do fixtures+=(--fixture "$archive"); done
# bzindex / bzchunk の旧試作比較は上記 4 個の実行ファイルと --runs 2 を使用。
python3 Tools/performance/compare.py "$root/pp-speed" "$root/bz-final" "${fixtures[@]}" --require-identical --runs 3 --output "$root/bzfinal.tsv"
cases=(); for scenario in $("$root/bz-final" --list-levels | rg bzip2); do cases+=(--case "$scenario"); done
python3 Tools/performance/compare.py "$root/pp-speed" "$root/bz-final" "${cases[@]}" --corpus mixed --corpus random --corpus repeat --require-identical --runs 1 --rounds 2 --output "$root/bz-levels.tsv"
for threads in 1 2; do
  python3 Tools/performance/compare.py "$root/pp-speed" "$root/bz-final" --threads "$threads" --case bzip2 --case 7z-bzip2 --case tar-bzip2 --case zip-bzip2 --corpus mixed --corpus random --corpus repeat --require-identical --runs 2 --output "$root/bz-t$threads.tsv"
done
```

- [採用版](bzfinal.tsv)（`pp-speed` は bzip2 書込の変更済み・展開変更前）。単独 level 9、混合 4 / 32 / 64 MiB は 42.18 → 12.63 / 117.83 → 34.51 / 129.63 → 62.87 ms、乱数 16 MiB は 274.71 → 67.11。反復 64 MiB level 1 は 27.50 → 3.31、level 9 は上限越えの直列再生が残り 27.77 → 28.94。混合 1024 連結は 45.59 → 6.42。上記 6 表（`bzw` から `bzfinal`、探索単体以外）の 428 行全てで別途 `payload` から再計算した SHA-256 と一致。最初の照合スクリプトは `random-16` の MiB と連結数を同一視したため、キャッシュキーを種類・数値・連結の有無に修正。連結の正解は 4096 / 512 / 16 byte の元入力 × 連結数。
- [4 形式 × 9 level × 3 入力](bz-levels.tsv) は全て書庫・展開結果一致。展開時間の旧/新の 36 条件中央値は混合 3.64、乱数 3.83、反復 1.19 倍。反復 7z level 7 は 2.01 → 2.22 ms。[1 thread](bz-t1.tsv) は混合 1.00、乱数 1.00、反復 1.03 倍、[2 threads](bz-t2.tsv) は 1.85 / 1.69 / 1.07 倍（方式別の既定 level、各 4 条件の中央値）。短時間の僅差は結論に使わない。
- KaitoKit の新規テストは全整列・開始 byte・各 level・窓の末尾、再構成と逐次版の一致、出力上限と chunk 端数。Release `Bzip2|BZip2|DecodeParallel|CompressedTar` 初回 66 件中 1 件失敗：`testBzip2EarlierCorruptRunWinsOverLaterScannerReadFailure` で 2 job が level 1 の 1 MiB 窓内に収まり、後続 read がそもそも起きない。先行破損が優先される点は一致。同じ長さの乱数の level を 9 にし、2 job 目を確実に次の窓へ送った。エラー順、後続失敗の発生、fallback 回数の assert は全て維持。`--sanitize=address` で `ParallelBzip2DecompressorTests|ContainerParallelCodecTests` 19 件と修正後の同テスト 1 件が成功。
- 同じ Release フィルタを再実行。66 件中成功 65、失敗 0、環境の Info-ZIP が bzip2 非対応のため比較 1 件のみ skip。

## LHA 圧縮：LH5・LH6・LH7 の探索とビット出力

GyoshukuKit `Compression/LH5Encoder.swift`。辞書 8 / 32 / 64 KiB、3 byte の hash、探索上限 `8 << (level - 1)`、8・9 で lazy、最長 256 byte。同長のときに直近を選ぶ順序を変えない。`-lh0-` フォールバックで差が隠れないよう、**圧縮データそのもの**を `Original.encode`（変更前の単体ファイルを改名）と毎回 `==` で比較した。1 MiB ずつ、1 回の warm-up、開始する実装を順に替えつつ各 4 回の中央値、level 1/6/9。各表は同じ行の組の中で比較。`source` は KaitoKit の `Sources` の tar 先頭 1 MiB。試作の `Int32` はこのサイズだけでの評価で、製品では使わない。

1. [skip](lha-skip.tsv)：距離 1 の部分一致で同じ byte が続く候補を後ろへ 8 byte、端数 1 byte ずつ読み飛ばす。混合 LH7 level 6 は 18.54 → 18.90、9 は 92.70 → 98.08 ms、乱数 LH5 も 12.44 → 13.31。対象外の探索にも分岐が増え不採用。
2. [small / group](lha-groups.tsv)：絶対位置の連鎖を `Int` から `Int32` に縮小するだけの版と、head と各 ring slot に直近 4 位置を持たせる `SIMD4<Int32>` 版。登録時に旧 head を slot に保存し、先頭へ現位置を押し込む。4 候補を順番に処理して最古の slot から次の 4 件を一括で読む。単語列 LH7 level 6 は 85.49 → 76.32 → 38.38 ms。反復は 0.66 → 0.69 → 1.03 ms。
3. [pair / fast](lha-pairs.tsv)：group を 2 候補に減らし、さらに探索の強制 inline と先頭・最良長末尾の 2 byte 照合を試した。単語列 LH7 は元 84.17、group 38.37、pair 56.53、fast 53.53 ms。表を小さくしても長い chain で不利。
4. [delta / quad / wide](lha-width.tsv)：delta は head を 32 bit、slot はその位置からの相対差 - 1 を `SIMD4<UInt16>` に保持し、挿入時に加算飽和。計測前に距離 65536 と未登録が衝突しないよう番兵を修正。反復 LH7 0.59 → 7.94 ms で不採用。quad は group に 2 byte 照合だけ追加、単語列 LH7 は 89.30 → 33.66 ms。wide は group を 8 候補にし、同 30.32、混合 level 9 は 88.24 → 30.45、反復 0.59 → 3.48 ms。1 slot が 32 byte になり使用量も多く不採用。
5. [run / split](lha-run.tsv)：quad の位置を 1 起点 `UInt32`・0 番兵にし、距離 1 の 10 byte 以上で hash が同じ区間を一括登録。先頭 4 位置は通常通り、あとは 4 位置を同時に +1、末尾 2 位置は次の byte により hash が変わるので通常通り。反復 LH7 は元 0.65、quad 1.00、run 0.58 ms。split では head を 1 位置だけにして挿入ごとに直前 slot も読む。反復 0.54 だがソース LH7 14.72 → 15.68、単語列 32.89 → 35.07 ms で見送り。
6. [eager / compact / loose](lha-eager.tsv)：run に順に (a) 現位置の hash を一度だけ求め探索直後に必ず登録、次位置の lazy 探索とは二重登録しない、探索を inline、(b) command を 2 × UInt16 に縮小、(c) MSB bit writer の上位不要 bit を毎回マスクせず端数を渡す箇所でのみマスク。乱数 LH7 の元 / run / eager / compact / loose は 22.10 / 21.55 / 20.48 / 19.77 / 18.88 ms。LH5 でも 12.29 → 11.36 ms。3 変更を採用。
7. [zero / ahead](lha-ahead.tsv)：loose の head 初期化を `calloc` に変更する版と、次の group を先に読む版。混合 4096 byte LH7 は 0.086 / 0.087 / 0.085、1 MiB ソースは 13.82 / 14.00 / 13.99 ms。再現性ある優位がなくどちらも入れない。
8. [整形後の採用候補](lha-final.tsv)：1 MiB level 6、混合 LH5 / LH6 / LH7 は 8.09 → 7.16 / 15.13 → 10.24 / 17.84 → 11.29 ms、ソース LH7 24.18 → 14.11、単語列 LH7 83.91 → 32.67。小入力を含む 72 条件で同一。専用プローブ作成時に sed の置換でパッチの行頭が落ち、古い試作名を参照してコンパイル失敗。明示的な置換で修正、失敗時の計測値はない。

`previous` の初期化は省略できる。hash の降順の位置が辞書内である間はその位置の登録が必ず済み、同じ slot はまだ再利用されていない。ちょうど一周前の位置も現位置を登録する前に探索する。探索上限は 4 の倍数。通常の入力は 1 MiB + 履歴以内で、単体 API にも 32 bit 上限を明示した。メモリとの交換あり。1 worker の辞書 + 32,768 command の概算は LH5 が 576 + 512 → 1152 + 128 KiB、LH7 が 1024 + 512 → 2048 + 128 KiB。実測 RSS ではない。純粋な同じ byte の run だけが連続登録の対象で、hash 衝突だけでは発動しない。

再現コマンド（冒頭と同じ基準、`root` は一時ディレクトリ）。試作の表は実験記録、再実行用ソースは元と採用版のみ。`LHAProbe.swift` は `main.swift` としてコンパイルする。

```sh
mkdir "$root/lha"
git -C ../KaitoKit archive 6b70d24 Sources > "$root/kaito-sources.tar"
sed 's/enum LH5Encoder/enum Original/' "$root/GyoshukuKit/Sources/GyoshukuKit/Compression/LH5Encoder.swift" > "$root/lha/Original.swift"
sed -n '/^public enum LHACompressionMethod:/,/^    var windowSize:/p' "$root/GyoshukuKit/Sources/GyoshukuKit/API/WriterOptions.swift" > "$root/lha/Types.swift"
printf '}\nenum WriterError: Error { case invalidState }\n' >> "$root/lha/Types.swift"
cp Tools/performance/LHAProbe.swift "$root/lha/main.swift"
python3 - "$root/lha" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, 'Tools/performance')
from compare import payload
target = Path(sys.argv[1])
for kind in ['mixed', 'random', 'words', 'repeat']:
    (target / f'{kind}.bin').write_bytes(payload(kind, 1 << 20))
for size in [128, 4096, 32768]:
    (target / f'mix-{size}.bin').write_bytes(payload('mixed', 1 << 20)[:size])
(target / 'source.bin').write_bytes((target.parent / 'kaito-sources.tar').read_bytes()[:1 << 20])
PY
swiftc -O -whole-module-optimization -swift-version 6 "$root"/lha/*.swift ../GyoshukuKit/Sources/GyoshukuKit/Compression/LH5Encoder.swift -o "$root/lha/probe"
"$root/lha/probe" "$root"/lha/*.bin > "$root/lha-final.tsv"
cases=(); for scenario in $("$root/candidate" --list-levels | rg '^lha-'); do cases+=(--case "$scenario"); done
python3 Tools/performance/compare.py "$root/baseline" "$root/candidate" "${cases[@]}" --corpus mixed --corpus random --corpus repeat --corpus words --require-identical --runs 1 --rounds 2 --output "$root/lha-levels.tsv"
python3 Tools/performance/compare.py "$root/baseline" "$root/candidate" --case lha-lh5 --case lha-lh6 --case lha-lh7 --size 4096 --files 128 --corpus mixed --corpus random --require-identical --runs 3 --rounds 2 --output "$root/lha-batch.tsv"
```

- [書庫全体](lha-levels.tsv) `bz-final` → `lh-write`（LHA 圧縮変更のみ）。4 MiB × 4 入力 × 3 方式 × 9 level の全 108 条件で書庫・展開結果とも一致。書込時間の旧/新の 27 条件中央値は混合 1.13、乱数 1.07、反復 1.02、単語列 1.33 倍。単語列 LH7 level 6 101.12 → 40.37 ms、混合 LH7 level 9 105.77 → 47.83。反復 LH7 level 3 は 3.33 → 3.39。各 2 回のため単発の外れ値に注意。
- [4 KiB × 128 ファイル](lha-batch.tsv) は 6 条件で書庫・展開一致、0.97〜1.03 倍で実質同等。混合 LH7 は 3.43 → 3.52 ms。
- GyoshukuKit Release `--filter 'LH5|LHA'` 95 件中 92 件成功、速度・巨大 offset・大件数の opt-in 3 件 skip。`--sanitize=address --filter 'testRunRegistrationWithFullHistory|testLH5BitsAppendEveryRemainder|testMaximumLengthAndFullWindowDistance'` は 3 件成功。`testRunRegistrationWithFullHistory` の SHA-256 は変更前の `Original.write` でテストと同じ 89,073 byte（末尾は A × 513）に履歴 8192/32768/65536 byte、level 1/6/9 を指定して算出した。新実装で再生成しない。

## LHA 静的 Huffman 展開（LH4〜7、LHArk、LHX、ARJ 1〜3）

`Tools/performance/LHAReadProbe.swift` は旧エンコーダの level 6 を使い、圧縮で拡大する乱数も stored に逃がさず比較した。旧・新 Swift ソースを同時に WMO、1 MiB × 5 種 × LH5/7/6、出力チャンク 4/128 KiB。初期化と出力のゼロ埋めを除く `read` ループを計時。初回除外、順序を回して 8 回の中央値、毎回元データ・長さ・完了を照合。以下は断りのない限り LH7、128 KiB、ms。別ビルド間ではなく同一 TSV 内の差で判断。

1. [分離](lh-read-first.tsv)：`fast` は検証済み幅の wrapping 演算、peek 後の重複した refill 判定をなくす（乱数 4.697 → 4.115）。`short` は即時リング更新のまま非重複の 4〜8 byte を UInt32 で前後から読む（LH5 単語 3.079 → 2.334）。`direct` は現在の出力も辞書として使い、次回必要な履歴だけ最後に一括保存（反復 0.074 → 0.053、ソース 2.230 → 1.984、混合 1.684 → 1.515）。
2. [組合せ](lh-read-second.tsv)：`joint` = fast + direct、`brief` はさらに出力内 4〜8 byte コピー、`burst` は実入力 44 bit、ブロックと出力と宣言残りが 4 以上なら 11 bit 表で literal 4 連続を試す（一致・分岐で通常経路へ）。base/joint/brief/burst の乱数 4.647/3.966/3.978/3.193 に対し単語 2.051/1.682/1.718/1.814。
3. [短い一致](lh-read-third.tsv)：`triple` は brief を 2〜16 byte（UInt16/32/64）に拡張。`quick` は先頭 literal の後に限りさらに 4 個試す。`fused` は一致で最後の peek を再利用。base/brief/triple/quick/fused の単語 2.033/1.701/1.154/1.200/1.254、乱数 4.686/3.987/3.976/3.287/4.291。
4. [共通化](lh-read-fourth.tsv)：`copyLZMatch` と `appendLZHistory` を分離し他方式は即時反映を維持。表・カーソル側で連続 literal を判定、`pair` 2、`ready` 4、`five` 5 個。`plain` は ready + 位置と長さをインライン化、通常位置は `&<<` と OR。base/quick/pair/ready/five/plain の単語 2.030/1.206/1.086/1.088/1.068/1.019。混合 1.645 → 1.141、乱数は base 4.569、quick 3.158、plain 3.985。
5. [分岐・算術](lh-read-fifth.tsv)：`hot` は plain の branchFlag 判定を分離、`wide` はさらに 5 連続。`flat` は hot のシフト・残量減算を overrun 判定より前へ、`twin` はさらに出力・期待量の検査と更新を wrapping 演算に変更。単語 plain/hot/wide/flat/twin は 1.010/1.050/1.054/1.095/1.106。採用せず。
6. [対照](lh-read-sixth.tsv)：`alone` は plain から連続 literal だけ除く。`scale` は 4/11/44 を直接指定、`run` は quick のカーソル内連続処理 + 新共通関数とインライン化、`auto` は repeat-while と通常右シフト。乱数 base/plain/alone/scale/run/auto は 4.699/4.042/2.721/4.024/3.162/4.055。混合 1.623 → 1.078（run 1.065）、単語 2.078 → 1.161（scale 1.061）。乱数と実装量に有利な **alone** を選択、使用しない表・カーソル処理も削除。
7. [最終コード単体](lh-read-final.tsv)：乱数 4.759 → 2.809、反復 0.074 → 0.041、混合 1.669 → 1.085、単語 2.051 → 1.124、ソース 2.233 → 1.342。混合 128 byte も 4.5 → 4.4 µs。
8. [実パッケージ](lh-read-archive.tsv)：`lh-write` → `lh-reader`、書庫化 12 条件で圧縮バイト列・復元一致。4 MiB 混合の open + 展開は LH5/6/7 で 7.98 → 5.07、7.13 → 4.57、7.10 → 4.73。単語 LH5 12.52 → 5.87。別途 15 既存・生成書庫の復元・項目も旧版一致。即時反映側の LArc は 1.48 → 1.42 から 5.60 → 5.70、7z Deflate64 は 0.281 → 0.287。これだけで LHArk・LHX や全 ARJ 方式の速度は推定しない。

`LHAStaticHuffmanDecoderTests` に辞書折返し・短いコピー・分割出力・実ビット不足の検査を追加。KaitoKit Release `--filter 'LH5|LHA|LArc|ARJ|Deflate64|LZHUF'` は 168 件中 146 件成功・22 skip、Compat 1 件成功。ASan `--filter 'LHAStaticHuffmanDecoderTests|LHLegacyDecoderTests|LZWindowCopyTests|Deflate64DecompressorTests'` は 40 件成功。再測定は前節の `lha` の準備後、zsh で次の通り。

```sh
target=$root/lhr; mkdir "$target"; sub=../KaitoKit/Sources/KaitoKit
cp Tools/performance/LHAReadProbe.swift "$target/main.swift"; cp Tools/performance/ReadBenchmark.swift "$target/"
cat "$root/KaitoKit/Sources/KaitoKit"/Codecs/{LZWindowCopy,LHA/LHAStatic*}.swift | sed 's/LHAStatic/OriginalStatic/g;s/copyLZMatchThroughWindow/copyOriginalMatchThroughWindow/g' > "$target/Before.swift"
swiftc -O -whole-module-optimization -swift-version 6 "$sub"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget}.swift "$sub"/Codecs/{Decompressor,LZWindowCopy,LHA/LHAPackedInputStorage,LHA/LHAStatic*}.swift "$root"/lha/{Original,Types}.swift "$target"/*.swift -o "$target/probe"
"$target/probe" "$root"/lha/{random,repeat,mixed,words,source,mix-128,mix-4096,mix-32768}.bin > "$root/lh-read-final.tsv"
mkdir "$root/larc"
for type in random mixed repeat words source; do python3 ../KaitoAccelLab/Scripts/make_larc_corpus.py "$root/larc" "$type" "$root/lha/$type.bin"; done
set -o pipefail
for file in "$root"/larc/*.lzh; do name=${file:t}; lha pq "$file" | cmp - "$root/lha/${name%-*}.bin" || exit 1; done
fixtures=(); for file in "$root"/larc/*.lzh "$root"/KaitoKit/Tests/Fixtures/{lha/*.b64,arj/basic.arj.b64,sevenzip-deflate64/deflate64-solid.7z.b64}; do fixtures+=(--fixture "$file"); done
python3 Tools/performance/compare.py "$root/baseline" "$root/candidate" --case lha-lh5 --case lha-lh6 --case lha-lh7 --corpus mixed --corpus repeat --corpus words --input "$root/kaito-sources.tar" "${fixtures[@]}" --runs 3 --rounds 2 --output "$root/lh-read-archive.tsv"
```

LArc 10 件は配布済み `lha` でも原文と比較し全件一致。`lha p` は装飾行を出すので `pq` に変更。書庫全体の比較は当時の `lh-write` では両側に圧縮変更を入れ `--require-identical` も付けた。最初の基準版と比べる場合も圧縮バイト列の一致を確認できる。

## LArc 展開（LZS / LZ5）

直前の節の 10 書庫を使用。単体は `ReadBenchmark.swift` の 4 / 128 KiB 出力、初期化除外、1 回捨てて 8 回の中央値、順番を毎回回転。展開データ・長さ・終了状態を毎回検査。以下は 128 KiB、単位 ms、各 `arc-*.tsv` に全試行。比較両側とも静的 LH までの共通処理を利用。

- `arc-first`: local は cursor、辞書位置、保留中の一致などをローカル変数にし、呼び出し先の出力を履歴として使用。`defer` で最後に状態と辞書を更新。peek はさらに LZS の専用カーソルを末尾 8 byte 付きの `LHAStaticBitCursor` に統合し 16 bit 先読み、9 / 16 の消費長だけで検査。flag はさらに LZ5 で 0xFF かつ入出力各 8 byte 以上なら丸ごと転送。slide は flag の LZS を毎回 32 bit BE ロードに変更。乱数 LZS は旧 5.348 → 1.075 / 0.607 / 0.613 / 2.589、LZ5 は 4.033 → 1.727 / 0.975 / 0.171 / 0.159。混合の flag は 3.098 → 0.439 / 2.557 → 0.389。flag を継続。
- `arc-second`: flag から sentinel は LZ5 のフラグ残数を UInt16 の bit 8 で表現、down は一致の処理を同一ループ反復の後半に移動、quick は検査済み整数の wrapping 演算・距離 0 を二重マスクで一周に変換、burst は LZS の 27 bit を覗いて 3 個ともリテラルなら一括消費、combo は全部併用。LZS 乱数 0.634 → 0.628 / 0.607 / 0.632 / 0.338 / 0.308、混合 0.438 → 0.529 / 0.426 / 0.418 / 0.461 / 0.461。LZ5 単語 1.002 → 1.096 / 1.014 / 0.984 / 1.029 / 0.966。burst だけ後で再評価。
- トークンを集計。単語は一致長 7、3、6 が多く、ソースは 3、4 に集中。混合 LZ5 は全リテラルのフラグ群 16,159、距離 1 が約 5.8 万。長いコピーだけでなく短いコピーの分岐を減らす方針に変更。
- `arc-third`: pair はパディングを利用し LZ5 の 2 byte を先読みして消費量を検査、wide は同一出力内の非重複長 17 以上を SIMD16 + 末尾 UInt16、broad は出力残量と距離が 18 以上で参照が出力内なら実長にかかわらず 16 byte と必要時のみ末尾 2 byte、fast は短い一致に UInt64、swift は quick + down + pair。LZS 単語 flag 0.925 → 0.924 / 0.873 / 0.487 / 0.607 / 0.865、LZ5 ソース 1.393 → 1.340 / 1.364 / 1.001 / 1.190 / 1.475。
- `arc-fourth`: broad の末尾も固定で書く block (16 + 2)、距離・残量とも 32 以上限定で 32 byte 書く full、block に距離 1 の 18 byte broadcast を加えた flat、flat + burst + quick の fastest、block + quick の low。LZ5 単語 broad 0.518 → 0.474 / 0.559 / 0.484 / 0.498 / 0.494。LZS 反復は 0.224 → 0.227 / 0.236 / 0.135 / 0.136 / 0.231。flat が有利。
- `arc-fifth`: tidy は flat + burst から `defer` をやめ成功時のみ書き戻す、declared は flat の書き戻しだけ変更、common は tidy の固定転送の条件とロードを共通化、snug は common + quick。LZS ソース flat 0.803 → 0.864 / 0.901 / 0.912 / 0.948、乱数 0.615 → 0.324 / 0.620 / 0.317 / 0.343。**flat + burst、defer あり**を採用。
- `arc-final` 乱数 LZS / LZ5 5.456 → 0.301 / 3.956 → 0.198、反復 1.539 → 0.147 / 1.319 → 0.127、混合 3.009 → 0.350 / 2.531 → 0.348、単語 5.264 → 0.569 / 4.594 → 0.525、ソース 5.170 → 0.826 / 4.729 → 0.922。LH1 と測定コードを共用した後も `arc-recheck` で再確認。モジュールキャッシュ書き込み拒否時は許可を得て実行。
- `arc-archive` は `lh-reader` → `arc-reader`、書庫を開く処理込み。混合 3.202 → 0.426 / 2.927 → 0.439、ソース 5.328 → 0.912 / 4.876 → 0.926、全 10 件で 5.3〜16.6 倍。出力ダイジェスト一致。

固定幅転送は呼び出し元の残量と宣言残量の小さい方が 18 以上の場合だけ。実長でのみ出力を進め、次の参照元は確定済み範囲に限定。正常に返る時点で書き過ぎた部分も全て確定済み。短い末尾、辞書またぎ、初期値、重複は従来どおり汎用処理へ。`LHLegacyDecoderTests` にフラグ群・折返し・小分け・切断・末尾の検査を追加。`LHLegacyDecoderTests|LArc|LHAStaticHuffmanDecoderTests` は ASan / Release とも 35 件中成功 34、外部 `KAITOKIT_LHA_CORPUS` のない 1 件はスキップ。

```sh
target=$root/arc; mkdir -p "$target"; src=../KaitoKit/Sources/KaitoKit
sed 's/LArcDecoder/OriginalArcDecoder/g' "$root/KaitoKit/Sources/KaitoKit/Codecs/LHA/LArcDecoder.swift" > "$target/Before.swift"
cp "$root/KaitoKit/Sources/KaitoKit/Codecs/LHA/LArcLZSBitCursor.swift" "$target/"
cp Tools/performance/LArcProbe.swift "$target/main.swift"
swiftc -O -whole-module-optimization -swift-version 6 "$src"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget}.swift "$src"/Codecs/{Decompressor,LZWindowCopy,OkumuraLZSSSeeds,LHA/LHAPackedInputStorage,LHA/LHAStaticBitCursor,LHA/LArcDecoder}.swift "$target"/{Before,main,LArcLZSBitCursor}.swift Tools/performance/ReadBenchmark.swift -o "$target/final"
"$target/final" "$root"/lha/{random,repeat,mixed,words,source}.bin
fixtures=(); for file in "$root"/larc/*.lzh; do fixtures+=(--fixture "$file"); done
python3 Tools/performance/compare.py "$root/baseline" "$root/candidate" "${fixtures[@]}" --runs 5 --rounds 3 --output "$root/arc-archive.tsv"
```

## LH1 展開：適応 Huffman 木（2026-12-15）

`Tools/performance/make_lh1.py` は KaitoAccelLab の `make_larc_corpus.py`（上記と同じ版）のトークン生成、ビット出力、CRC を再利用するテスト専用実装。窓 4096、一致長 3〜60。重みの挿入・同値区間終端は Python の `bisect_right`、復号側のヒントや親の省略は使わない。level 0 書庫 7 個を作り `lha pq`（Lhasa 0.6.0）でも原文と全バイト一致を確認した。`LH1Probe.swift` と共通の `ReadBenchmark.swift` は `read` 部分だけを交互に実行、初回除外後 8 回の中央値。以下は主に 1 MiB、出力 128 KiB、ms。短い入力は初期化を含む書庫全体の値も参照。

1. **不採用**：`top` は復号の下降中に親を先に更新して上りをなくす試作。`mix-128` で一致長エラー。診断用に `base/local/peek/top` の順に実行して `top` で失敗を特定。別の親の等頻度ノードと交換した場合、更新先は元の親ではなく**移動先の親**。初回 TSV は 0 byte、同じ前提の `fast`（再構築の二分探索）、`index`（頻度表）、`lazy`（ヒント）は計時せず、各要素を正しい下からの更新で再評価した。
2. [上り更新](huf-valid.tsv)：`local` は LHA の 8 byte sentinel 付きカーソル、位置は 14 bit 先読みして接頭長 + 6 だけ確定、状態をローカル化し辞書の反映を `read` 終端まで遅延。`peek` は木を 32 bit ずつ先読み。`linear` はさらに再構築で安定二分挿入＋memmove、昇格を分離。そこから `full` は頻度 1〜256 の右端を移動元と先の双方で維持、`sparse` は初期化・再構築で表を埋め、交換時だけヒントを更新し、使用時は検証する。`direct` は到達したスロットを保持し合成葉の親の書換を削減。`jump` は full + direct。乱数 base/local/peek/linear/full/sparse/direct/jump = 39.283/27.811/28.037/28.774/28.176/20.214/25.690/25.795。全更新よりヒントが有効。
3. [親とヒント](huf-second.tsv)：`lean` = direct + sparse、`half` は兄弟の偶数側の親だけを保持、`one` は 1 bit 単位で読み葉到達時に一度だけ入力超過を検査。`hash` は事前走査せず頻度 & 255、`wide`/`short` はヒント上限 1024/64。乱数 base/sparse/lean/half/one/hash/wide/short = 39.045/20.035/18.556/17.684/18.414/18.278/18.549/25.699。**不採用**：`hit` はヒントの重みが合えば残りの走査不要と仮定。乱数・混合の照合で停止（133）。再構築後など古い位置が同じ重みでも右端とは限らない。除外し再計測。
4. [合成葉](huf-third.tsv)：`once` = half + one、`both` は合成葉も含めて子ごとに親を 1 回書き、実ノードは昇格後に偶数側を引く。`compact` は最後のスロットを保持せず葉の親を引く。`wrap`/`quick` は once/both の算術を wrapping 化、`mask`/`blend` は頻度 & 255 のヒント。乱数 base/once/both/compact/wrap/quick/mask/blend = 39.052/18.166/16.742/18.472/17.737/17.114/17.648/16.984。再構築が入った時だけ合成葉からスロットを引き直す。
5. [再構築と先読み](huf-fourth.tsv)：`plain` = blend + 従来の安定挿入、`scan` = both + ゼロ初期化のみ、`tiny` は 3 個以上の同値群だけヒント、`steps` はヒントなしで 8 個ずつ探索、`early` は 32 bit 先読み＋1 bit fallback、`light` は lean の親をペア化、`weak` は scan + 従来の安定挿入。乱数 both/plain/scan/tiny/steps/early/light/weak = 16.773/17.028/17.245/19.384/25.156/16.392/17.618/17.463。early は反復 0.136 → 0.164、単語 2.416 → 2.563。差の小さな再構築専用コードと初期走査は省く。
6. [短い一致](huf-fifth.tsv)：weak から `two` は 2 辺ずつ復号、`broad` は 16 byte 固定幅転送、`double` は両方。`smooth` は頻度 & 255 ヒントと厳密な大小判定、`block` はさらに固定幅、`smoothfast` は二分挿入、`initial` は both + 従来の挿入。単語 base/weak/two/broad/double/smooth/block/smoothfast/initial = 7.341/2.358/2.592/2.096/2.118/2.387/2.110/2.416/2.375。
7. [幅の再比較](huf-sixth.tsv)：weak に対する broad/span/big は 16/32/64 byte、pre/ahead は initial + 32/16。単語 2.394 → 2.064/2.154/2.279/2.147/2.074。反復は 0.133 → 0.141、混合はほぼ横ばい。LH1 は broad を選んだ。

### 静的 LH の再試験

この 2 表の base は**前節の静的 LH 改良済み**。`lh-read-bulk` 初回ビルドは旧クラス名の指定違いを直してから実測。

- [残量計算と転送](lh-read-bulk.tsv)：`bound` は宣言残量と出力領域の小さい方をループ上限に、`simple` は加えて生成済み総数をループ外で一度だけ更新。byte/push/span は simple + 8/16/32 byte、burst は bound + 16。LH7 単語 base/bound/simple/byte/push/span/burst = 1.075/1.098/1.009/1.093/1.047/0.933/1.014。
- [64 byte まで](lh-read-more.tsv)：wide/double は bound + 32/64、flat は simple + 64。LH7 単語 base/span/burst/wide/double/flat = 1.084/0.923/1.039/1.070/1.028/1.000、ソース 1.321/1.089/1.244/1.187/1.182/1.170。乱数は 2.691 → 2.811 と後退するが、通常は stored になる入力。実書庫でも比較するため span を残した。

固定幅転送は `copyLZMatchFillingBuffer` に集約。実長 ≤ 幅 ≤ 距離 ≤ 今回の出力位置、かつ出力上限まで幅以上が必要。転送元は確定済みの今回出力、進めるのは実長だけ。**成功時に必ず上限まで書く**ループ専用。途中で短く正常復帰する実装には流用しない。重複・辞書またぎ・短い末尾は汎用経路。

### LH1 と静的 LH の最終比較

- [LH1](huf-final.tsv) 旧版 → 共通化後、乱数 40.08 → 17.38、混合 10.04 → 4.14、単語 7.55 → 2.08、ソース 11.21 → 5.26、反復 0.513 → 0.134。[全変更前からの静的 LH](lh-read-last.tsv) LH7 は順に 4.727 → 2.944、1.625 → 1.026、2.089 → 1.115、2.175 → 1.183、0.073 → 0.040。静的 LH の再現は上記の `LHAReadProbe.swift` と同じ。
- [書庫全体](huf-archive.tsv)：**追加分**（`arc-reader` → `huf-reader`）、15 標本ずつ。LH1 は乱数 42.52 → 18.03、混合 10.70 → 4.45、単語 8.74 → 2.52、ソース 12.22 → 5.57、反復 0.691 → 0.261。ただし 128 byte は 0.055 → 0.052。静的 LH5/6/7 ソース tar は 9.54 → 8.93 / 9.02 → 8.21 / 8.99 → 8.29。混合 4 MiB は 5.22 → 5.07 / 4.80 → 4.78 / 4.79 → 4.75 と僅差。書込 byte 列は前回版と同一。
- テスト：ASan `LHLegacyDecoderTests|LHAStaticHuffmanDecoderTests|LArc` 37 件中成功 36、skip 1。Release `LHA|LArc|LHLegacy|ARJ|LZWindow|Deflate64` は 179 件中成功 157、skip 22、Compat 1 件成功。静的 LH は転送幅前後の長さ・距離・分割と宣言サイズ直後の番兵を検証。LH1 は切断と長過ぎる一致を検査。別途 LCG（seed `0x12345678`、乗数 1664525、加数 1013904223、更新後の上位 8 bit）262144 byte を LH1 圧縮データとみなし、復号サイズ 524288 の level 0 書庫を作成。最初 CRC 0 で復号結果の CRC16 を求め、36358 に修正、`lha pq` の SHA-256 をテストに固定。宣言サイズを 1048576 にして 13・4097・131072 byte 分割でも同じ先頭 524288 byte になることを確認。

```sh
PYTHONPATH=../KaitoAccelLab/Scripts python3 -B Tools/performance/make_lh1.py "$root/lh1" "$root"/lha/{mix-128,mix-4096,repeat,mixed,random,source,words}.bin
set -o pipefail
for file in "$root"/lh1/*.lzh; do name=${file:t}; lha pq "$file" | cmp - "$root/lha/${name%-lh1.lzh}.bin" || exit 1; done
target=$root/huf; mkdir -p "$target"; src=../KaitoKit/Sources/KaitoKit
sed 's/LZHUFDecoder/OriginalLZHUFDecoder/g' "$root/KaitoKit/Sources/KaitoKit/Codecs/LHA/LZHUFDecoder.swift" > "$target/Before.swift"
cp Tools/performance/LH1Probe.swift "$target/main.swift"
swiftc -O -whole-module-optimization -swift-version 6 "$src"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget,BitReader}.swift "$src"/Codecs/{Decompressor,LZWindowCopy,OkumuraLZSSSeeds,LHA/LHAPackedInputStorage,LHA/LHAStaticBitCursor,LHA/LZHUFDecoder}.swift "$target"/{Before,main}.swift Tools/performance/ReadBenchmark.swift -o "$target/final"
"$target/final" "$root"/lha/{mix-128,mix-4096,random,repeat,mixed,words,source}.bin
fixtures=(); for file in "$root"/lh1/*.lzh; do fixtures+=(--fixture "$file"); done
python3 Tools/performance/compare.py "$root/baseline" "$root/candidate" "${fixtures[@]}" --case lha-lh5 --case lha-lh6 --case lha-lh7 --corpus mixed --corpus words --input "$root/kaito-sources.tar" --require-identical --runs 5 --rounds 3 --output "$root/huf-archive.tsv"
```

## ZIP 旧方式の展開（Shrink / Reduce / Implode、2026-12-15）

対象は KaitoKit `ZipLegacyDecompressors.swift` の method 1〜6。書き出し機能は増やしていない。既存の独立した fixture 生成器に `make_zip_legacy.py` から入力を渡し、source / words / random / mixed の先頭 98,305 byte と mix-4096 のそれぞれで Shrink、Reduce factor 1 / 4 と空の follower 表、Implode flags 0 / 6 を生成。全 30 書庫の平文を deark、さらに Shrink と Implode は unzip と 7zz でも照合。外部実装のソースは参照しない。`ZipLegacyProbe.swift` はこの単一メンバー、extra field なしの書庫専用。`ReadBenchmark.swift` で各候補の順を回し、初回を除く 8 回、原文全体・長さ・終了状態を毎回検査。以下は 128 KiB 出力時の中央値（ms）。4 KiB 出力、packed サイズと生の ns も同名の `zleg-*.tsv` に残した。`init1` / `init2` は decoder 初期化と結果領域のゼロクリアから計時。他の単体測定は `read` のみ（Reduce の表は初回 read、Implode の木は init）。異なる回の絶対値ではなく同一 run 内を比較する。

| 記録 | 試した変更と判定 |
|---|---|
| `control` | 同じコードを別名でビルドして計測の揺れを確認。乱数の Implode 3 木 10.667 / 10.668、Shrink 7.335 / 7.057。 |
| `first` | `word` は 64 KiB 入力内の 32 bit LE 一括補充＋peek / consume 分離。`stream` は Reduce と Implode でトークンを一つずつ確定し LZ 履歴を read 末に反映。`quick` はさらに Reduce の follower を平坦化して最大 9 bit 先読み、Implode は 9 bit 表＋長符号を旧辞書。`burst` は 16 byte、`wide` は表 12 bit と 32 byte の先行転送。乱数 Implode 3 木は base / word / stream / quick / burst / wide で 10.916 / 9.791 / 8.709 / 0.477 / 0.472 / 0.464。Shrink は入力変更だけでは 7.030 → 6.827。 |
| `second` | Shrink `table`：prefix / suffix / 子有無を一体化、部分クリア時だけ親をマークし葉を解放。空きは最小番号から順に走査。literal は直接、KwKwK は末尾 1 byte を予約して逆積み。`counter` の常時子数更新＋葉リストは不採用。`pair` は 2 byte 専用、`local` は reader もループ全体に inout、`localtwo` は両方。乱数 table / counter / pair / local / localtwo = 0.861 / 1.023 / 0.805 / 0.386 / 0.419。 |
| `third` | `loop` は辞書と進行状態を値型に、`scoped` はポインタと reader のスコープをまとめた。`long` は有効長を記録して逆向き直接出力、`longpair` はさらに 2 byte 特化、`small` は 8 byte 以下を個別コピー、`marked` は prefix 上位 bit で親をマーク。source は local 0.544 に対し順に 0.558 / 0.574 / 0.478 / 0.478 / 0.569 / 0.556。生成時に型の切り出し範囲が誤っていたため修正後に計時。 |
| `fourth` | `direct` は local＋有効長。`word4` / `word8` は literal を分けたまま、短い文字列を 4 / 8 byte まで辞書内に格納。4 byte は長さ上位 bit で親マーク。`pack4` / `pack8` は literal も一緒に転送。単語列 local / direct / word4 / word8 / pack4 / pack8 は 0.321 / 0.277 / 0.289 / 0.165 / 0.312 / 0.167。乱数で pack8 は 0.470、word8 は 0.424。word8 を採用。 |
| `fifth` | Reduce `meta` は 256 組の count / bits を読み取り専用のローカル表として渡した。`mask` は添字マスクも保存、`expanded` は各文脈の 5 bit 全パターンに展開、`unified` は空集合と生 literal を同じ 9 bit 先読みに、`smalltable` は meta の上限確認済みシフトだけ wrapping に。混合 factor 1 は wide 0.660 → 0.214 / 0.210 / 0.254 / 0.244 / 0.213。幅は 1〜5、空集合は 8 bit、N=1 でも index は 1 bit。 |
| `sixth` | Implode `full` は実際の最長 bit 数だけの単段表（最大 128 KiB/木）。`tier` / `tier12` は 10 / 12 bit から長符号のある prefix だけ第 2 表を確保。`fused` / `fused12` は 9 bit で flag と literal / 距離下位をまとめたが、乱数 2 木では 0.214 → 0.256、0.213 → 0.260。単段表は初期化コストも確認。 |
| `init1` | `merged` は word8、smalltable の作成時もローカル表・reader inout（sets）、tier、32 byte 転送。`merged12` は mask 版 sets と tier12。`blend` は pack8、mask、17 bit で flag と符号を先読み。`short` は local、sets、tier、16 byte 転送。`plain` は direct、smalltable、full。4 KiB 混合の Reduce1 は wide / merged / blend = 0.058 / 0.016 / 0.030。source 3 木では full 0.154 に対し merged 0.139。 |
| `init2` | `clean` は merged の進行状態と follower を値型に、`split` はさらに Shrink の逆積みと登録を分離。`clean12` は merged12 の同様の整理、`clean16` は split の 16 byte 転送。source 2 木 merged / clean / split / clean12 / clean16 = 0.127 / 0.106 / 0.103 / 0.131 / 0.130。split を採用して登録の分岐と表参照を整理。 |

| `final`：98,305 byte | 混合 旧 → 新 | 乱数 旧 → 新 | source 旧 → 新 |
|---|---:|---:|---:|
| Shrink | 1.805 → 0.181 | 7.202 → 0.422 | 2.156 → 0.233 |
| Reduce 空集合 | 1.232 → 0.125 | 1.392 → 0.221 | 1.154 → 0.142 |
| Reduce 1 | 1.859 → 0.145 | 2.723 → 0.389 | 1.875 → 0.207 |
| Reduce 4 | 1.851 → 0.155 | 2.743 → 0.406 | 1.730 → 0.148 |
| Implode 2 木 | 1.255 → 0.080 | 1.590 → 0.232 | 1.786 → 0.107 |
| Implode 3 木 | 2.461 → 0.115 | 10.294 → 0.474 | 2.269 → 0.112 |

引継ぎの注意点：Shrink の部分クリアでは解放済みの直前 code への参照を捨てない。親の文字列が確定しているときだけ最大 8 byte を保持し、未確定・長い・出力残量不足は prefix を辿る。解放したスロットはキャッシュも消す。Implode は長さ降順・同じ長さでは symbol 降順で 16 bit 空間の code を割り当て、反転して短い符号を後から配置する。同じ長さの割当間隔は常に `1 << (16 - length)` なので overflow 検査を通った同長の key は重ならない。最長 16 bit、二次表 offset は最大でも `1024 + 256 * 64 < 32768`、上位 1 bit をタグに使える。圧縮範囲末尾は不足分をゼロで先読みしても実消費 bit が足りなければ必ず truncated。出力先行転送の条件は LH1 と同じ。

再現方法（zsh、前節と同じ入力、`$root/KaitoKit` は基準版、`../KaitoKit` は変更版）：

```sh
target=$root/zleg; mkdir -p "$target"; src=../KaitoKit/Sources/KaitoKit
PYTHONPATH=../KaitoKit/Tests/Fixtures/zip-legacy python3 -B Tools/performance/make_zip_legacy.py "$root/zip-legacy" "$root"/lha/{source,words,random,mixed,mix-4096}.bin --verify
sed -E 's/(Shrink|Reduce|Implode)Decompressor/Original\1Decompressor/g' "$root/KaitoKit/Sources/KaitoKit/Codecs/ZipLegacy/ZipLegacyDecompressors.swift" > "$target/Before.swift"
cp Tools/performance/ZipLegacyProbe.swift "$target/main.swift"
swiftc -O -swift-version 6 -whole-module-optimization "$src"/Core/{Checked,KaitoError,DataByteSource,ByteSource,ReadLimits,ParallelDecodeMemoryBudget}.swift "$src"/Codecs/{Decompressor,LZWindowCopy,ZipLegacy/ZipLegacyDecompressors}.swift "$target"/{Before,main}.swift Tools/performance/ReadBenchmark.swift -o "$target/final"
"$target/final" "$root/lha" "$root"/zip-legacy/*.zip
fixtures=(); for file in "$root"/zip-legacy/*.zip ../KaitoKit/Tests/Fixtures/zip-legacy/*.b64; do fixtures+=(--fixture "$file"); done
python3 Tools/performance/compare.py "$root/baseline" "$root/candidate" "${fixtures[@]}" --runs 5 --rounds 3 --output "$root/zleg-archive.tsv"
```

[書庫単位](zleg-archive.tsv)：直前の `huf-reader` と `zip-legacy-reader`、各 3 round × 5 回。生成 30＋既存 11 の 41 書庫で全ての復元内容が一致。open + stream の中央値は 41 件全て短縮。混合で Shrink 2.053→0.276 ms、Reduce 1 / 4 は 1.930→0.315 / 1.971→0.310 ms、Implode 2 / 3 木は 1.317→0.186 / 2.597→0.203 ms。乱数 3 木 11.008→0.616 ms。4 KiB では open の比重が高く、1.45〜2.65 倍に留まる。

`ZipLegacyMethodTests` に境界 5 件を追加。小さい出力片と途中終了、前後のガード、辞書の再割当、16 bit 符号、先行ゼロ、空の follower と末尾切断を検査。`swift test --sanitize=address --filter 'ZipLegacy|LHLegacyDecoderTests|LHAStaticHuffmanDecoderTests'` はテスト共通化の前後とも 46 件、`swift test -c release --filter 'ZipLegacy|ZipReader|ZipCrypto|ZipArchive'` は 23 件成功。検査した作業用コピーの実装とテストは KaitoKit の反映先と `cmp` 一致。

## RAR 1.3 / 1.5 / 2.0 / 2.6 展開（2026-12-15）

RAR は読み取りのみ。対象は `RAR15Decoder`（unpack version 13 / 15）と `RAR20Decoder`（20 / 26）、共有の `MSBFirstBitReader`。RAR 2.9、5、PPMd には外挿しない。比較元は基準の KaitoKit、採用候補は ZIP 旧方式の次。`rar-legacy.sh` では旧実装だけ改名し、同じ最適化バイナリで順番を交互にする。初期化・最初の表構築・出力領域確保は計時外、`read` で最後まで展開し毎回 UNRAR の結果と全 byte 比較。1 回捨てて各 8 回、4 KiB と 128 KiB 出力。以下の値は特記なき限り 128 KiB での中央値 ms。TSV は各段の旧版と試作のペアであり、段をまたぐ差は周波数・コード配置も影響する。

### 再現入力

- [`make_rar_legacy.py`](../../../Tools/performance/make_rar_legacy.py) が書庫と比較用 `.bin` を作る。RAR 2.50 実書庫は Kit の audio / biglz / autorej（展開 32768 / 163840 / 2300 B）。RAR 1.5 は Kit の合成用 Encoder を用い、最初に 8 literal、その後 16384 組の長さ 2〜5・距離 1〜256 の短い一致＋6 literal（合計 155656 B）。混合・疑似乱数・ソースの 3 種で 64 KiB 窓を周回する。
- RAR 2.0 合成は自前で正準符号を割当て、1 MiB の literal、長さと距離を変える一致（最大距離 458753、展開 2003388 B、1 MiB 辞書を周回）、1〜4 ch の 128 KiB 音声。音声は各チャンネルの直近 5 byte から特徴量を再計算して逆変換する。最初の生成で大距離の式を延長しすぎ、UNRAR が CRC 不一致で終了 3。slot 34 から `1 + ((slot - 32) << 16)`、追加最大 16 bit とし再生成、12 件成功。以降の合成例も元入力と `unrar p -inul -p-` が一致する場合のみ使用。
- `long` からは 1〜6 bit 各 1、14 bit 220、15 bit 72 の木と、4 ch の 1023 B → LZ 距離 1・長さ 3 → mono 3073 B の切替例を追加。`real` からは配布しない RAR 1.54 実書庫から、非 solid・ヘッダと版を確認した単一 member 4 件を切り出して追加（`audio_win_names_unpack15` の 0、`doc_154_best` の 3 / 9 / 11）。元の複数 member 書庫でも別途照合する。当初の `rar[12]?` 一括列挙は RAR 1.3 が別ヘッダで `struct.error`。版 13 は書庫単位と Kit テストで扱う。実データと展開内容は台帳に含めない。

### 試行順と判断

1. [control](rleg-control.tsv)：同じ処理を改名して対照測定。biglz 1.60 → 1.59、mono 10.35 → 10.22。[word](rleg-word.tsv)：MSB の残りが 4 B 以上なら非整列 32 bit big endian を左詰め。要求最大 32 bit 未満のときだけ補うため最大 63 bit。圧縮範囲を `readByteRange` で一括取得し、元の部分読み込みで宛先先頭を上書きする問題も解消。RAR15 のみ小幅改善、biglz 1.67。
2. [window](rleg-window.tsv)：RAR20 は出力と既存辞書を分け、今回の出力を優先参照。`pendingDistance - count <= historySize` を確認し、16 B 転送と末尾の履歴一括反映。`read` 成功時は必ず宣言量と実バッファの小さい方まで埋める。biglz 0.525、literal 7.254、match 3.995。音声 9.69〜 はまだ遅い。
3. [inout](rleg-inout.tsv)：音声状態をコピーして配列に戻す操作を `inout` にし、配列の COW を削除。mono 4.074。[vec](rleg-vec.tsv)：32 bit の符号マスクで 16 レーンの絶対値を一括加算、係数も配列から固定幅、32 周期のカウンタ縮小、チャンネルの剰余を比較へ。2.392。[run](rleg-run.tsv)：表切替か `read` 終端までチャンネル配列を一度だけ借用し、位置と直前差分をローカル化。1.554。
4. [vec16](rleg-vec16.tsv)：差分と累積だけ 16 bit 化。mono 1.543、2 ch 1.529 で単独では利点なし。試作置換で一度空ファイルになり、作業コピーの保存版から復元して測定。[dot](rleg-dot.tsv)：特徴量と係数も `SIMD8<Int16>` にして積の `wrappedSum()`、16 レーンの前半に誤差−特徴量、後半に誤差＋特徴量。1.433 / 1.420。予測値の絶対値上限は `2040 + 17*(128 + 255*3 + 128) = 19397`、32 回の累積は `(1024 + 255)*32 = 40928` 以下で UInt16 に収まる。5 番を無補正の基準とし、各特徴の − / ＋ 順に厳密な `<` で比較、同点順と係数の下限 −17・上限 16 を保持。
5. [ring15](rleg-ring15.tsv)：RAR15 も `read` 単位の履歴反映と 16 B 転送。最初の 1 周より前の無効距離は一致開始時に判定し、次回に跨いでも一致全体をゼロで埋める。混合 / 乱数 / ソース 1.845 / 1.480 / 1.856。[inline](rleg-inline.tsv)：MSB の先読み・補充・消費を強制 inline。16 bit の先読みではゼロ埋め、実消費後の overrun で切断検出。独自 bit カウンタ廃止。1.593 / 1.241 / 1.679。
6. [table](rleg-table.tsv)：閾値を昇順走査して 7 種の 12 bit 表を遅延生成（UInt16 に symbol と長さ、最大 56 KiB）。同じ閾値が複数ある箇所でも元の `<=` に従う。1.282 / 1.140 / 1.255。[prefix](rleg-prefix.tsv)：既知の先読みを Huffman と長い LZ 符号で再利用。1.152 / 1.079 / 1.150。RAR20 は一次表 10 bit にない場合だけ非 inline 関数で 15 bit を一度先読みし、11〜15 bit を順に判定。無効なら従来どおり 15 bit 消費後に切断と不正を区別。[long](rleg-long.tsv)：同じ試作を 14 例で再測定、深い木 6.89 → 1.427、切替 0.337 → 0.054。
7. [bits](rleg-bits.tsv)：RAR20 のループへ MSB リーダを `inout` で渡し、表再構築も同じ参照。biglz 0.482 → 0.316、literal 6.955 → 4.326、match 3.366 → 2.056、深い木 1.427 → 0.839。[short](rleg-short.tsv)：RAR15 の短い一致は状態 4 通り × 8 bit の最初に一致する規則を UInt8 表にする。混合 / 乱数 / ソース 1.060 / 0.973 / 1.107。[in15](rleg-in15.tsv)：RAR15 にも `inout` 引回し、1.058 / 1.027 / 1.051 で煩雑さに見合わず戻す。
8. [byte](rleg-byte.tsv)：short から MSB を 1 byte 補充に戻す対照。音声はやや良いが biglz 0.432、literal 6.077、match 2.990 となり不採用。[tail](rleg-tail.tsv)：32 bit 補充を残して末尾だけ非 inline、補充が常に byte 単位なのでアラインメントを `availableBits & 7` から算出。混合 / 乱数 / ソース 1.015 / 0.894 / 1.008、mono 1.420、2 ch 0.940。[real](rleg-real.tsv)：18 件で再測定。実 RAR15 の 4 member は 1.73〜1.80 倍。
9. [mono](rleg-mono.tsv)：RAR20 の直近 4 距離を `SIMD4<Int>` にして mono だけ表と状態をループ外に移し、RAR15 の `huffDecode` を強制 inline。mono 1.452 → 1.182 だが 2〜4 ch は 0.92〜0.94 → 1.08〜1.10、RAR15 も一貫せず。専用処理と強制 inline は戻す。[distance](rleg-distance.tsv)：両方の距離だけを固定幅化。混合 1.314 と振れ、最後 3 回は 0.90〜0.97。[fixed](rleg-fixed.tsv)：同条件の再測定。混合 0.941、実 RAR15 は 2.09〜2.62 倍、biglz 0.297、match 1.996、mono 1.434、2〜4 ch 0.91〜0.94。距離の固定幅化を採用。

[書庫単位](rleg-archive.tsv)：`zip-legacy-reader` → `rar-legacy-reader`、3 周 × 5 回、26 件全ての復元内容が一致、open + stream の中央値は 22 件短縮。実 RAR15 音声 0.789 → 0.519、文書書庫 4.641 → 2.608。RAR20 audio 0.741 → 0.214、biglz 1.684 → 0.346、solid 0.385 → 0.079、深い木 7.451 → 0.836、切替 0.427 → 0.121。RAR13 / 15 の展開 16〜24 B の 4 件は 0.059〜0.061 → 0.062〜0.068 で悪化。初回の静的表生成はウォームアップに含まれ、冷起動の短縮は示さない。

```zsh
# $root/lha は LH 節の各 1 MiB 入力。$root/KaitoKit は基準、../KaitoKit は反映後。
optional=(); if [[ -d ../KaitoKit/inbox/rar15 ]]; then optional=(--real15 ../KaitoKit/inbox/rar15); fi
python3 -B Tools/performance/make_rar_legacy.py ../KaitoKit "$root/lha" "$root/rleg4" "${optional[@]}"
zsh Tools/performance/rar-legacy.sh "$root/KaitoKit" ../KaitoKit "$root/rleg4" > "$root/rleg-fixed.tsv"
fixtures=(); for file in "$root"/rleg4/*.rar ../KaitoKit/Tests/Fixtures/{rar13,rar15}/{normal,solid}.rar.b64 ../KaitoKit/Tests/Fixtures/rar20/solid.rar.b64 ../KaitoKit/inbox/rar15/*.rar(N); do fixtures+=(--fixture "$file"); done
python3 -B Tools/performance/compare.py "$root/baseline" "$root/candidate" "${fixtures[@]}" --runs 5 --rounds 3 --output "$root/rleg-archive.tsv"
```

[微小書庫の再測定と実 RAR 1.3](rleg-small.tsv)：5 周 × 15 回で RAR13 normal 60.9 → 59.1 µs、solid 59.8 → 61.5 µs、RAR15 normal 56.6 → 56.5 µs、solid 55.5 → 55.0 µs。4 件一律の悪化は再現せず、16〜24 B の高速化は主張しない。外部 7 件のうち BIG80K 419.4 → 291.5 µs、SOLID 416.8 → 280.3 µs、WITHDIR は 57.8 → 59.2 µs。11 件すべて復元一致。外部書庫自体は配布しない。

Release `swift test -c release --filter 'RAR|CoreInfrastructureTests'` は 401 件、うち 17 skip、失敗 0。ASan `--sanitize=address --filter 'RAR15|RAR13|RAR20|CoreInfrastructureTests'` は初回 54 件中 5 skip、`KAITOKIT_RAR13_FIXTURES` と `KAITOKIT_RAR15_FIXTURES` 指定で再実行し 54 件全て成功。反映後の KaitoKit の Sources と追加・変更した試験・合成書庫は試験版とバイト単位で一致。MSB と LSB に同形の初期化があり、反映時の差分照合で位置の取り違えを検出、前後 15 行を含むパッチで直して再照合した。

```zsh
fixtures=(); for file in ../KaitoKit/Tests/Fixtures/{rar13,rar15}/{normal,solid}.rar.b64 ../KaitoKit/inbox/rar13/{README,BIG80K,REPEATB,SOLID,WITHDIR,COMMENT,MULTIFIL}.RAR(N); do fixtures+=(--fixture "$file"); done
python3 -B Tools/performance/compare.py "$root/baseline" "$root/candidate" "${fixtures[@]}" --runs 15 --rounds 5 --output "$root/rleg-small.tsv"
```

## LZMA 再調査：片の並列と辞書探索の並列（2026-12-15）

既定の片境界と出力を維持したまま、単一の片しかないときに残る直列時間を減らす。前節までの採用版 `rar-legacy-reader` を起点にした。

- `lzm-speed-4.tsv`：4 MiB mixed、通常と既存の `prefersSpeed` を比較（2 回 × 2 周）。XZ は 646.39→318.46 ms、ZIP XZ 656.44→321.76、7z LZMA2 653.08→319.69、明示 XZ level 6 は 691.18→331.37。展開も既定 XZ 20.12→10.63。ただし XZ 682,752→686,684 B、明示 682,092→688,920 B。サイズ未知の tar と、辞書が分割の下限となる lzip には効かない。既定へ昇格しない。level 未指定の XZ / LZMA2 は Apple Compression の出力を保ち、自前エンジンに差し替えない。
- `lzm-workers.tsv` / `lzm-levels.tsv`：Swift の LZMA2 にも既存の raw 二者方式を試験注入。`lzma-threads.sh` は対象だけを arm64 WMO で構築する（最初は sandbox で clang cache に書けず、許可後に実行）。`LZMAThreadProbe.swift` は別の逐次実行を正解とし、初期化と終了を含め、各方式 1 回ずつ捨てた後に交互順で 3 回。毎回 payload の全バイトを照合、TSV の SHA-256 は書庫ではなく payload。LZMA2 の level 6、4 MiB mixed で 693.49→436.40 ms、ソース tar 651.27→412.90。1 MiB repeat は逆に 0.54→2.33。HC4 は旧 raw level 3 でも mixed で 25→87、source で 35→137、words で 53→201 ms。parser が skip する位置の chain を worker が全探索していた。
- `lzm-tail.tsv` / `lzm-tail-small.tsv`：raw の finish と LZMA2 の最終 drain だけ、末尾 272 位置も一括先行。乱数 1 MiB level 6 二者で raw 51.03→46.62、LZMA2 49.17→46.36 ms。32 KiB の raw は 2.54→3.30 と振れ、追試 5 回では 1.87。途中で入力が伸び得るときは 273 B 未満を先行させない。LZMA2 は終了・入力エラー時にも join する。
- `lzm-heads.tsv`：HC4 だけ hash 更新（worker）と son 更新・候補の確定（parser）を分離。4 B の head を連続領域に置き、skip は wrap と正規化で分けてリンクだけ一括コピー。2 / 3 B の head は別領域。1 MiB の raw level 3 二者で mixed 86.69→20.93、source 136.75→26.69、words 200.77→41.75、repeat 20.18→2.88 ms。ただし random は 47.87→55.88、level 0 も 47.64→61.01。読取側がほぼ全位置を必要とする場合の分担を要調整。

```zsh
python3 -B Tools/performance/compare.py "$root/rar-legacy-reader" --case xz --case 7z-lzma2 --case zip-xz --case tar-xz --case xz-level6 --case tar-xz-level6 --case lzip --case tar-lzip --include-speed --runs 2 --rounds 2 --output "$root/lzm-speed-4.tsv"
zsh Tools/performance/lzma-threads.sh "$root/GyoshukuKit" "$root/candidate"
"$root/candidate" 3 6 "$root"/lha/{mix-32768,mixed,source,random,repeat,words}.bin "$root/profile-mixed.bin" "$root/kaito-sources.tar"
"$root/candidate" 3 0,3,4,6,9e "$root"/lha/{mixed,random,source,words,repeat}.bin
"$root/candidate" 5 3,6 "$root"/lha/{mix-32768,mixed,repeat,random}.bin
"$root/candidate" 3 0,3,6 "$root"/lha/{mixed,random,source,words,repeat}.bin
```

### HC4・BT4 の分担と片内 worker の割当

- `lzm-adaptive.tsv` / `lzm-adaptive-small.tsv`：最初の探索の末尾最大 4096 B を重なる 4 B 語で標本化。4096 要素の表（開始前の offset 領域）で標本長の 1/64 以上の再出現があれば HC4 を分業し、少なければ worker が候補全体を求める。辞書選択・打切り・出力には影響しない。一度決めた分担は途中で変えない。LZMA2 二者の対逐次比は 128 B で 0.23〜0.29 倍、4 KiB で 0.42〜0.57 倍、32 KiB で level 0/3/6 が 0.92/0.96/1.41 倍。新しく並列を使う経路は 128 KiB 未満を除外した。HC4 の候補は長さ 2〜273 の単調増加で最大 272 個。各位置 2 個分を削り、短い head 2 個を追加しても従来の最大予約内。
- `lzm-flags.tsv`：逐次 HC4 の連続した同一 byte では直前から 4 B が等しく 3 種の head がすべて直前ならリンクを連番にし、末尾で head だけ更新する。BT4 の並列側は run 長の各位置で offset の上位 bit を立て、必要時のみ距離 1・長さ niceLen の 1 候補を作って延長。普通の候補では最大 4096 × 274 なので flag と衝突しない。`lzm-levels`→`lzm-flags` の 1 MiB raw level 3、二者は mixed 86.69→22.20、source 136.75→27.14、words 200.77→42.13、random 47.87→44.06、repeat 20.18→2.77 ms。repeat の逐次は 0.33 ms でさらに速い。
- `lzm-paired*.tsv`：自前 XZ・7z LZMA2・lzip の片内に上記の worker を使う。軽量枠や早出しのある窓では使わず、未着手の片も含めて空きがあれば claim と同じ lock 内で 1 枠を追加予約。補助中は他の片もその枠を使用不可。元の I/O 窓は変えず、置換する encoder の作業領域が補助分以上のときだけ許可。16 点の 8 B がすべて中央 byte の繰返しなら除外。Apple 既定出力・外部から与えた encoder・stored のままの片は変更しない。
- `lzm-paired.tsv`：mixed 4 MiB、旧 `rar-legacy-reader`→試作 `lzm-paired` は XZ level 6 が 688.14→432.75、tar.xz 690.35→434.89、ZIP XZ 695.63→438.72、7z LZMA2 695.85→435.91、lzip 700.34→437.29、tar.lz 680.74→431.30 ms。`-noise`：1 MiB random 1.12〜1.28 倍、repeat 0.98〜1.07 倍。`-hc`：level 3 mixed 1 MiB は XZ 1.16、7z 1.23、lzip 1.15、単独 LZMA 3.79 倍。全て packed SHA-256 一致。
- **不採用：到着済みの片だけで空き判定**。`lzm-paired-speed.tsv`：4 MiB / 2 threads / 速度優先の XZ・ZIP XZ・7z LZMA2 が 334→397 ms に悪化。先頭 2 MiB が二枠を取り、残り 2 MiB を待たせるため。lzip は 1 member で 701→440 ms。既知の全体サイズと実際の片幅から必要な数を先読みし、全片に二枠ずつ配れない時は従来の片間並列を優先する。
- 実装時の失敗：Swift が非 escaping 引数の `??` による選択を拒否したため、分岐ごとに呼び出す形に修正。試作の `LZMA2ChunkPipeline` はデフォルト付きの関数引数を二つ連続で並べたため、末尾クロージャが補助側へ誤結合し、既存のエラー・待機・破棄テスト 4 件が失敗。補助側は設定値で渡す形へ変更。HC4 で外から head を渡して record しない分岐も、正規化を links に限定（実際のまとめ skip は別経路）。

```zsh
"$root/lzm-adaptive" 3 0,3,6 "$root"/lha/{mixed,random,source,words,repeat}.bin
"$root/lzm-adaptive" 5 0,3,6 "$root"/lha/{mix-128,mix-4096,mix-32768}.bin
"$root/lzm-flags" 5 0,3,6 "$root"/lha/{mixed,random,source,words,repeat}.bin
paired=(python3 -B Tools/performance/compare.py "$root/rar-legacy-reader" "$root/lzm-paired" --runs 2 --rounds 2 --require-identical)
cases=(--case xz-level6 --case tar-xz-level6 --case zip-xz-level6 --case 7z-lzma2-level6 --case lzip --case tar-lzip)
"${paired[@]}" "${cases[@]}" --output "$root/lzm-paired.tsv"
"${paired[@]}" "${cases[@]}" --size 1048576 --corpus random --corpus repeat --output "$root/lzm-paired-noise.tsv"
"${paired[@]}" --threads 2 --case xz-level6-speed --case zip-xz-level6-speed --case 7z-lzma2-level6-speed --case lzip-speed --output "$root/lzm-paired-speed.tsv"
"${paired[@]}" --size 1048576 --corpus mixed --corpus random --corpus repeat --case xz-level3 --case 7z-lzma2-level3 --case lzip-level3 --case lzma-level3 --output "$root/lzm-paired-hc.tsv"
```

### 圧縮片の数と入力件数による再評価

`lzm-budget` は known-size で `ceil(size / pieceSize) <= floor(t / 2)` を追加。7z の共有窓は項目ごとの速度優先幅で判定。HC4 の非記録時も、与えられた head で進める時はリンクだけ正規化する。`LZMA2ChunkPipeline` のテストで trailing closure が追加した省略可能な補助 encoder 引数に結びつき、通常 encoder の差替えが効かなかった件は、補助側を構成値（closure ではない）に変更。

- `lzm-budget-speed.tsv`：2 threads 速度優先の 3 方式が 326〜331 ms に復帰（旧比 1.00〜1.01 倍）、lzip は 689→432 ms。`lzm-budget.tsv`：通常、既定並列の単一 4 MiB は 6 方式で 1.58〜1.61 倍。
- `lzm-budget-batch.tsv`：2 threads、8 × 512 KiB の一括追加。ZIP XZ は 288→290 ms ほぼ同じだが、共有窓の 7z LZMA2 が 287→352 ms、tar.xz も 416→448 ms に悪化。`lzm-budget-batch2.tsv` でも同方向。`-batch4` で 7z は 149→191 ms、一方 `-batch16`（自動、16 cores）では 79→56 ms。`-batch2x2`（2 × 2 MiB、2 threads）でも tar.xz 331→394、7z 331→400 ms。**片数だけの判定では未到着の別項目に対応できない**。

```zsh
for variant in budget batch; do
  for batch in batch2 batch4 batch16 batch2x2; do
    args=(--size 524288 --files 8)
    case $batch in
      batch2|batch4) args+=(--threads "${batch#batch}");;
      batch2x2) args=(--size 2097152 --files 2 --threads 2);;
    esac
    python3 -B Tools/performance/compare.py "$root/rar-legacy-reader" "$root/lzm-$variant" "${args[@]}" \
      --case tar-xz-level6 --case 7z-lzma2-level6 --case tar-lzip --runs 2 --rounds 2 --require-identical \
      --output "$root/replay-$variant-$batch.tsv"
  done
done
```

`lzm-batch`：一括追加の動的スコープ内だけ、投入時点で `additions.count <= t / 2` も必要とする。スレッドを共有する 7z などで後から届く項目を見込む。見積りにディレクトリも含むため過大になり得るが、この場合は従来の項目間並列へ戻るだけ。補助なしの通常経路・圧縮片境界・圧縮設定は不変。`lzm-batch{2,4,16,2x2}.tsv` の 12 ケースで packed SHA-256 と復元内容が一致。7z は 2 threads 289→288、4 threads 149→148、16 cores 82→57、2 × 2 MiB 333→334 ms。tar.xz / tar.lz は旧比 0.99〜1.03 倍。逐次 `add` で未来の投入内容は予測できず、未知サイズの tar、別々の呼出しが連続する場合はなお見積りと実際の片数がずれ得る。

### LZMA / LZMA2 共通復号器：依存の長い bit tree と direct bits（12/15）

`LZMAReadProbe.swift` は raw `.lzma` の 13 byte ヘッダを除き、同じソース・メモリ上に置いた旧新版を同一バイナリで交互に読む。旧版の型名とモジュール内の共有関数だけを改名。1 MiB × 5 種、初期化費用は含めず、各回原本との全バイト比較・長さ・終了を確認。`lzr-*.tsv` は 4 KiB と 128 KiB の read 幅別に warmup 除外後の全時間を記録。圧縮側の Release テストと並行したため小差は判定保留。再計測手順（各変種は毎回 `reference` の `Codecs/LZMA/LZMADecoder.swift` から独立に変更）：

```zsh
for sample in $root/lha/{mixed,random,source,words,repeat}.bin; do
  xz -6 --format=lzma -c -- "$sample" > "$sample.lzma"
done
variant=lzr-control
zsh Tools/performance/lzma-read.sh $root/reference/KaitoKit $root/KaitoKit $root/$variant
$root/$variant $root/lha/{mixed,random,source,words,repeat}.bin.lzma > $root/$variant.tsv
```

128 KiB、旧÷試作。倍率が大きい方が速い。**この段階では全て未採用**。

| 変種 | mixed | random | source | words | repeat | 変更箇所 |
|---|---:|---:|---:|---:|---:|---|
| control | 0.997 | 1.001 | 0.992 | 1.002 | 0.999 | A/A |
| norm | 0.884 | 0.828 | 0.951 | 0.810 | 0.696 | `normalize()` の入力バイトを常時先読み、range / code / pointer を条件選択 |
| mask | 0.963 | 1.003 | 0.990 | 0.992 | 0.999 | matched literal の不一致時の内側ループを廃止。8 回固定、予測外れ以降は mask=0 |
| prefetch | 1.029 | 0.987 | 1.003 | 0.998 | 1.071 | matched の最初の 7 段で左右を先読み、index>255 なら予測継続、外れたら通常木の子へ |
| group | 0.991 | 0.991 | 0.987 | 0.991 | 0.974 | 距離の direct bits。初回正規化まで `min(count,8-clz(range))` bit、以降は正規化直後の下位 8 bit がゼロの区間を最大 8 bit ずつ除算。商は全 1 で飽和 |
| pair | 0.941 | 0.917 | 0.979 | 0.956 | 0.997 | 通常 / 逆順 / plain の左右の確率を `UInt32.loadUnaligned` 1 回にまとめ、bit × 16 シフトで片方を取得 |
| predict | 1.043 | 0.981 | 1.020 | 0.998 | 1.000 | matched の先読みとマスクを併用。`predicted = matchByte & mask`、`mask &= ~((bit << 8) ^ predicted)`。最終段は先読みしない |

`otool -tv` で旧版を確認。plain は子二つの `ldrh`、算術は `mul` / `csel`、正規化に `cbnz`。ロード数を減らしてもシフトが次段の `mul` の依存鎖に入る。ゼロ埋めの 64 byte sentinel は実入力の長さに含めない。過去に退行した plain 木の完全手展開は繰り返さず、先読みの効果は別データで再検証する。

`lzr-{control,predict,prefetch}-more.tsv`（128 KiB、profile-mixed.bin / kaito-sources.tar の順）で A/A は 0.997 / 0.998、predict は 1.047 / 1.014、prefetch は 1.031 / 0.996。さらに `lzr-index.tsv` では、予測の有無を追加の mask で伝えず、現在の確率 index の bit 8 / 9 を利用。bit 8 のみなら左に進んだとき、bit 9 のみなら右に進んだときだけ次の予測 offset（256 または 512）を子に付ける。両方 0 なら不一致済みで、以降は plain。先読みは 7 段で止めるので子の symbol は最大 255、確率 index は最大 767。最終段には子の読み出しがない。1 MiB × 5 は前表順に **1.057 / 1.004 / 1.022 / 1.009 / 0.995**、追加の 2 入力は **1.053 / 1.014**。

```zsh
for sample in $root/{profile-mixed.bin,kaito-sources.tar}; do
  xz -6 --format=lzma -c -- "$sample" > "$sample.lzma"
  xz -6 --format=xz -c -- "$sample" > "$sample.xz"
  7zz a -t7z -m0=LZMA2 -mx=5 -mmt=1 -bso0 -bsp0 "$sample.7z" "$sample"
  7zz a -tzip -mm=LZMA -mx=5 -mmt=1 -bso0 -bsp0 "$sample.zip" "$sample"
done
for variant in lzr-control lzr-predict lzr-prefetch; do
  $root/$variant $root/{profile-mixed.bin,kaito-sources.tar}.lzma > $root/$variant-more.tsv
done
zsh Tools/performance/lzma-read.sh $root/reference/KaitoKit $root/KaitoKit $root/lzr-index
$root/lzr-index $root/lha/{mixed,random,source,words,repeat}.bin.lzma $root/{profile-mixed.bin,kaito-sources.tar}.lzma > $root/lzr-index.tsv
```

回帰 `LZMADecoderTests.testMatchedLiteralsWithSingleBitDifferencesAtEveryDepth`：最初の試作では `tag * 17 + seed` を使う列では反復による一致を十分に分離できず不採用。共通の接頭部を反復してから 0 / 255 に対し各 bit だけ違う場合と一致する場合を混ぜた外部 encoder の固定ベクトルで比較する。

```sh
python3 -c 'import sys; sys.stdout.buffer.write(b"".join(("match#%d#%d!"%(tag,seed)).encode()*3+bytes([seed^mask]) for tag in range(8) for seed in (0,255) for mask in (0,1<<tag)))' | xz --format=raw --lzma1=dict=4KiB,lc=3,lp=0,pb=2 -c | xxd -p -c 32
```

- GyoshukuKit `swift test -c release`（`lzm-batch` 時点）967 件中 55 skip、失敗 0、925 秒。`swift test --sanitize=address --filter 'LZMAAssistedFinderTests|LZMA2ChunkPipelineTests|LZMAMultithreadedFinderTests'` 14 件成功、1244 秒。長時間標準出力が flush されず他の SwiftPM が同じ `.build` を待ったため、LZFSE は独立コピー `next` で測定。
- KaitoKit `swift test --sanitize=address --filter 'LZMA|Lzip|XZNative|ParallelXZ'` 131 件成功、232 秒。初回全件 Release は検証用コピーに `Scripts/fixtures` と文書類がなく、CAB / StuffIt X の生成器・文書整合のテストで 21 failures（失敗の報告数）。ソースを変更せず、`Scripts`, `Documentation`, `CHANGELOG.md`, `README.md`, `LICENSE`, `NOTICE` を元の checkout から補い `-c release --skip-build` で再検査。
- 再検査は 2,255 件中 67 skip、失敗 0（297.403 秒）。KaitoKitCompat も 35 件失敗 0（0.83 秒）。
- `lzr-index-probe` を `lzm-batch` と別生成済みファイルで比較（[lzr-real.tsv](lzr-real.tsv)）。mixed の .lzma / XZ / 7z LZMA2 / ZIP LZMA は 21.20→20.37 / 21.22→20.13 / 18.91→18.16 / 18.82→18.04 ms。`kaito-sources.tar` では順に 1.003 / 1.036 / 1.008 / 1.023 倍でほぼ横ばいの例もある。単独圧縮の tar は自動判別で通常ファイル計 4,465,451 byte を読む。展開結果一致。

```zsh
fixtures=()
for file in $root/{profile-mixed.bin,kaito-sources.tar}.{lzma,xz,7z,zip}; do fixtures+=(--fixture "$file"); done
python3 -B Tools/performance/compare.py $root/lzm-batch $root/lzr-index-probe "${fixtures[@]}" --runs 6 --rounds 2 --require-identical --output $root/lzr-real.tsv
```

## LZFSE：速さ優先の単独・tar（2026-12-15）

### 方式と選別

1. `/usr/bin/compression_tool -encode -a lzfse` に標準入力から `$root/lha/{mixed,random,source,words,repeat}.bin` 各 1 MiB と、mixed の先頭 0 / 1 / 100 / 2,048 / 4,096 / 65,535 / 131,072 byte（0 は片なし）を別々に与えた。各 `block.endswith(b"bvx$")` を確認後、`b"".join(block[:-4] for block in blocks) + b"bvx$"` を `-decode -a lzfse` に渡し、7 条件とも元データ連結と一致。終端を残したままの stream 連結は使用しない。
2. [lzfse-blocks.tsv](lzfse-blocks.tsv)：`LZFSEProbe.swift` は従来の逐次 stream（256 KiB 入力と空の finish）、片ごとの stream、`compression_encode_buffer`（入力長 + 65,536）を比較。後二者は `concurrentPerform` + Mutex で順序を保持。予熱 1 回、8 回の順序を循環し、毎回 `compression_decode_buffer` で出力余裕 1 byte を取って長さと内容を検査。全片常駐の上限探索で実 writer の見積りではない。初回は sandbox の Swift module cache 拒否、権限を得た再試行で `import Compression` の可視性が曖昧だったため `private import` に修正。
3. mixed は逐次 18.91 ms → 128 / 256 / 512 / 1,024 / 2,048 KiB片の buffer で 1.92 / 2.45 / 2.47 / 4.82 / 9.36 ms、ソース tar は 30.16 → 2.80 / 3.45 / 3.69 / 7.04 / 13.79 ms（圧縮後 +5.7 / 3.1 / 1.6 / 0.8 / 0.5%）。1 MiB random は128 KiB片で stream 0.77 / buffer 0.59 ms。小・中規模の速さを優先して buffer 128 / 256 KiB を実装比較。
4. `ParallelLZFSECompressor` は単独・tar 共用、`prefersSpeed` のときだけ選択。`OrderedChunkPipeline` の空き枠を待ってから組立てるため、未出力入力は `resolvedCompressionThreads × 128 KiB` 以下。1 枠も同じ境界で inline 処理。tar の `finishAdditions` は端数も drain して進捗を更新し、最後の padding は次の片にする。出力容量を入力長 + 8 + 4 に絞り、戻り値 0 は `bvx-` + UInt32 LE 長 + 原文。成功時は末尾4 byte だけを検査して除き、最後に `bvx$` を一度だけ付ける。空入力は長さ0の stored を明示（buffer 復号の 0 は失敗と区別できない）。Apple Archive の pbze は別経路で変更なし。

### 実 writer の結果と注意点

- [lzfse-256.tsv](lzfse-256.tsv) の初回 256 KiB案は 6.33〜8.35 倍。初版実行体は空入力特例の追加前で、この比較は全て非空。空入力を直して `next/GyoshukuKit` で Debug `--filter LZFSE` 10 件成功（2.41 秒）。
- [lzfse-128.tsv](lzfse-128.tsv) は従来 → 256 → 128 KiB の同時比較。4 MiB mixed 単独は 19.97 → 2.86 → 2.50 ms（約 8 倍、1,019,711 → 1,026,942 byte）、tar は 19.96 → 2.77 → 2.52 ms。単独 random 17.19 → 2.79 → 2.84 ms（stored でサイズも約 1% 減、展開 4.294 → 0.585 ms）。words 26.01 → 3.64 → 3.26 ms（+1.5%）、repeat 20.15 → 2.77 → 2.27 ms（2,633 → 6,980 byte、**圧縮後比 +165%**、原文比の差は 0.11 ポイント未満）。ソース tar を単独圧縮 31.22 → 4.13 → 3.55 ms（+5.7%）。辞書が片を跨がないためサイズ優先には不適。
- [1 MiB](lzfse-1048576.tsv) は 128 KiB で 4.26〜5.88 倍、mixed 5.12 → 1.58 → 1.19 ms。[16 MiB](lzfse-16777216.tsv) は 7.98〜12.39 倍、mixed 79.34 → 8.32 → 8.13 ms。random は 256 KiB が有利（7.50 対 8.26 ms）。128 KiB を固定採用し、CPU やスレッド数で圧縮 byte を変えない。
- [lzfse-slice.tsv](lzfse-slice.tsv)：片の境界が一致し親が IOChunk 以下なら Data slice を直接渡し、stored 時は出力 Data の長さをリセットして再利用。対 128 KiB 比 0.98〜1.05 倍、mixed 1.05、words 1.00 / 0.98、ソース 0.99 / 1.00。親の保持が増える割に一貫した効果がなく撤回。
- [1 thread](lzfse-t1.tsv) は従来比 0.99〜1.07 倍、[4 threads](lzfse-t4.tsv) は 3.38〜3.64 倍。全 10 条件で 1 / 4 / 自動の packed SHA-256 が一致。[既定モード](lzfse-default.tsv) も変更前と全 10 条件で byte 一致。最終 128 KiB の `swift test --sanitize=address --filter 'LZFSE|WriterOptionsTests|PendingInput|SingleStreamCompressorTests'` は 24 件中 1 skip、失敗 0（29.6 秒）。境界±1、分割書込み、空・混在、Apple CLI と KaitoKit、進捗・失敗後の破棄を検査。

```zsh
sh Tools/performance/lzfse-blocks.sh $root/GyoshukuKit $root/lzfse-blocks
$root/lzfse-blocks $root/{profile-mixed.bin,kaito-sources.tar} $root/lha/{mixed,random,source,words,repeat}.bin > $root/lzfse-blocks.tsv
compare=(python3 -B Tools/performance/compare.py)
data=(--corpus mixed --corpus random --corpus words --corpus repeat)
args=(--case lzfse-speed --case tar-lzfse-speed "${data[@]}")
probes=($root/lzm-batch $root/lzfse-256 $root/lzfse-128)
"${compare[@]}" $root/lzm-batch $root/lzfse-256 "${args[@]}" --input $root/kaito-sources.tar --runs 6 --rounds 2 --output $root/lzfse-256.tsv
"${compare[@]}" "${probes[@]}" "${args[@]}" --input $root/kaito-sources.tar --runs 6 --rounds 2 --output $root/lzfse-128.tsv
for size in 1048576 16777216; do
  "${compare[@]}" "${probes[@]}" "${args[@]}" --size $size --runs 4 --rounds 2 --output $root/lzfse-$size.tsv
done
"${compare[@]}" $root/lzfse-128 $root/lzfse-slice "${args[@]}" --input $root/kaito-sources.tar --runs 10 --rounds 2 --require-identical --output $root/lzfse-slice.tsv
"${compare[@]}" $root/lzr-index-probe $root/lzfse-128 --case lzfse --case tar-lzfse "${data[@]}" --input $root/kaito-sources.tar --runs 3 --rounds 2 --require-identical --output $root/lzfse-default.tsv
for threads in 1 4; do
  "${compare[@]}" $root/lzm-batch $root/lzfse-128 "${args[@]}" --input $root/kaito-sources.tar --runs 5 --rounds 2 --threads $threads --output $root/lzfse-t$threads.tsv
done
```

## Apple Brotli / LZFSE：単独ストリームの buffer 幅（12/15）

`Tools/performance/AppleStreamProbe.swift`。全入力常駐、出力は Data に連結。Apple Compression の stream API で入出力とも 256 KiB（基準）、64 KiB、1 MiB。別に全体 buffer API（width=0、復号長を事前に与える理想条件）を比較。復号ベンチの圧縮入力は各 codec の256 KiB版に固定。1回の予熱と順番を回した12回、全回で展開結果を比較、圧縮では出力自体の一致も記録。最初の `swiftc` は sandbox の ModuleCache 制限で停止、許可後に再実行。`apple-stream.tsv` は別ビルド末尾と重複したため、判定は `apple-idle.tsv`。

```sh
swiftc -O -swift-version 6 Tools/performance/AppleStreamProbe.swift -o "$root/apple-stream"
"$root/apple-stream" "$root/profile-mixed.bin" "$root/kaito-sources.tar" "$root"/lha/{mixed,random,source,words,repeat}.bin > "$root/apple-idle.tsv"
```

- Brotli 4 MiB mixed の圧縮7.776 msに対し順に 1.00 / 1.00 / 1.02倍、展開4.297 msに対し 1.02 / 1.03 / 1.06倍。ソース tar は圧縮17.697 ms（0.99 / 0.99 / 1.00倍）、展開6.761 ms（0.99 / 1.01 / 1.04倍）。1 MiB random の展開は0.056 msで1.12 / 0.55 / 1.64倍。stream 幅の変更に一貫した勝ちなし。独立した Brotli stream の単純連結は現行の単一 stream 契約を満たさないので試作せず。
- LZFSE mixed 圧縮18.603 ms（1.00 / 1.00 / 1.03倍）、展開1.500 ms（1.01 / 1.08 / 1.28倍）。ソース tar は29.489 ms（1.00 / 1.00 / 1.03倍）、2.465 ms（0.95 / 1.03 / 1.18倍）。圧縮は API や幅だけで byte が変わる例あり。展開の全体 buffer は速くても通常の単独形式では復号長が不明で、末尾余剰・打切りの検査、入力上限と取消し粒度も stream と同じにならない。いずれも既定経路には不採用。

## Deflate / Zstandard / LZ4：速さ優先の独立片（12/15）

### 幅のスイープ

基準 `lzfse-128` は LZFSE 採用後・本節変更前。測定限定で `TEST_PIECE_KIB` を読み、`DeflateBlock.size` を min(1024, 幅) KiB、`LZ4FrameEncoder.blockSize` を min(4096, 幅) KiB（BD は0x70のまま）、`ZstdWriterConfiguration.chunkSize` を幅 KiB に置換し `build-probe.sh` で `piece` をリンク。`piece-256` 等は `TEST_PIECE_KIB=256 exec "$(dirname "$0")/piece" "$@"` 等を行うシェルラッパ。実装には環境変数を一切残さない。4 MiB と指定サイズは自動スレッド・単一ファイル、圧縮後全 byte 復元あり。

```zsh
compare=(python3 -B Tools/performance/compare.py)
data=(--corpus mixed --corpus random --corpus repeat --corpus words)
"${compare[@]}" $root/lzfse-128 $root/piece-{128,256,512,1024,2048} --case zstd-speed --case zip-zstd-speed --case lz4-speed --case gzip-speed --case zip-deflate-speed --case 7z-deflate-speed "${data[@]}" --input $root/kaito-sources.tar --runs 4 --rounds 2 --output $root/piece-4m.tsv
for size in 1048576 16777216; do
  "${compare[@]}" $root/lzfse-128 $root/piece-{128,256,512,1024} --case zstd-speed --case lz4-speed --case gzip-speed "${data[@]}" --size $size --runs 3 --rounds 2 --output $root/piece-$size.tsv
done
cases=(); for level in 1 5 6 9 12 13 19; do cases+=(--case zstd-level$level-speed); done
"${compare[@]}" $root/lzfse-128 $root/piece-{256,512,1024} "${cases[@]}" --size 2097152 --corpus mixed --corpus words --runs 2 --rounds 2 --output $root/piece-levels.tsv
```

4 MiB mixed 圧縮の時間比（基準/候補、倍）。Deflate の 2048 列は 1024 に制限した対照。

|対象|基準 ms|128 KiB|256 KiB|512 KiB|1024 KiB|2048 KiB|
|---|---:|---:|---:|---:|---:|---:|
|.zst L3|8.98|4.87|4.86|3.32|2.87|1.74|
|ZIP Zstd|8.95|4.73|4.88|3.66|2.78|1.73|
|.lz4|2.96|2.16|2.41|2.27|1.90|1.51|
|.gz|8.73|2.44|2.16|1.79|1.01|1.01|
|ZIP Deflate|8.55|2.54|2.03|1.83|1.01|1.01|
|7z Deflate|8.44|2.40|2.27|1.76|0.98|0.98|

- Deflate は128 KiB。従来同様に32 KiBの履歴を引き継ぐ。1 MiB gzip 2.91〜6.45倍、16 MiB 1.10〜1.19倍（大きいと256 KiBとほぼ同等）。4 MiB mixed の圧縮後+0.1%、repeat +13.4%。ZIP Storedと拡張子による自動 Stored の上限は1 MiBのまま、ZipCrypto Deflate は逐次のまま。7zは予約数・chunk生成・folderの並列割当、tar.gzは組立・編集計画の幅を揃える。
- Zstd は単独・tar・ZIP で L1〜5 を256 KiB、L6〜19 を512 KiBとした。4 MiB L3 mixed は128 / 256 KiBで圧縮後 +10.6 / +6.5%、repeat は+283 / +137%なので128を見送った。2 MiB L6 / L9 mixed は256 / 512 / 1024 KiB でおよそ +12 / +7 / +4%。L19 mixed は10.78 / 5.05 / 2.40倍、words は9.78 / 4.62 / 2.20倍だが+12.7 / +7.1 / +3.1%。高レベルでは速度と圧縮率を折衷。ZIP64見積もりとメモリ予算・暗号化・項目窓でも同じ幅を使う。既定・メモリ不足時のZIP単一frameは維持。
- LZ4 は長さ既知の単独のみ、8 MiB以下256 KiB、32 MiB以下1 MiB、それ以外は4 MiB。16 MiB repeat で128 / 256 KiBは0.80 / 0.94倍に低下、1 MiBなら1.01倍。4 MiB mixed 256 KiBは+0.2%、ソース tar +0.9%。実装はBDも0x50 / 0x60 / 0x70に対応。総長不明の tar.lz4 は4 MiBを維持する。KaitoKit がブロック数を `maxMetadataRecordCount` で制限するため、常時256 KiBでは標準65,536ブロック到達が256 GiBから16 GiBまで早まる。既存の制限を緩和しない。
- 既定では変更しない。倍率の高い反復入力でのサイズ増を「わずか」と保証しないようアプリ設定・ヘルプと日英ガイドを変更。`plutil -lint` は xcstrings のJSONを認識しなかったため `json.loads` で旧533キーとの比較（2キー差し替え、他は同一）と `xcrun xcstringstool compile --output-directory ...` で26言語の生成を確認。

### 採用幅の実測と Deflate 終端の回帰

`pieces` は計測用の環境変数を除去し採用幅にした Release。下記は次段の展開末尾修正前。全行で原文照合。`lzfse-128` と比べた圧縮 / 展開速度倍率、括弧は圧縮後byteの変化。自動並列、4 MiB mixed。

|方式|単独|ZIP|7z|tar|
|---|---|---|---|---|
|Deflate|2.47 / 0.97|2.29 / 0.99|2.52 / 0.94|2.42 / 0.99（各 +0.1%）|
|Zstandard L3|5.21 / 2.78|5.18 / 2.74|—|5.36 / 2.30（各 +6.5%）|
|LZ4|2.35 / 2.23（+0.2%）|—|—|1.00 / 1.00（+0%）|

[自動](pieces-auto.tsv) ではソースtarの単独gzip・Zstd・LZ4圧縮は2.35 / 5.09 / 3.29倍。repeat では1.76 / 4.19 / 1.07倍だが圧縮後は+13.4 / +136.6 / +12.0%。[既定](pieces-default.tsv) 45組で圧縮後のSHA-256一致。[4 thread](pieces-t4.tsv) のmixedでDeflate圧縮は等速、Zstd 3.09〜3.23倍、単独LZ4 2.32倍。[1 thread](pieces-t1.tsv) は圧縮0.96〜1.04倍、mixedのZstd展開は0.75〜0.76倍に低下。並列数によって出力を変えないため、単一スレッドを指定するときは既定を推奨。Zstdは `parallelUnits` がレコード数上限でnil→逐次展開に戻る。標準65,536 frameのときL3は16 GiB相当（tarの端数があればより早い）で並列化されなくなる点にも注意。

```zsh
cases=(); defaults=()
for method in gzip zip-deflate 7z-deflate tar-gzip zstd zip-zstd tar-zstd lz4 tar-lz4; do cases+=(--case $method-speed); defaults+=(--case $method); done
data=(--corpus mixed --corpus random --corpus repeat --corpus words --input $root/kaito-sources.tar)
compare=(python3 -B Tools/performance/compare.py $root/lzfse-128 $root/pieces)
"${compare[@]}" "${cases[@]}" "${data[@]}" --runs 5 --rounds 2 --output $root/pieces-auto.tsv
"${compare[@]}" "${defaults[@]}" "${data[@]}" --runs 2 --rounds 2 --require-identical --output $root/pieces-default.tsv
for threads in 1 4; do "${compare[@]}" "${cases[@]}" --threads $threads --corpus mixed --input $root/kaito-sources.tar --runs 4 --rounds 2 --output $root/pieces-t$threads.tsv; done
```

- GyoshukuKit Release `--filter 'SpeedPriority|Deflate|Gzip|LZ4|Zstd|CompressedTar'` 当初135件中skip 14、失敗1。`testZipDiskBatchAndEncryptionUseTheSamePieces` にDeflateを追加するとZipCryptoの読み戻しがパスワードエラー。テストが生成した書庫を7zzで検証後に、KaitoKitで個別に読み、`0x5A` を17 MiB + 17 byte反復した項目だけに絞った。
- 暗号化を外し C の `deflateInit2(...,6,Z_DEFLATED,-15,8,Z_DEFAULT_STRATEGY)` と `inflateInit2(...,-15)`、`inflate(...,Z_NO_FLUSH)` で確認。17,341 byteの入力を256 KiB出力68回で全消費しても、入力0で残り17 byteが出る。最小の回帰例は `8b 8a c2 02 00` → 20 byte出力後、入力0からさらに1 byte出て `Z_STREAM_END`。KaitoKit `DeflateDecompressor` はこの呼出し前に `.truncated` を返していた。復号器が詰まったときだけ入力切れとし、終端必須のままにした。ダミーの入力は追加しない。新規テストは1、20、21 byte幅と各々末尾欠損を検証。
- 修正後同じGyoshukuKit Release 135件中skip 14、失敗0。KaitoKit Release `--filter 'StreamingDecompressorTests|MappedReadAheadTests|ZipCrypto|Zlib'` 31+1件合格。`--sanitize=address` はKaitoKit `StreamingDecompressorTests` 8件とGyoshukuKit `--filter 'SpeedPriorityTests.test(FastStreamsAcrossPieceBoundaries|LZ4SpeedBlockDescriptor|ZstdFrameThresholdAndLargeWindow|ZipDiskBatchAndEncryptionUseTheSamePieces)'` 4件合格。

## Zstandard：独立片の内側、最適パーサ（12/15）

`pieces` の probe で 4 MiB 混合を各7回、1スレッドで圧縮・展開し、`sample PID 2 1 -file ...` で圧縮を確認。スタックを末端別に集計した目安は次の通り。L19 通常は `matches` 1121、`optimal` 134、`swift_beginAccess` 15、速さ優先は 1135 / 322 / 27、`__bzero` は5。L12 速さ優先は `matches` 345、`insert` 98、`shortRowMatch` 43、`greedy` 31、特殊化した `StrideToIterator.next` 16。初期化の削減より、L13〜19 は二分木、L6〜12 は行内検索を優先した。

`Tools/performance/zstd-frame.sh` は同じ Kit の Swift ファイルを直接 `-O -whole-module-optimization` でビルドする（arm64 macOS 26）。`ZstdFrameProbe.swift` はフレーム単位の初期化・終了を含むが、公開 API、並列分割、書庫、展開は含まない。LHA 圧縮節と同じ 1 MiB ×5種。各入力・レベルの最初の1回を計測から除き、以降はその出力とバイト比較。別バイナリとは同一条件で圧縮後 SHA-256 を照合。各群を順→逆に走らせ、各3回の中央値2つの平均で比較。表は基準時間 / 変更後時間。途中版のバイナリは保存対象外で、`z-base` はこの節の変更前（基準コミットからも単体ビルド可能）、各試行の内容と生データを残す。

```zsh
sh Tools/performance/zstd-frame.sh "$root/GyoshukuKit" "$root/z-base"
sh Tools/performance/zstd-frame.sh ../GyoshukuKit "$root/z-final"
for probe in z-base z-final z-final z-base; do
  "$root/$probe" 3 13,19 "$root"/lha/{mixed,words,source,random,repeat}.bin
done
```

| [z-pack.tsv](z-pack.tsv) | 従来 L13 / 19 (ms) | z-base → z-compact | z-shared → z-compact |
|---|---:|---:|---:|
| mixed | 145.0 / 324.7 | 1.08 / 1.12 | 1.00 / 0.99 |
| words | 193.7 / 190.5 | 1.17 / 1.15 | 1.03 / 1.01 |
| source | 120.5 / 195.8 | 1.07 / 1.08 | 1.01 / 1.02 |
| random | 27.9 / 23.4 | 1.18 / 1.13 | 1.08 / 1.09 |
| repeat | 1.3 / 1.3 | 1.00 / 1.02 | 0.99 / 1.03 |

1. [z-tree.tsv](z-tree.tsv) `z-prefix`：`ZstdMatchFinder` の比較を8 byteの big-endian 語にし、XOR の上位0ビット数で一致長、同じ2語の大小で次の枝を決定。末尾だけ byte 比較。従来比 mixed 1.00 / 1.02、words 1.04 / 1.05、source 1.02 / 1.05。追加で両方の子を先に SIMD2<UInt32> で読む `z-kids` は mixed 0.84 / 0.80、words 0.96 / 0.97、source 0.98 / 0.98。必要な側だけ読む方法を残す。
2. [z-dual.tsv](z-dual.tsv) `z-pair`：4 byte のハッシュが異なる隣接2位置だけ木を1段ずつ交互に辿る。3 byte の短い辞書は必ず入力順、同じ木・残り4 byte以下は単独処理。`z-prefix` 比 mixed 1.05 / 1.11、words 1.12 / 1.10、source 1.03 / 1.02、random 1.07 / 1.09、repeat 0.99 / 0.98。`z-shared` で単独処理も同じ `TreeCursor` に統一。木のない戦略では2組目の候補領域を確保せず、リンク表のない経路で使われない鎖も除去。
3. 2位置目の循環スロットは1位置目から距離 window−1 の有効な候補。根の2つのリンクだけを表末尾の予備8 byteに書き、両方の探索後に戻す。他の生きたスロットは別ハッシュで共有しない（距離 window 以上の木は辿らない）。リベース量は窓幅の倍数。長一致で2位置目を飛ばすときは先読みした候補を破棄し、従来どおり次の位置から4刻みで新しい根を挿入するため、その木の子は切り離される。
4. `z-compact`：`ZstdParser` の経路は長さ0なら1 byte、その他は一致長だけ戻り、距離は遷移後の `reps.a`（通常・再利用・特殊オフセットとも同じ）を使う。`Node` は64→48 byte。リテラルと一致の価格表は単位256、1ブロック最大131072 byteの頻度＋擬似カウントの対数と最大16追加ビットなので `UInt16` に収まる。総費用は `Int` を維持。3表合計で約3.5 MiB/worker 削減。3つの計測ファイルで同じ条件同士を比較し、圧縮後のハッシュは一致。

### 行内の候補探索（L6…12）と全レベル再計測

各1 MiBで `3 13,19` を `5 6,7,8,9,10,11,12` に変更。各ファイルは記載順の後で逆順に実行、各5回の中央値2つを平均。35条件ごとに圧縮後のハッシュは全案で一致。

1. [z-rows.tsv](z-rows.tsv) `z-base` → `z-compact` → `z-mask`。長短2か所で32刻みの `stride` をやめ、行幅に応じて16/32/64 byte 固定長の SIMD 比較（128 は64×2）を共通化。一致なしなら候補処理を省く。基準比 mixed 1.00…1.08倍、random 1.16…1.21倍、source 1.00…1.04倍、words 0.99…1.03倍、repeat 0.96…0.98倍。
2. [z-rotate.tsv](z-rotate.tsv) `z-mask` → `z-u128`。行の前半・後半の走査を `UInt128` に統合。`(mask << (128 - cursor)) | ((mask << (128 - rowWidth)) >> cursor)` の上位 depth ビットを残し `leadingZeroBitCount` 順に消す。mixed 0.77…0.94、source 0.86…0.96、words 0.80…0.92、random 0.97…1.04。棄却。
3. [z-reverse.tsv](z-reverse.tsv) `z-mask` → `z-reverse`。比較結果を `0x8040201008040201` で逆順ビットに畳み、語も逆に結合。直前のスロットを最下位に回して深さを制限。`trailingZeroBitCount` と `bits &= bits &- 1` で新しい順に列挙。128 は64ずつ入れ替えてシフトし2組で処理。mixed +3…10%、source・words +4…9%、random +3…6%、repeat −6…0%（約1.5 ms）。採用。

[z-all.tsv](z-all.tsv) は `z-base` と `z-reverse` の全変更を比較。1 MiB×5種×全19レベルは各3回、順→逆。末尾6条件のみ1回ずつ。`profile-mixed.bin` は `compare.py` の mixed 4 MiB。窓幅8 MiBを超える単一フレームで候補表の折返しも確認。計101条件の SHA-256 が一致。

```zsh
for probe in z-base z-final z-final z-base; do
  "$root/$probe" 3 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19 "$root"/lha/{mixed,words,source,random,repeat}.bin
done
cat "$root/profile-mixed.bin" "$root/kaito-sources.tar" "$root/lha/words.bin" "$root/lha/mix-128.bin" > "$root/z-window.bin"
for probe in z-base z-final; do
  "$root/$probe" 1 7,9,11,12,13,19 "$root/z-window.bin"
done
```

| レベル | mixed | words | source | random | repeat |
|---|---:|---:|---:|---:|---:|
| 6…12 | 1.07…1.16 | 1.06…1.10 | 1.07…1.10 | 1.19…1.29 | 0.98…1.02 |
| 13…19 | 1.06…1.14 | 1.12…1.17 | 1.05…1.10 | 1.09…1.21 | 1.03…1.07 |

対象外の1…5は0.96…1.03倍。長いフレームは順に1.10、1.13、1.11、1.11、1.09、1.20倍（参考）。単体テストも追加。最初の探索比較は実際に検証した873組を恣意的な1000組と比べて失敗したので、折返し前とリベース後の両方を通ることを確認する形に修正。行の深さ試験も最初に入力128件から129件前を作ろうとして負数の `UInt8` 変換で停止。入力を129/191/192/255/256件にして深さちょうどと1件超過の2通りを比較する。

`swift test --package-path "$root/GyoshukuKit" -c release --filter 'Zstd|SpeedPriority'` は52件中9 skip、ASan (`--sanitize address --filter 'ZstdEncoderTests.test(Paired|LazyRow|OptimalTreeBlockTail|TwentyMiB|SmallAndRLE)'`) は7件中2 skip、いずれも失敗0。`GYOSHUKU_LARGE_ENCODER_TESTS=1` 付きの同じ Release バイナリで `ZstdEncoderTests` 全23件合格（26.60秒）。

## Deflate64 展開（ZIP method 9 / 7z、12/15）

過去の `KaitoKit/Documentation/verification/2026-11-03-decode-performance.md` の出力履歴試作では正しさに問題があった。今回は LHA 等と同じ `copyLZMatch`、`appendLZHistory` を使い、窓より長い一致の重なりと部分読み込みを別に検証。標準 Deflate のコードではない。

入力は LHA 圧縮節で用意したファイルから生成。最初に試した完全な乱数は 7zz が方式0で格納したため対象外。7-Zip 26.06 で圧縮・検査し、`Deflate64Probe.swift` が非暗号化・単一ファイル・先頭ローカルヘッダの方式9・サイズを確認して圧縮本体を切り出す。旧版と試作を同じバイナリに組み込み、`ReadBenchmark.swift` で `read` のみ計測（`DataByteSource`、生成を除外、各1回の予熱と交互8回の中央値）。毎回入力と復元結果を完全比較し、長さ・終了状態も確認。ZIP 解析や CRC、ディスクは含めない。

```zsh
mkdir -p "$root/deflate64"
cp "$root"/lha/{mixed,words,source,repeat,mix-4096}.bin "$root/deflate64/"
(cd "$root/deflate64" && python3 -B - <<'PY'
from pathlib import Path
random = Path('../lha/random.bin').read_bytes()
Path('literal.bin').write_bytes(bytes(value & 127 for value in random))
Path('stored.bin').write_bytes(random[:1<<19] + bytes(1<<19))
Path('wrap.bin').write_bytes(random[:65536]*16)
PY
for input in *.bin; do
  7zz a -tzip -mm=Deflate64 -mx=9 -mtc=off "${input:r}.zip" "$input" && 7zz t "${input:r}.zip" || exit 1
done)
zsh Tools/performance/deflate64.sh "$root/KaitoKit" ../KaitoKit "$root/d64-run"
"$root/d64-run" "$root"/deflate64/*.bin
```

各行とも基準コミットの時間 / 当該試作の時間。セルは呼出側の4 KiB / 128 KiB。`mix-4096` は4 KiB、他は各1 MiB。

| 試作 | literal | mix-4096 | mixed | repeat | source | stored | words | wrap |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| [loop](d64-loop.tsv) | 0.97 / 0.98 | 1.10 / 1.20 | 1.16 / 1.17 | 1.29 / 1.37 | 1.15 / 1.16 | 1.19 / 1.24 | 1.26 / 1.27 | 1.26 / 1.30 |
| [window](d64-window.tsv) | 1.02 / 1.01 | 1.17 / 1.16 | 1.29 / 1.29 | 1.40 / 1.67 | 1.23 / 1.38 | 1.27 / 1.47 | 1.41 / 1.72 | 1.36 / 1.55 |
| [word](d64-word.tsv) | 1.04 / 1.08 | 1.16 / 1.17 | 1.34 / 1.36 | 1.47 / 1.77 | 1.29 / 1.44 | 1.28 / 1.52 | 1.47 / 1.79 | 1.36 / 1.62 |
| [tables](d64-tables.tsv) | 1.07 / 1.07 | 1.18 / 1.21 | 1.41 / 1.43 | 1.58 / 1.87 | 1.35 / 1.55 | 1.33 / 1.59 | 1.57 / 2.00 | 1.49 / 1.86 |
| [shift](d64-shift.tsv) | 1.06 / 1.06 | 1.19 / 1.20 | 1.43 / 1.47 | 1.53 / 2.00 | 1.48 / 1.65 | 1.36 / 1.70 | 1.69 / 2.13 | 1.52 / 1.93 |
| [lit](d64-lit.tsv) | 1.10 / 1.06 | 1.12 / 1.19 | 1.43 / 1.43 | 1.49 / 1.91 | 1.44 / 1.63 | 1.28 / 1.65 | 1.71 / 2.13 | 1.48 / 1.81 |
| [full](d64-full.tsv) | 1.02 / 1.00 | 1.20 / 1.19 | 1.41 / 1.45 | 1.61 / 2.11 | 1.57 / 1.77 | 1.40 / 1.79 | 1.84 / 2.26 | 1.52 / 1.98 |
| [run](d64-run.tsv) | 1.11 / 1.12 | 1.23 / 1.21 | 1.45 / 1.46 | 1.63 / 1.91 | 1.55 / 1.76 | 1.43 / 1.81 | 1.78 / 2.24 | 1.50 / 1.94 |

1. `loop`：距離復号器をブロック単位で取り、リテラルの表を借りたまま一致も即座にコピー。ブロックを終えたら必ず戻るのでループのモード検査も削除。
2. `window`：格納・リテラル・一致のたびの履歴更新を廃止。読み出しの先頭での窓位置を固定し、その後の出力も履歴とする。終了・例外の両方で最後の最大65536 byteだけを反映。最大65538 byteの一致でも先に読む周期は距離以下。失敗した呼出しのバッファ全体を旧版と比較するため、余白に長めに書く SIMD コピーは使わない。
3. `word`：既に読んだ入力に8 byte 残る場合のみ非整列ロードし、下位48ビットだけを補充。符号長は最大15、残量14以下なので62ビット以内。終端は不足時だけ1 byte ずつ読み、破損と切断の優先順を保つ。
4. `tables`：距離表も外側で借りる。距離表なしは空配列を使い、長さ記号が来たら従来どおりエラー。
5. `shift`：符号長・引数の検査で0…32が保証される箇所でマスク付きシフトに統一。`lit` は追加で主表のリテラルを全記号の入口で先に判定。利得が小さく二重参照になるため棄却。
6. `full`：`shift` の上に、全長が呼出側容量と出力サイズ上限に収まる一致を直接コピーする処理を追加。主表から副表を参照する際にビット数を二度比較しない。副表の全スロットには主表より長い必要ビット数（無効記号なら最初に欠ける枝の深さ）があり、不足時は補充して主表から再試行する。
7. `run`：`full` にリテラル直後だけ連続リテラルを主表から得る処理を追加。主表幅未満の残量、出力上限、負の値・非リテラルで通常処理に戻る。リテラル中心の改善を確認し採用。

`swift test --package-path "$root/KaitoKit" --filter 'Deflate64|LZWindowCopy'` に `-c release` / `--sanitize address` を追加。各23件中速度測定1件 skip、失敗0（2.19 / 55.91秒）。独立した2版との比較には1バイト入力・破損・切断・失敗時のバッファ全体も含む。新規試験は65535 byteの非一様な格納ブロック、リテラル1 byte、距離65536・長さ65538の一致2回を、257 / 65535 / 65536 / 65537 / 131072 / 262144 byteで読む。`copyLZMatchThroughWindow` は比較用の旧実装とテストが引き続き参照する。

## RAR4 v29 / RAR5 の LZ 展開（2026-12-15）

- `r29-*.tsv` は RAR4 unpack version 29、`r5-*.tsv` は RAR5 compression version 0。RAR は読み取り専用。今回の入力はどちらも辞書 1 MiB、LZ 系で、v29 の PPMd-H は別節。`literal` と `alphabet7` は同じ元バイトで独立の証拠ではない。`period` は 1 MiB より 5 B 短い周期だが両版とも stored になり、生復号器の比較から外した。代わりに約 768 KiB の `period2` を追加。`source` は基準 KaitoKit の Sources の git archive。生成器の出力は元の 24 ファイルと `cmp` 一致を確認。
- `rar5.sh` と `rar29.sh` は対象の型・共通コピー関数を改名して旧版と新版を同じ `swiftc -O` WMO 実行ファイルに入れる。後者の最初のリンクでは PPMdStateScan / CBzip2 / SevenZipPPMdRangeDecoder が不足したので依存を追加。共有するフィルタと PPMd の差分は測定対象外。ヘッダ抽出はこの版・オプションの単一ファイル専用で汎用 parser ではない。`ReadBenchmark.swift` は初期化後の `read` だけを測り、4 KiB と 128 KiB、ウォームアップ 1 + 交互各 8 回の中央値。毎回、展開元とバイト、長さ、完了状態を照合。`rar5-8` は上限 8、実際はブロック数・メモリ・フィルタ・入力長などで直列にもなる。ここにはファイル I/O、コンテナ処理、CRC、初期化時間がない。

```zsh
# 基準と再測定で作った $root を使い、下記の4ディレクトリは存在しないこと
set -e
git -C ../KaitoKit archive 6b70d24 Sources > "$root/kaito-sources.tar"
python3 -B Tools/performance/make_rar_inputs.py "$root"
# rar = 7.23、RAR4 は別途 6.24 の実行ファイルを指定
rar4=${RAR4:?absolute path to rar 6.24}
for dir in rar5 rar-more short; do
  (cd "$root/$dir"
   for input in *.bin; do
     rar a -cfg- -idq -ep -m3 -md1m -mt1 -qo- ${input:r}.rar $input
     rar t -cfg- -idq ${input:r}.rar
     "$rar4" a -ma4 -cfg- -idq -ep -m3 -md1m -mt1 -tsc- -tsa- ../rar4/${input:r}.rar $input
     "$rar4" t -cfg- -idq ../rar4/${input:r}.rar
   done)
done
sources=($root/rar5/*.bin $root/rar-more/{alphabet*,mixed16,words16,period2,skew}.bin $root/short/*.bin)
zsh Tools/performance/rar29.sh "$root/KaitoKit" ../KaitoKit "$root/r29"
"$root/r29" "$root/rar4" "${sources[@]}" > "$root/r29.tsv"
zsh Tools/performance/rar5.sh "$root/KaitoKit" ../KaitoKit "$root/r5"
"$root/r5" "${sources[@]}" > "$root/r5.tsv"
```

### 試行記録

以下、倍率は旧時間 / 新時間、128 KiB。全試行を同じ入力集合で行ったわけではない。序盤は基本 5 種、後で長周期と文字種、さらに短周期を追加した。ラベルは TSV のファイル名の接尾辞。

1. `noop` で改名のみのノイズを計測（v29 約 0.99〜1.02、v5 約 0.94〜1.02）。v5 `move` は初回の折り返し前のワード余分書き以外で、連続かつ長さ≦距離なら `update`。words 0.87/0.84（直列/上限8）、mixed 0.94 で棄却。`ends` は 1 B を直書き、2〜16 B を先頭・末尾の 2/4/8 B を両方読んでから書き、長いものだけ `update`。words 0.99/1.09、source 1.01/1.08 で並列側に余地。`peek` の 32 bit 先読みとマスクシフトだけでは 0.96〜1.00 倍で撤回。
2. v5 `batch` は最初のリテラルの後、64 bit 先読みから 10 bit の主表だけで最大 5 記号を直列とトークン生成の両方で処理。literal 1.46/1.14、mixed 1.21/1.02。`chain` で 5 個ごとに続行し literal 1.70/1.21。`predict` は次の 5 個の符号長を直前と仮定して並行に表引き、各記録と予測長の XOR の OR が 256 未満の時だけ採用。違えば未消費のまま逐次に戻る。出力の下位 2 記号は上位長フィールドを取り除いてから pack。literal 2.57/1.43。`predict4` は 4 個 1 ストア、40 bit・4 B 以上の余裕で実行し 2.72/1.46。出力上限・宣言サイズ・リング末尾・フィルタ開始・トークン末尾余白を越えない。入力の既存の番兵は物理的な先読み用で実ビット数に入れない。
3. v5 `tokens` はトークン・リテラルのカーソルを局所変数化、リテラルを同じループで適用、長さ 1 は直接書く。mixed 1.27/1.08、literal 2.78/1.48。`tokens-ends` は並列側で前記両端コピーを初回折り返し前にも優先、mixed 1.27/1.17、words 1.01/1.16。v29 `predict4` は 10 bit 表を共有し、未登録 0 と記号+1 の表現差を `&- symbolBias` で吸収、literal 2.36、mixed 1.18、period2 4.09。
4. `span` は `copyLZSpan` を Deflate64 等のバッファコピーから切り出す。リングでは論理非重複でも実アドレスが重なるので 16 B 以下は書く前に両端を読む。v29 の 8 B 以下の 1 B ごとのマスクを置換し mixed 1.23、source 1.09、words 1.10。v5 は `tokens-ends` と同じ方針で source 1.10/1.20。`immediate` は v29 で検証後すぐコピーし pending への往復を省き冗長な分岐を整理したが、mixed 1.15、words 1.04 へ低下し戻した。v5 は直列にも両端処理を優先、repeat 0.92/0.91 へ低下。
5. `ring` は v29/v5 共通で余分書きをやめ、折り返しまでを分割、距離 1 は memset、16 以上の反復は SIMD16 と正確な末尾、短周期は従来の 8 B 語コピー。v5 repeat 5.45/5.76 だが mixed 1.25/0.99、v29 words 1.01。`ring-short` で距離 8 にも低下。`split` は連続・非反復条件だけをインライン化し残りを別関数に分離、v29 mixed 1.24、v5 words 1.03/1.17。ただし距離 8 は v29 0.76、v5 直列 0.85。
6. `double` は反復時に直前の周期と書き込み済み部分を合わせ、非重複を保ちながら倍増コピー。v5 距離 2〜32 の標本で 2.25 倍以上、v29 でも距離 3 は 2.29 倍。ただし v29 の距離 2/4/8 は 0.85〜0.86。`pattern` は v29 の距離 1 専用処理を戻し、連続長 32 以上の距離 2/4/8 には 64 bit に敷き詰めた `memset_pattern8`。v29 の各距離 1.47〜1.74 倍へ。`pattern16` は距離 4/8/16 で元位置から直接 `memset_pattern4/8/16`、2 は 32 bit 化。v29 距離 16 が 1.86→2.73、v5 直列 2.25→2.48 倍。これを基に距離 2 と 4 の条件を平坦化。

### RAR 最終計測

`r29-final.tsv`、`r5-final.tsv` の生復号、`rar-full.tsv` の自動スレッドでの公開 API（`compare.py` に4ディレクトリの `.rar` を1件ずつ `--fixture`、`--runs 3 --rounds 2`）。公開 API は全48件で方式・総長・ファイル数・展開ハッシュが一致。倍率は丸め前に計算。

| 元データ | 生 v29 | 生 v5 直列 / 上限8 | RAR4 全体 ms | RAR5 全体 ms |
|---|---:|---:|---:|---:|
| literal | 2.45 | 3.04 / 1.53 | 18.87 → 7.82 | 4.91 → 3.43 |
| mixed | 1.20 | 1.26 / 1.19 | 5.03 → 4.24 | 2.62 → 2.20 |
| source | 1.10 | 1.13 / 1.14 | 11.26 → 10.22 | 6.40 → 5.46 |
| words | 1.09 | 1.05 / 1.15 | 7.96 → 7.18 | 3.50 → 2.94 |
| repeat | 1.25 | 6.42 / 6.50 | 0.37 → 0.35 | 0.84 → 0.30 |
| period2 | 3.84 | 5.78 / 1.83 | 3.86 → 1.18 | 1.03 → 0.79 |

- 最低は v29 alphabet5 で生 1.00、公開 1.01。今回変えていない RAR5 stored `period` は 0.44 → 0.46 ms（0.97）。圧縮入力の全体時間では CRC や初期化も大きい。生の倍率を全体の倍率として使わない。
- `swift test --filter 'RAR|LZWindowCopy|Deflate64|CoreInfrastructureTests'` は `-c release` と `--sanitize address` それぞれ426件、うち22件スキップ、失敗0。初回のシェル変数 `options` は zsh の特殊変数なので `flags` に変更。ASan は約924秒、特に RARIOTests では途中ログが数分止まったが計算は続いていた。

## Snappy Framing 展開（2026-12-15）

`.sz`、tar / cpio の Snappy 外層。読み取り専用。`snzip` がなかったためインストール済み libsnappy 1.3.1 の C API を生成時にだけ使用し、フレーム・CRC は Python で構成。元サイズ未満に縮まない場合は非圧縮チャンク。`random` は非圧縮、`source` は RAR 節と同じ tar（公開 API では内側も対象）、他は各4 MiB。`snap-*.tsv` は `ReadBenchmark` と同じ測定条件で Framing の `read`（CRC 込み、初期化・ファイル I/O なし）。初回は ReadLimits の依存が足りず `ParallelDecodeMemoryBudget`、`CPUTopology`、`LeafDecodePool` を加えた。試作の一部は RAR の ASan やビルドと並行、最終3候補は単独で再測定。

```zsh
# 基準の $root/KaitoKit と RAR 節の $root/kaito-sources.tar を用意
python3 -B Tools/performance/make_snappy.py "$root"
python3 -B Tools/performance/make_snappy.py "$root" --block-size 32767
zsh Tools/performance/snappy.sh "$root/KaitoKit" ../KaitoKit "$root/snap"
# x86_64 版は末尾に -target x86_64-apple-macos26.0 を追加。ここでは Rosetta、実機速度ではない。
for corpus in snappy snappy-32767; do
  "$root/snap" "$root/$corpus"/*.bin > "$root/$corpus.tsv"
done
inputs=()
for archive in "$root"/snappy{,-32767}/*.sz; do inputs+=(--fixture "$archive"); done
python3 -B Tools/performance/compare.py "$root/baseline" "$root/candidate" "${inputs[@]}" \
  --output "$root/snap-full.tsv" --runs 5 --rounds 2
```

### 試行（128 KiB バッファ、単位 ms）

1. `noop` は同一ソース改名。`crc` で ARM の1バイトごとの Swift の表引きを CRC32C 命令に。8 B ごとに非整列 `memcpy`、末尾は1 Bずつ。混合 9.08 → 1.88、乱数 7.99 → 0.60。`double` は距離1を memset、他の一致を両端コピーと非重複の倍増コピーにして repeat 3.09 → 0.76、周期3で 3.89 → 1.01。
2. `wide` で非圧縮チャンクのCRCを先頭4 Bを除いた部分から直接取り、検証済みの元の配列をそのまま配信。短い literal / match は入力と出力に16 Bの余裕があり、match は距離16以上なら16 Bずつ。source 4.81 → 3.77、words 3.11 → 1.90。
3. `quad` は65536 B 限定、CRC 命令を4並列。反転多項式の1ステップを `T(v)=(v>>1) XOR (v&1 ? 0x82f63b78 : 0)` とする。最初の16384 B は初期値 `0xffffffff`、後の3区間は0。末尾から n = 49152,32768,16384 B 離れた区間の結果に `T^(8n-33)(1<<31)`（順に `51e9168b,5ae703ab,1dc403cc`）をキャリーレス乗算し、3積の XOR を64 bit CRC 命令に初期値0で入れ第4区間と XOR、最後に反転。理由は 0≦j<32 に対し `crc64step(0,A<<j) = T^(64-j)(A)`、`T^(31-j)(1<<31)=1<<j`。`fold` では同じ長さに4本の128 bit レーンを使い、従来の CRC16 と同様に 512 bit 先へ畳み、最後に128 bit ごとに合成し CRC 命令2回で縮約。係数は `T^d(1)` で d=512,448,128,64 の順に `740eef02,9e4addf8,f20c0dfe,493c7d27`。両案で mixed 1.23、random 0.25、source 3.50 / 3.48。固定長専用よりも他のCRCと共用可能な後者を採用。
4. `shared-snappy` と `shared-snappy-32767` は128 B 以上でこの処理を共用化。16 B未満の末尾は通常の命令。命令なしなら元のSwift表。CRC16と64の係数、最終縮約、切替条件は変えず、レーン演算だけを共通化。Intelの `_mm_crc32_u64/u8` は Swift のリンクで未定義だったので、手元の Clang `crc32intrin.h` と同じ組み込み関数を直接使用。SSE4.2、PCLMUL は別々に判定。`x86-snappy*` はこの段階での Rosetta 試験。どちらの長さ・CPUでも全件一致。
5. `unroll` は距離16以上かつ出力残り64以上なら16/32/64 Bに切り上げて順に16 Bずつ非重複 memcpy。各読み出しはすでに復元した範囲だけで、論理長を越えた余剰は次のトークンで上書きされ CRC や返す長さには影響しない。mixed 1.26 → 1.02、source 3.45 → 3.19。`tags` は入力残量を検証してから非整列の2/4 Bロード・境界内のポインタ操作に変え 0.90 / 2.78。`peek` の32 bit 先読み短縮経路は同条件で1.00 / 3.11、words 1.41 → 2.02 に悪化して棄却。
6. `matches` は長さ64、距離1/8/16を固定幅の memset / pattern に分岐。`after` は通常コピー優先。どちらも反復には効くが一般データで低下。`run64` は距離1のみ定数長を残す。`{tags,after,run64}-snappy.tsv` の再比較で repeat 0.53/0.41/0.44、source 2.68/2.86/2.78、words 1.39/1.54/1.40。長さ32767でも repeat 0.62/0.43/0.45、source 2.72/2.91/2.76、words 1.51/1.56/1.45。`run64` を選択。

### Snappy 最終計測

`snap-full.tsv` は `compare.py` に `--fixture` で上の2系列16本を渡し、`ref3` と `snap-candidate` を公開 API 経由で各5回×2順序。64 KiB区切りで mixed 9.56 → 1.04 ms (9.23倍)、random 8.21 → 0.44 (18.67倍)、repeat 10.98 → 0.59 (18.53倍)、source 14.96 → 3.08 (4.86倍)、words 12.83 → 1.63 (7.85倍)。全16条件で4.81〜19.66倍。`swift test --filter 'Snappy|CRC16|CRC64|Wave2IntegrityTests'` は Release と `--sanitize address` で各28件、失敗なし。`snap-x86-final-*.tsv` は `snappy.sh` に `-target x86_64-apple-macos26.0` を足し、Rosettaで最終版2系列を再照合（実機 Intel の性能値ではない）。

## WIM XPRESS Huffman / LZX（CAB・CHM と共有、2026-12-15）

### 再現方法

```zsh
git -C ../KaitoKit archive 6b70d24 Sources > "$root/kaito-sources.tar"
python3 -B Tools/performance/make_wim.py "$root"
zsh Tools/performance/wim.sh "$root/reference/KaitoKit" "$root/KaitoKit" "$root/wim-pair"
"$root/wim-pair" "$root"/wim-blocks/*.{xpress,lzx,aligned,raw} > "$root/wim-pair.tsv"
"$root/wim-pair" --check "$root"/wim-blocks/*.{xpress,lzx,aligned,raw} > "$root/wim-check-pair.tsv"
```

`wimlib` がなかったため `Tests/Fixtures/wim/generate.py` の自作エンコーダを使い、単一符号の場合も対となる葉を与えて完全木にする。最初の生成は `bytearray` がハッシュ不可で失敗し、入力を `bytes` にして再生成。mixed / source / words / literal 各 1 MiB × XPRESS / LZX の WIM 8 本は 7zz での独立展開と原本照合を通した。他に E8 密集・random・run03・repeat なども含む先頭 32 KiB の符号化ブロックを使う（LZX は verbatim=1、aligned=2、raw=3）。

`wim-*.tsv` は改名前後の両実装を同じ `swiftc -O` WMO でビルド。各ブロックで初期化・ヘッダー込み32回ずつ×交互8組、別途ウォームアップ1組、組の最終出力の全バイトを比較。表は1回の ns、以下は µs。`--check` は原本を含む短い先頭128通り・末尾切り詰め128通り・単一ビット反転512通り × 28本。`wim-check-inline.tsv` と `wim-check-pair.tsv` はそれぞれ成功9,824件の全バイトと失敗11,680件の KaitoError が同じ。実在する全WIMや複数フレームの全状態の保証ではない。

### 探索履歴（ファイル名の `wim-` 以降）

1. `noop` は同じコードを改名した対照。mixed は 0.98 / 1.00 倍。`table` は XPRESS の 2^15 × UInt32 を共通 LZXHuffmanTable に統合。長さを上位、symbol を下位10 bit に詰める UInt16。alphabet 1〜656、長さ0〜16、長さごとの個数×2^(16−長さ)の和が65536になるか検査（LZX の空を許す木は別扱い、XPRESS は空不可）。短い prefix は最大10 bit、長い suffix だけ実際の最大長まで連続に展開。完全木検査により未初期化の穴を作らない。XPRESS mixed 52.5 → 33.1。木を使わない LZX raw の 29.7 → 52.6 など、WMO 配置差の可能性もあり単一値を木の効果に帰さない。
2. `copy` は XPRESS の未初期化出力に余白確認付き16 Bコピー、距離1は memset、他は倍々コピー。LZX raw をまとめて読み、E8変換前にまとめて履歴窓へ確定。窓と復元済み prefix を参照する `copyLZMatchFillingBuffer` へ、距離は履歴＋出力と窓上限の両方で検査。mixed XPRESS / LZX 24.5 / 68.1、repeat 2.1 / 24.2、raw mixed 14.6。
3. `scan` は LZX ブロック残量を局所化し、E8検索を memchr と非整列 LE32 に。raw mixed 2.7、E8密集は26.3 → 34.4と悪化。`refill` は先に4 Bを調べてから memchr に移り、密集27.3 → 10.3。LE16語列を上位詰めで32 bitずつ補充。消費時は実在ビット数を確認し、raw開始時に先読み分を戻す。余分なデータの拒否も維持。
4. `width8` / `width12` / `width16` / `width10` は符号化20条件で短い表の上限を順に比較。16は LZX literal 194.0（10では154.5）。8・12も明確な優位なし、10を採用。
5. `dense` は先頭から長さ8が192個以上、または長さ7が96個以上のとき4符号を先読みし、全て連続する literal 域内なら一括消費。それ以外では消費せず通常経路へ。XPRESS は次の LE16 を覗くだけで実際の補充順を保ち、生のマッチ長の読み位置を変えない。LZX はブロック・フレームの両方に収まる場合のみ。可変幅と可変個引数 max は literal 131.7 / 137.6。`dense2` の固定幅7/8と対の max で 33.6 / 50.7（旧113.9 / 202.4）。
6. `inline` の LZX matchOffset 強制インライン単独では大差なし。`recent` は直近3距離を局所タプルで保持してブロック・フレーム単位に確定。words 77.4 → 44.3、source 67 → 44.9。`primary` の短表全域＋長表用ゼロ番兵は LZX aligned mixed 48.8 → 53.5、words 50.7 → 54.4。棄却し `recent` に復帰。
7. `shift` は XPRESS 入力を raw pointer、非整列 LE16、範囲確認済みのシフト、距離の暗黙1をシフト前に結合。words 18.5、random 21.0。`pair` は LZX で非整列32 bit読みの上下語交換、UInt16 lookup と一括マスク。XPRESS mixed 2.24倍、words 2.23倍、literal 4.69倍、random 4.97倍、repeat 22.96倍、run03 28.06倍。LZX verbatim 1.62〜4.20倍、raw 2.33〜10.53倍、aligned 2.02〜3.99倍。XPRESS 7/8 bit 符号とマッチ・サイズ境界、LZX 4 literal 先読み直後の raw 遷移・短入力を回帰テストに追加。

### 公開 API と検査

`wim-full.tsv`: `compare.py ref3 wim-candidate` に上記 WIM 8本と `cab-lzx/mixed-blocks.cab`、`chm/multi-chunk.chm.gz`、`wim/{xpress,lzx}.wim` の `.b64` を `--fixture` で渡した（各5回×2順序）。1 MiB の WIM で1.70〜2.99倍、うち mixed LZX 4.020 → 2.323 ms、XPRESS 2.326 → 1.342 ms。小さい CAB は1.48倍、CHM は1.13倍。`swift test --filter 'WIM|Cab|CAB|CHM|Xpress|LZX'` は `-c release` と `--sanitize address` それぞれ50件（1件スキップ）＋3件、失敗なし。

## 7z 分岐変換 / Swap / BCJ2（2026-12-15）

### 再現方法

```zsh
python3 -B Tools/performance/make_filters.py "$root"
zsh Tools/performance/filters.sh "$root/reference/KaitoKit" "$root/KaitoKit" "$root/filter-final"
zsh Tools/performance/filter-encoder.sh "$root/reference/GyoshukuKit" "$root/GyoshukuKit" "$root/fenc-final"
for probe in filter-final fenc-final; do
    "$root/$probe" $root/snappy/{mixed,random,source}.bin $root/filters/{x86,arm64,other}.bin "$root/ref3" > "$root/$probe.tsv"
done
inputs=(); for archive in $root/filters/*.7z; do inputs+=(--fixture "$archive"); done
python3 -B Tools/performance/compare.py "$root/ref3" "$root/filter-candidate" "${inputs[@]}" --output "$root/filter-full.tsv" --runs 5 --rounds 2
```

- `make_filters.py` は命令の多い3標本と 7zz 26.06 の Copy 付き11書庫を生成、方式と展開結果を確認する。`snappy` の3本は Snappy 節参照。`ref3` は実バイナリの例で最終版と後半の圧縮比較だけに使用、再ビルドで中身も変わる。
- `FilterProbe.swift` / `FilterEncoderProbe.swift`：元と候補を同じ `-O` WMO バイナリで交互に8回＋暖機。入力末尾を3 B落として、分岐は開始位置 0xfffffff0 から32 bitの周回を含める（BCJ2は0）。展開は Copy 入力から4 KiB / 128 KiB取り出し、基準の一括読出し結果・終端と比較。BCJ2 単体は全 decision が非変換の合成データ。実際に side stream が使われる試験は公開 API と単体テストを参照。圧縮は `SevenZipFilterEncoder` 本体を切り出し、4093 / 131072 B ごとの push と空の final で各回の出力を比較。Delta:4 は対照。
- `filter-noop` / `fenc-noop` は同じ元実装同士（mixed）。当初 `swiftc` のキャッシュ書込制限、`-module-cache-path` 指定後のマクロ起動制限でビルドできず、許可を得て実行した。以下の試行名は同名 TSV（単位 ns）に対応。短時間・低負荷の比較はばらつく。最終測定時は別プロセスで圧縮側 ASan テストも実行中。

### 展開側の探索（特記しない限り mixed、128 KiB 取得）

1. `filter-buffer`：BCJ と Swap の入力・端数・出力の重複をなくし、同一バッファ内で変換。端数のみ次の入力前に移動。16 / 32 bit 非整列読み書きと byteSwapped。x86 1.15倍、RISC-V 2.22倍、Swap2 / 4 は7.43 / 10.58倍。
2. `filter-direct`：BCJ2 の main を連続範囲で読み、出力へ直接書き、相対アドレスが途切れた時だけ UInt32 に保管。44.02 → 5.37 ms。
3. `filter-vector`：SIMD16 の各バイト mask と `any` は x86 1.41 → 9.27、Thumb 1.42 → 4.26 ms。ARM64 の候補判定を 0x9B で共通化したため BL の上位バイト 0x95〜97 を拾えずバイト照合で停止。標準出力が未 flush のため空TSVは残さず、端末で再実行し原因を確認。BL と ADRP の判定を分離、4レーンにそれぞれ 0x94〜97 が1個だけ現れる回帰テストを追加した。
4. `filter-mask`：SIMD マスクを UInt64 に解釈して候補探索、x86 は trailingZeroBitCount、Swap はレーン置換。全バイト一致だが x86 1.52、RISC-V 4.23、BCJ2 12.71 ms（random 27.91 ms）で棄却。
5. `filter-min`：x86 / Thumb / RISC-V / BCJ2 は XOR とマスク後、符号なしレーン最小値がゼロかで判定。Swap は64 bit で隣接ビット群を交換。順に0.28 / 0.35 / 0.33 / 0.82 / 約0.28 ms。IA64 は最大8バイト目を開始位置とする64 bit非整列窓で0.86 ms。
6. `filter-gate`：IA64 の41 bitスロットを0 / 4 / 8 Bの位置から5 / 14 / 23 bitずらして処理し0.64 ms。BCJ2 は候補のある16 Bを通常走査、x86密集時16.56 → 14.81 ms、random は2.59 → 2.77 ms。前バイトが 0x0F の時は次を必ず確認。`filter-final` は分割出力処理を共通化。128 KiB 取得では7入力×11方式で基準より短い。mixed の BCJ2 は62.77倍だが、実書庫の値に外挿しない。

### 圧縮側の探索

- `fenc-min`：x86 は上記最小値、ARM64 は4命令に候補がなければスキップ。mixed 4.84 / 1.64倍だが密集入力で0.86 / 0.65倍。`fenc-gate` は前候補から8 B超なら x86 SIMD、ARM64 は候補後64 Bを通常走査。密集入力で0.82 / 0.99倍、ARM64 random 0.90倍。
- `fenc-vector`：x86 は64 B以上かつ先頭16 Bに E8/E9 がない場合だけグループ走査。通常ループとグループ走査をインライン展開で分離し、mixed 5.13、random 1.99、source 5.03、密集時1.03倍。ARM64 は `SIMD4<UInt32>` で各レーンのPCに応じ BL/ADRP の変換先を作りマスクで選択。候補が少なければ1.39〜1.66倍でも random 0.82倍。
- `fenc-flat`：ARM64 は候補によらず両変換を計算、末尾をゼロ拡張。mixed 0.65、密集1.03、実バイナリ0.92倍。`fenc-tail`：端数をループ外に分離しても0.66 / 0.86 / 0.97倍。**ARM64 圧縮側は元通り**。`fenc-final` は x86 のみ採用。128 KiBの mixed 4.92、random 1.93、source 4.36、密集1.02、実バイナリ2.57倍。連続する命令の特徴が先頭16 Bと異なると判定は外れ得る。

### 公開 API と検査

`filter-full.tsv`：11方式すべて同じ復元結果。SPARC 1.12倍〜Swap2 9.47倍、BCJ 3.015 → 1.714、BCJ2 42.549 → 15.161、ARM64 3.465 → 2.023 ms。Copy と組み合わせた分離測定であり、LZMA 等の時間は含まない。`swift test --filter 'SevenZip(Filter|Branch|Swap)|BCJ|FilterSpeedDifferentialTests|SolidFilter'` を通常・ASanの両方で実行。各回 KaitoKit 40件、GyoshukuKit 19件（1件スキップ）、失敗なし。BCJ2 は 0x0F と 0x81 の間や相対アドレス内で入出力が分割される場合も検査した。

## CAB Quantum（展開のみ、12月15日）

```zsh
root=build/perf-20261214
python3 -B Tools/performance/make_quantum.py "$root"
zsh Tools/performance/quantum.sh "$root/reference/KaitoKit" "$root/KaitoKit" "$root/q-final"
inputs=($root/quantum/*.cab $root/KaitoKit/Tests/Fixtures/container/cab-quantum.cab.b64)
"$root/q-final" "${inputs[@]}" >"$root/quantum-final.tsv"
args=(); for archive in "${inputs[@]}"; do args+=(--fixture "$archive"); done
python3 -B Tools/performance/compare.py "$root/ref3" "$root/quantum-candidate" "${args[@]}" --output "$root/quantum-full.tsv" --runs 6 --rounds 2
```

`quantum-candidate` は共通の `build-probe.sh` でビルドする。生成器は手元の `QuantumDecoder` の逆演算で測定用 CAB を作るだけで、製品の作成機能ではない。seed 20261215、4×32768 バイト、辞書 10/18 bit、均等/偏ったリテラル、距離1〜4の長さ3〜10と259のコピー。追加の `boundary-10` は 32768+272 バイト、4バイトの種と 126×259 (距離4)、130個の e に続き、距離1024で周回し、長さ12・距離3、末尾 z で閉じる。追加ビットを挟む位置は正規化による消費数＋保留分＋16。

生成の初版は最終符号をバイト境界までしか補わず、matches-18 と skew-18 で外部2ツールとも失敗。2バイト補充後は 7zz の `x -so` が全7件で生成前と完全一致。cabextract `-p` は最初の6件中5件が一致、matches-10 は1フレームに絞っても 2048/32768 で止まり、補充しても解決しなかった。原因は未確定。boundary-10 の外部照合は 7zz のみ。これらは負荷試験として扱い相互運用の証明には使わない。切り分け時に Microsoft の [MS-CAB] v20110304 §§1, 2.2 を確認（形式識別まで、内部アルゴリズムの規定なし）。cabextract サイトは robots 制限。外部実装は参照せず入出力だけを比較した。

### 逐次評価

`QuantumProbe.swift` は改名した基準版と候補を同じ `-O` WMO バイナリに入れ、フレームごとの完全一致を検査。アーカイブ単位で初期化し、ウォームアップ後8回交互、各2反復（小標本32反復）。一部試行は ASan ビルドと重なった。下記の値は ms、単体測定で、公開 API とは分離。

- `quantum-noop.tsv` 同一コード 0.97〜1.00倍。`quantum-copy.tsv` 辞書更新をフレーム末に集約。位置をコピーのたびに進める案は基準位置がずれるため実行前に修正。matches 2.90/2.97倍、既存標本 2.03倍。
- `quantum-bits.tsv` E1/E2 は `UInt16(low ^ high).leadingZeroBitCount`、E3 は `(~low | high)` の下位15 bit の先頭ゼロ数。code の最上位を保ち、残り4バイト以上で非整列一括読み、末尾の補充は従来どおり64 bitまで。random-18 10.38 → 8.28。
- `quantum-select.tsv` シンボル選択までの累積値にその場で8加算、7.32。`quantum-simd.tsv` UInt16 / SIMD8 一括加算は7.29で差が小さく不採用。`quantum-models.tsv` 4モデルをフレーム単位の `inout` に集約し6.02、skew 3.66。
- `quantum-merged.tsv` 2種の正規化のビット取得を統合しインライン化。random 5.52でも skew 4.36、既存標本 0.103 → 0.165 に悪化。`quantum-early.tsv` 正規化なしなら早期 return も5.69/3.80で見送り。
- `quantum-final.tsv` モデル群を構造体で保持し、2段の正規化を分け、ビット取得をインライン化。matches 5.19/5.40倍、random 1.62/1.65倍、skew 1.68/1.70倍、既存標本 3.87倍、極端な境界標本 17.54倍。

`quantum-full.tsv` 公開 API は境界 0.313 → 0.093 (3.38倍)、matches-10 1.317 → 0.305 (4.31倍)、同18で4.15倍、random 1.82〜1.83倍、skew 約1.86倍、既存 CAB 0.449 → 0.146 (3.08倍)。`swift test --filter 'CabReaderTests|Quantum'` と `--sanitize address` が各16件、失敗なし。周回と出力末尾の未使用領域も検査。

## StuffIt / StuffIt X / BinHex（展開のみ、12月15日）

KaitoKit の既存の固定値と `Documentation/verification/2026-09-13-stuffit-slice5.md` の試料を使用。外部のデコーダ実装は参照していない。以前試した Arsenic の Fenwick 木、累積表、SIMD 部分和、MTF、Cyanide の区間探索などは同文書参照。今回も単体でなく公開 API の open + stream を優先。以下、特記なければ中央値 ms。実書庫は再配布しない。

### 試行と判断

1. `ref3 read <書庫> 1 0` で `inbox/stuffit-corpus/perf` を下見。最初は `PROVENANCE.md` まで拾ったため以後は書庫のみ。911AJOKEMIM.mov.sit は17.43 MBで約709、theplanets は325、BirdFluWAVE.sitx は10.75 MBで650、SMSSenderPro3osx.sitx は混合56.8 MBで3585。古い Mac ラッパーは `go/doom-i-101.hqx` でも確認。
2. [sit-bwt.tsv](sit-bwt.tsv)：SMSSender を除く16書庫、2回×2周。Arsenic と Cyanide の逆 BWT を、次の添字を上位24 bit、次に出す byte を下位8 bit に詰めて依存読み出しを削減。Arsenic は指数9〜24、Cyanide は長さが 2^24 以下のみで、それ以上は元の二表に戻す。MTF のシフトに `memmove`。method 13 は `copyLZMatch` と読出し単位の履歴反映（例外時も defer）を併用。Cyanide は1.29〜1.48倍、i_like_icon は約1.02倍。Arsenic はほぼ同等から911の0.86倍まで振れた。別のビルド終了と重なり再計測。
3. [sit-groups.tsv](sit-groups.tsv)：基準 / bwt / groups の順、各2回×2周。Arsenic の16要素以上で4頻度ずつ合計して探索（wrapping add）。911は743.92 / 757.33 / 751.68、theplanets は331 / 336 / 332で見送り。Cyanide の3択で除算を省き、範囲外拒否を残して offset を unit × 累積値と比較。Bird は677 / 535 / 541、Tickershock は97 / 65 / 64、theconceptosx は190 / 129 / 127、warriors_screen は139 / 106 / 104。区間演算の変更には一貫した上積みがなく撤回、**Cyanide の packed + memmove を採用**。i_like_icon は5.81 / 5.94 / 5.56。
4. [hqx-batch.tsv](hqx-batch.tsv)：BinHex は出力サイズ上限を run ごとに加算検査した上で、1 B ごとの `Data.append` を最大16 KiBの一時領域と一括転送に置換。連続 run は同じ byte で初期化。literals 84.00 → 44.99、repeat 68.45 → 27.83、入れ子の doom-i-101 73.81 → 48.70。`make_binhex.py` は全256値×16384 と A×255×16384 を生成し、独立に `binascii.crc_hqx` を使用。
5. [sit-cursor.tsv](sit-cursor.tsv)：4要素探索を外し、Arsenic の算術状態をクラスから `~Copyable` の構造体にしてブロックごとに inout。初回は全プロパティ初期化前に self が捕捉されコンパイル失敗、finalBlock の読みを領域確保前に移動。911は753.16 → 754.35、Iconfactory は364.56 → 370.84、theplanets は335.58 → 336.87。**Arsenic の変更は全て撤回**。この段では Cyanide の3択変更はまだ含む。同時に BinHex / MacBinary / UDF の非反転 CRC16XModem に、連続領域のみ8表で8 byteずつ処理する経路を追加。非連続の Sequence は逐次のまま。literals 83.11 → 18.39、repeat 69.08 → 1.87、doom-i-101 73.19 → 32.18。**BinHex バッチと CRC を採用**。
6. [sit-finished.tsv](sit-finished.tsv)：採用分だけの20書庫、2回×2周。別テストと並走、絶対値に注意。BinHex は4.52 / 36.67 / 2.25倍。Cyanide は1.28〜1.50倍、SMSSender は3893 → 3652。Arsenic は元と同じ実装でも CoralReef 0.80倍、Iconfactory 0.85倍。[sit-repeat.tsv](sit-repeat.tsv) で3回×2周に増やすと各1.00 / 1.01倍、911は748.52 → 799.49（0.94倍）、i_like_icon は5.85 → 5.64。小差を速度向上と判定しない。

### 方式別の検証

- [StuffItVectorProbe.swift](../../../Tools/performance/StuffItVectorProbe.swift) は固定値・独立合成値を合計48件、入力メモリを共有して decoder の作成から EOF までを11回（先頭の別1回を除外）、毎回バイト列と長さを照合。[基準](sit-vectors-before.tsv) / [採用](sit-vectors-after.tsv) の単位は ns。従来型は0 / 1 / 2 / 3 / 5 / 6 / 8 / 13 / 14 / 15、X は100を加算し100〜107。Iron は旧上限4件が `Iron run overrun` 等で拒否されることが仕様（`testIronNativeVectorsAndLegacyProfileDifference`）なので native 8件を対象とした。初回の Brimstone ヘッダ欠落で memory exponent エラー、`testBrimstoneVectors` に従いメモリ指数と order を補った。Darkhorse / Deflate は20 / 15を前置。200以降は圧縮方式でなくフィルタなので除外。
- method 13 の preset 1 の逆符号で AB + 長さ32832を距離2、1024、1024で複写 + C + 同長を距離1で複写。131331 B が153.4 → 37.0 µs（4.15倍）、**この経路を採用**。実書庫1件に同じ倍率を期待しない。他の多くは数 byte〜数 KiBで初期化の比重が高い。例：method 5 の33024 B 約1 ms、Brimstone の20000 B 約3.5 ms、Iron の6656 B 約0.75 ms。モデルの再起動・確率更新・JPEG 再構成を変える前に、同方式の長い実入力と参照結果を増やすこと。
- `StuffItCodecTests` は上記の長距離・重なり・辞書周回を1〜131331 Bの読出しで検査。`StuffItWrapperTests` は CRC の長さ0〜288と非連続列、49153 Bの escape / バッチ境界と破損拒否。絞り込み Debug 21件、UDF を含め36件で失敗なし。最終 `swift test --sanitize address --filter 'StuffIt|UDF'` は本体170件（11 skip）+ Compat 1件、失敗なし。

```zsh
python3 -B Tools/performance/make_binhex.py "$root"
corpus=../KaitoKit/inbox/stuffit-corpus
args=()
for archive in "$root"/binhex/*.hqx "$corpus"/go/doom-i-101.hqx "$corpus"/perf/*.(sit|sitx|SIT); do
  args+=(--fixture "$archive")
done
python3 -B Tools/performance/compare.py "$root/baseline" "$root/candidate" "${args[@]}" --runs 2 --rounds 2 --output "$root/sit-finished.tsv"
for label in before after; do
  if [[ $label == before ]]; then pkg="$root/KaitoKit"; else pkg=../KaitoKit; fi
  swift build --package-path "$pkg" -c release --target KaitoKit -Xswiftc -enable-testing
  dir=$(swift build --package-path "$pkg" -c release --show-bin-path)
  swiftc -O -swift-version 6 -target arm64-apple-macosx26.0 -I "$dir" -I "$pkg/Sources/CBzip2" \
    Tools/performance/StuffItVectorProbe.swift "$dir/KaitoKit.o" -lz -lbz2 -o "$root/vectors-$label"
  "$root/vectors-$label" ../KaitoKit/Tests/Fixtures/stuffit > "$root/sit-vectors-$label.tsv"
done
```

通常の GyoshukuKit 依存ビルドの KaitoKit は `@testable` 不可。上記は単体をテスト可能にビルドする。今回の after は `swift test -c release` の生成物を使用。出力ディレクトリは Xcode 版 SwiftPM のもの。別環境で `.o` を複数に分ける場合はリンク引数も適合させる。

## 最終結果

2026-12-15。先頭の基準コミットを使った `ref3` と、両 Kit の最終ソースを使った `finished` の比較。計測用コピーの `Sources` はそれぞれ兄弟リポジトリと `diff -qr` で照合。中間の試作同士の倍率は掛け合わせない。**既定では圧縮率を犠牲にする分割を増やさず、出力を変える高速化は明示的な「速さを優先する」に限定**した。既定とはこの節では `prefersSpeed = false` のこと。自動 Stored 判定は比較のため両方で無効。

### 形式から探す

[生成・往復47条件](finished-mixed.tsv) と [既存書庫82標本](finished-fixtures.tsv) の `format` 列の和集合。別名・内包する形式・符号化方式は別の形式として加算しない。作成できない形式は読み取りだけ。数値は各節の同一条件の対照と比べる。共有部の変更が全コンテナ・全ブロックで使われるわけではない。

|形式（計36）|経路と結論|
|---|---|
|`zip`|Deflate、BZip2、LZMA、XZ、Zstd、PPMd I は各節の共通処理。Shrink、Reduce 1〜4、Implode、Deflate64 は読み取りのみ。Stored は対照。ZipCrypto の逐次 Deflate は維持。|
|`7z`|BZip2 の単独項目、LZMA1/2、PPMd H、Deflate、読み取りの Deflate64・Zstd。Delta、BCJ（x86、ARM、Thumb、ARM64、PPC、SPARC、IA-64、RISC-V）、BCJ2、Swap2/4 は変換単体と組合せを区別。Copy は対照。|
|`tar`|無圧縮と下記の書き込み可能な単体10方式。tar.bz2 の末尾、tar.gz 等の片境界・編集経路を調整。tar.lz4 は全長不明のため従来幅。|
|`compress`|単体・tar.Z とも LZW の辞書と読み書きのビット処理を変更。|
|`bzip2`|書き込みは7z・tarの並列度、読み取りはブロック探索・復元・並列の選択。単体と ZIP の既に並列の圧縮には同じ倍率を期待しない。|
|`xz`、`lzma`、`lzip`|LZMA/2 の BT4、HC4、辞書探索の補助スレッドと片並列の予算、復号の literal 経路。preset・辞書・極限設定を区別。XZ の OS 側フォールバックは対象外。|
|`gzip`|Deflate の速さ優先は128 KiB、既存履歴を維持。読み取りの終端排出と切断判定の回帰を修正。|
|`zstd`|中高レベルの探索・最適パーサを改善。速さ優先は L1〜5 が256 KiB、L6〜19 が512 KiB。読み取り本体は既存の並列処理を使用。|
|`lz4`|速さ優先で全長既知の単体は 8 MiB 以下で256 KiB、32 MiB 以下で1 MiB、それ以上は4 MiB。読取側のブロック数上限も考慮。|
|`lzfse`、`brotli`|Apple Compression。LZFSE の単体・tar は速さ優先で128 KiB並列。通常ストリームのバッファ変更は見送り。LZVN を含め OS 内部は変更しない。|
|`aar`|Apple Archive の作成は framework の pbze。読み取りの pbze / pbz4 / pbzx / pbzz / pbzb も独自の単体 writer と混同しない。OS 内部の並列化は置換しない。|
|`lha`|LH5〜7 の符号化、LH4〜7・LHArk・LHX の静的 Huffman、LH1 の適応木、LZS / LZ5 の展開。LH0 / LZ4 / PM0 は格納のみ。|
|`arj`|1〜3 は静的 LH と共通。0 は格納、未対応の4を性能評価に含めない。|
|`rar`|1.3/1.4・v15、v20/26（音声を含む）、v29・RAR5 の LZ 系を個別評価。v29 の PPMd H は共通。solid の履歴と切り替えを保持。|
|`snappy`|Framing の圧縮・非圧縮チャンク、LZ 転送と masked CRC32C。tar / cpio の外層にも使用。|
|`wim`、`cab`、`chm`|XPRESS Huffman、共有 LZX、CAB Quantum。CAB の MSZIP は Deflate、格納領域は対照。|
|`sit`、`sitx`|classic / 5 の method 13、X の Cyanide を採用。Arsenic は撤回。他方式は固定・合成ベクトルの結果を参照。拒否用標本は成功例に含めない。|
|`binhex`、`macbinary`、`udf`|BinHex の RLE と一括転送、3形式が使う非反転 CRC-16/XMODEM。UDF 本文全部がこの CRC を通るわけではない。|
|`applesingle`、`ar`、`asar`、`cfb`、`iso`|fork、格納ファイル、sector や extent の読み取りを対照にした。コピーまでを圧縮とみなさず、元の配置・境界処理を維持。ISO の zisofs は別途 zlib 経路。|
|`cpio`、`rpm`、`pbzx`|cpio の外層、RPM の gzip / BZip2 / XZ / LZMA / Zstd 等、pbzx の XZ または raw を区別。コンテナ固有の配置・索引を変更せず。|
|`dmg`、`xar`|zlib / BZip2 / XZ、DMG の LZFSE、xar の LZMA、格納領域を区別。各 chunk / heap の既存経路を利用し、全体をまとめて展開する変更はしない。|

### 最終対照の読み方

- 自動スレッド、4 MiB `mixed`、中央値 ms（基準→変更後、倍率＝基準÷変更後）。書込は作成〜finish、読取は open＋通常ファイルを最後まで読み出す時間。展開先へのファイル書き込み、UI、初回起動は含まない。最終確認はほかのテストやビルドと重なる時間帯もある。小差は採否の根拠にせず、追試は負荷を止めて順序を入れ替える。
- [通常・単体ファイル378条件](finished-levels.tsv) と [通常・3ファイル280条件](finished-batch.tsv) は**全658条件で圧縮後の SHA-256 も一致**。4 MiB の47条件も一致。これは測定範囲内の一致であり、任意の入力・環境でのビット一致保証ではない。
- [速さ優先・単体ファイル378条件](finished-single-fast.tsv) と [速さ優先・3ファイル280条件](finished-batch-fast.tsv) はそれぞれ97、35条件で圧縮後 SHA-256 が変わった。両モード計1,316条件で展開したファイルの本文・長さ・境界が一致。複数ファイルでは追加時の名前・順序も照合。通常と速さ優先はサイズが異なるので、この全レベル検査の時間同士は比較しない。1回測定は正しさと経路の確認用。
- 既存82標本は開けたことだけでなく、両プローブ間で通常ファイルの内容・名前・方式・長さを照合。読取時間が10%超伸びた6標本もあり、差の最大は約0.05 ms。全方式の外部実装との互換性・全オプションの組合せを証明するものではない。

|通常・代表条件|圧縮 ms（倍）|展開 ms（倍）|
|---|---:|---:|
|.Z|32.63→24.20（1.35）|106.51→10.47（10.17）|
|tar.Z|30.18→23.10（1.31）|105.21→10.51（10.01）|
|7z BZip2|176.03→53.45（3.29）|47.95→13.51（3.55）|
|tar.bz2|174.36→51.74（3.37）|47.92→13.26（3.61）|
|.bz2|53.41→51.56（1.04）|48.69→12.97（3.75）|
|XZ L6|865.03→490.61（1.76）|22.11→21.17（1.04）|
|ZIP XZ L6|891.86→491.50（1.81）|22.31→21.38（1.04）|
|lzip|863.10→468.17（1.84）|21.81→20.41（1.07）|
|7z PPMd|151.72→134.40（1.13）|213.49→174.44（1.22）|
|ZIP PPMd|149.96→140.31（1.07）|185.75→174.13（1.07）|
|LHA LH5|12.01→11.02（1.09）|8.58→5.32（1.61）|
|7z solid Delta:4（追試）|723.93→715.12（1.01）|52.75→25.65（2.06）|

[solid 追試](finished-solid.tsv) では Delta:4 の初回圧縮 0.95 倍は再現せず。一方 x86、ARM64、フィルタなしの 7z LZMA2 は圧縮 0.98 / 0.99 / 0.98 倍、展開 1.12 / 1.08 / 1.04 倍。Arsenic の [911 再測定](sit-911.tsv) も 733.27→722.61 ms（1.01倍）で、元コードのままの揺れと判断した。

[速さ優先の追試](finished-speed.tsv) は各条件で通常同士と ON 同士を測定。以下は **ON 同士**。出力分割の変更で展開の並列度も変わり得る。通常同士で初回の LHA 格納・LZ4・LZFSE の大幅な圧縮改善は再現せず（1.03 / 1.02 / 1.00倍）、LH6 は1.39倍。

|速さ優先・代表条件|圧縮 ms（倍）|圧縮後 byte|
|---|---:|---:|
|LZFSE|19.82→2.37（8.38）|1,019,711→1,026,942|
|tar.lzfse|19.96→2.38（8.40）|1,019,942→1,027,346|
|gzip|8.81→3.79（2.32）|1,062,048→1,062,589|
|ZIP Deflate|8.59→3.60（2.39）|1,062,172→1,062,713|
|7z Deflate|8.78→3.82（2.30）|1,062,147→1,062,688|
|LZ4|3.19→1.28（2.50）|1,264,584→1,267,328|
|Zstd L3|9.33→1.92（4.87）|843,535→898,275|
|ZIP Zstd|9.44→1.85（5.10）|843,677→898,417|
|tar.zst|9.18→1.78（5.15）|843,636→898,376|

**トレードオフ**：同じ追試で tar.lz4 は圧縮 3.09→3.26 ms、ZIP 格納は 1.30→1.43 ms。出力が変わらない対照も必ず残す。Zstd L3 の単体はこの入力で +6.49% だが上限ではない。3ファイルの全レベル検査で tar.zst L2 が約3倍の大きさになったので、先頭8 byte だけを変えた同一内容3本で追加検査した。独立片をまたいで履歴を利用できないため、類似ファイルをまとめる場合は特に注意する。

|ファイルあたりの byte × 3|ON 同士の条件|圧縮 ms（倍）|圧縮後 byte|
|---|---|---:|---:|
|[131,103](finished-tar3-131103.tsv)|tar.zst L2|0.498→0.465（1.07）|26,701→79,939|
|[524,319](finished-tar3-524319.tsv)|tar.zst L3|1.811→1.167（1.55）|109,948→337,314|
|[1,398,101](finished-tar3-1398101.tsv)|tar.zst L3|4.000→1.791（2.23）|575,766→904,119|

### 追試コマンド

先頭の「基準と再測定」のビルド後に実行する。保存値 `ref3` / `finished` に対応する実行ファイル名をそれぞれ `baseline` / `candidate` とした。通常のビット一致は保存後にも検査した。再測定では `--require-identical` を付けて途中の差異でも停止できる。実書庫 911 は別途ローカルの同一標本を用意できる場合のみ。

```zsh
compare=(python3 -B Tools/performance/compare.py "$root/baseline" "$root/candidate")
"${compare[@]}" --levels --size 65536 --runs 1 --rounds 1 --require-identical --output "$root/finished-levels.tsv"
"${compare[@]}" --levels --files 3 --size 32768 --runs 1 --rounds 1 --require-identical --output "$root/finished-batch.tsv"
for mode in single batch; do
  listing=--list-levels; size=524319; files=1
  if [[ $mode == batch ]]; then listing=--list-archive-levels; size=131103; files=3; fi
  cases=()
  while IFS= read -r name; do cases+=(--case "${name}-speed"); done < <("$root/candidate" "$listing")
  "${compare[@]}" "${cases[@]}" --files "$files" --size "$size" --runs 1 --rounds 1 --output "$root/finished-$mode-fast.tsv"
done
"${compare[@]}" --fixtures ../KaitoKit/Tests/Fixtures --runs 5 --rounds 2 --output "$root/finished-fixtures.tsv"
"${compare[@]}" --runs 2 --rounds 2 --require-identical --output "$root/finished-mixed.tsv"
"${compare[@]}" --case 7z-solid-delta4 --case 7z-solid-x86 --case 7z-solid-arm64 --case 7z-lzma2 --runs 3 --rounds 2 --output "$root/finished-solid.tsv"
cases=()
for name in lzfse tar-lzfse gzip zip-deflate 7z-deflate tar-gzip lz4 tar-lz4 zstd zip-zstd tar-zstd lha-stored zip-stored lha-lh6; do cases+=(--case "$name"); done
"${compare[@]}" "${cases[@]}" --include-speed --runs 4 --rounds 2 --output "$root/finished-speed.tsv"
for size in 131103 524319 1398101; do
  "${compare[@]}" --files 3 --size "$size" --case tar-zstd-level2 --case tar-zstd-level3 --case tar-zstd-level6 --include-speed --runs 7 --rounds 2 --output "$root/finished-tar3-$size.tsv"
done
"${compare[@]}" --fixture ../KaitoKit/inbox/stuffit-corpus/perf/911AJOKEMIM.mov.sit --runs 4 --rounds 2 --output "$root/sit-911.tsv"
```

### 最終検査と次の調査

|コマンド（KaitoFinder 直下から）|総数|成功|skip|失敗|
|---|---:|---:|---:|---:|
|`swift test --package-path ../GyoshukuKit -c release`|974|919|55|0|
|`swift test --package-path ../KaitoKit -c release`（本体）|2,269|2,206|63|0|
|同上（Compat）|35|35|0|0|
|`env DEVELOPER_DIR=/Applications/Xcode.app xcodebuild -project KaitoFinder.xcodeproj -scheme KaitoFinder -destination 'platform=macOS,arch=arm64' test`|1,833|1,799|34|0|
|合計|5,111|4,959|152|0|

GyoshukuKit の全件実行は書き込み側の最終変更後、読み取り側の最後の調整前に開始した。KaitoKit 全件・アプリ統合・上の最終対照はその調整も含む。Xcode は `TEST SUCCEEDED`。一部の UI・分割保存テストではスレッドの QoS 差による待ちの警告あり。未実行の検査は合格に含めず、ASan や方式別の再試験もこの総数に加えていない。最終対照の12表（`finished-*.tsv` と `sit-911.tsv`）は追加測定・重複条件を含む1,496組で `sha256`、`entrySHA256`、形式・方式・件数・長さを再照合した。

後続作業は以下の順で検討する。速度はこの機種と標本での値であり、理論限界や全経路の改善を意味しない。

1. **小さい類似ファイルの tar.zst**：追加前に総長が確定しないストリームと編集時の片境界を崩さず、最初の片を保留する費用と辞書再利用を比べる。上記3サイズ、非類似・乱数、大きな単体、1スレッドで、出力サイズ・初回出力までの遅延・ピークメモリも比較する。サイズを優先する利用者は現状のまま速さ優先を切る。
2. **実機の範囲**：低メモリ機と少コア機で LZMA の補助探索・辞書予算、BZip2 の復元、Zstd の片数を追試する。連続処理の消費電力・温度、ピーク RSS、UI から展開先への書き出しも別計測する。arm64 固有の最適化は他 CPU のフォールバックと別に判定する。
3. **旧方式**：実データを増やし、小さい標本の open と stream の内訳、solid の途中読み・中止、破損時のエラーを先に比較する。特に Arsenic は頻度探索と状態の値型化の再試行より先に、別の入力で支配的な処理を測る。再配布できないローカル書庫・生成用の第三者バイナリはこの台帳に含めない。
4. **既存の調査を再利用**：兄弟配置の `KaitoKit/Documentation/verification/2026-09-26-zstd-p11.md`、`KaitoKit/Documentation/verification/2026-11-05-codec-performance.md`、`GyoshukuKit/Documentation/verification/2026-11-05-encoder-performance.md`、`KaitoAccelLab/Documentation/speed-report.md`（特に§8〜11）を読む。GPU / NPU は過去の別実験。今回は再測定も本番依存の追加もしていない。転送・同期・出力検証を除いたカーネル単体の数字だけで採用しない。

成果物は KaitoFinder の本ディレクトリと `Tools/performance/`、各 Kit の実装・回帰テスト・設計資料。`build/perf-20261214/` は作業用で、保存すべき唯一の測定値やコードをそこに置かない。3リポジトリを別々に引き継ぐ際は、追跡前の新しいファイルも忘れずに含める。
