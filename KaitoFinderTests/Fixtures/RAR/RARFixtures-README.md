# RAR fixtures

`MaterializerReaderPoolTests` が読む RAR の書庫。CI には `rar` がなく、KaitoKit の fixture に同じ形の書庫もないので、凍結して置く。
`generate-rar-fixtures.py` と RAR 6.24（RAR4 を書ける最後の系列）で作った。項目の内容は式から作り、日時と mode は固定で、
持ち主と元の path は入っていない。

| 書庫 | 形 | テストに要る理由 |
|---|---|---|
| `solid-rar5` | 五つの項目の solid | `middle.bin` の圧縮した長さ（68,055 byte）が、KaitoKit が並列に復号する下限の 64 KiB を超える |
| `solid-rar4` | 同じ名前の五つの項目の solid | 8 MiB の `middle.bin` が 4 MiB の辞書より大きい。KaitoKit にある solid の RAR4 は項目が 24 KB までで、書庫が小さすぎる |
| `independent-rar5`・`independent-rar4` | solid でない 68 の項目 | 小さな三つの項目の後に、先読みする 1 MiB ほどの項目が続く |
| `groups-rar5`・`groups-rar4` | 二つずつの solid group と、group に入らない一つの項目 | group の内と外の項目を行き来する |

どれも base64 で、`.gz.b64` は書庫を gzip で縮めてから base64 にしたもの。SHA-256 は復号した書庫の値。

| File | Bytes | SHA-256 |
|---|---:|---|
| solid-rar5.rar.gz.b64 | 69,025 | 4f9bfdc6adbbda3e97f04bef71964eb934fab7a31a9e295e202d11e9d8594e11 |
| solid-rar4.rar.gz.b64 | 7,048 | 9c075828c321582bf4aee31d1a8af657bca37dbdf1e8298f8e06f7c02340685d |
| independent-rar5.rar.gz.b64 | 13,906 | a666941c06722b4866f8d1e0acbda27a47489fe36b0e3706750bf6ad14eab9c8 |
| independent-rar4.rar.gz.b64 | 44,464 | 57f62bc76f719dc48d3741d9aef58a5c08556d87fd2390e238856e4a84764189 |
| groups-rar5.rar.b64 | 624 | 6fbfc27173b17fb9819ddecfb4ba24fa8cbdf2a99e0c14cd4c85670068a3a092 |
| groups-rar4.rar.b64 | 658 | f858064ab0199e437e9a4b1242c0454c0728b6330f532e9a5b6480d7ed9891a0 |
