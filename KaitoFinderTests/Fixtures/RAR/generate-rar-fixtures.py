#!/usr/bin/env python3
"""MaterializerReaderPoolTests が読む RAR の書庫を作り直す。

RAR4 の形式を書けるのは RAR 6 までの rar なので、RAR5 の書庫も同じ RAR 6.24 で作る。
使い方: generate-rar-fixtures.py <rar 6.24 の path>
"""

import base64
import gzip
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile

MIB = 1 << 20


def data(index, count):
    """MaterializerReaderPoolTests.data(_:count:) と同じ、7 bit の乱数。"""
    state = ((index + 1) * 2_654_435_761 | 1) & 0xffff_ffff
    result = bytearray()
    for _ in range(count):
        state ^= state << 13 & 0xffff_ffff
        state ^= state >> 17
        state ^= state << 5 & 0xffff_ffff
        result.append(state & 0x7f)
    return bytes(result)


def repeated(index, count):
    """MaterializerReaderPoolTests.repeatedData(_:count:) と同じ、64 byte の繰り返し。"""
    return (data(index, 64) * (count // 64 + 1))[:count]


def solid(middle):
    names = ['a.bin', 'b.bin', 'middle.bin', 'x.bin', 'y.bin']
    return [(name, middle if name == 'middle.bin' else repeated(index, 1 * MIB)) for index, name in enumerate(names)]


INDEPENDENT = [(f'item{index:03d}.bin', repeated(1, 9_000 + index if index < 3 else MIB - index)) for index in range(68)]
GROUPS = [(f'item{index}.bin', repeated(index + 7, 1_000 + index)) for index in range(5)]
# 辞書（128 KiB）より長い周期なので、512 byte の乱数は毎回 literal になる。圧縮した長さが KaitoKit の並列の復号の
# 下限（64 KiB）を超え、しかも書庫そのものは gzip で縮む。
PERIODIC = (data(9, 512) + bytes((132 << 10) - 512)) * 144

ARCHIVES = {
    'solid-rar5.rar.gz': (['-ma5', '-s', '-m3', '-md128k', '-mcD-', '-mcE-'], solid(PERIODIC)),
    'solid-rar4.rar.gz': (['-ma4', '-s', '-m3', '-md4m', '-mct-'], solid(repeated(2, 8 * MIB))),
    'independent-rar5.rar.gz': (['-ma5', '-s-', '-m1', '-md4m'], INDEPENDENT),
    'independent-rar4.rar.gz': (['-ma4', '-s-', '-m1', '-md4m'], INDEPENDENT),
    # 二つずつ group にするので、最後の一つはどの group にも入らない。
    'groups-rar5.rar': (['-ma5', '-s2', '-ds'], GROUPS),
    'groups-rar4.rar': (['-ma4', '-s2', '-ds'], GROUPS),
}


def archive(rar, options, items):
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        files = root / 'files'
        files.mkdir()
        for name, content in items:
            path = files / name
            path.write_bytes(content)
            path.chmod(0o644)
            os.utime(path, (1_700_000_000, 1_700_000_000))
        # 設定 file・時間帯・thread の数で byte が変わらないようにする。
        subprocess.run([rar, 'a', '-idq', '-cfg-', '-mt1', *options, str(root / 'archive.rar'), *(name for name, _ in items)],
                       cwd=files, check=True, env={'HOME': temporary, 'LC_ALL': 'C', 'TZ': 'UTC'})
        return (root / 'archive.rar').read_bytes()


if __name__ == '__main__':
    for name, (options, items) in ARCHIVES.items():
        raw = archive(sys.argv[1], options, items)
        stored = gzip.compress(raw, 9, mtime=0) if name.endswith('.gz') else raw
        Path(__file__).with_name(name + '.b64').write_bytes(base64.encodebytes(stored))
        print(f'| {name}.b64 | {len(raw):,} | {hashlib.sha256(raw).hexdigest()} |')
