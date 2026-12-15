import argparse
from pathlib import Path

from compare import payload


def create_inputs(root):
    sources = (root / 'kaito-sources.tar').read_bytes()
    normal = root / 'rar5'
    more = root / 'rar-more'
    short = root / 'short'
    for directory in (normal, more, short, root / 'rar4'):
        directory.mkdir()
    size = 4 << 20
    for kind in ('mixed', 'words', 'repeat'):
        (normal / f'{kind}.bin').write_bytes(payload(kind, size))
    random = payload('random', size)
    (normal / 'literal.bin').write_bytes(bytes(value & 127 for value in random))
    (normal / 'source.bin').write_bytes(sources)
    for kind in ('mixed', 'words'):
        (more / f'{kind}16.bin').write_bytes(payload(kind, 16 << 20))
    for bits in (4, 5, 6, 7):
        (more / f'alphabet{bits}.bin').write_bytes(bytes(value & ((1 << bits) - 1) for value in random))
    period = random[:(1 << 20) - 5] * 6
    (more / 'period.bin').write_bytes(period)
    (more / 'period2.bin').write_bytes(period[:(3 << 18) - 3] * 8)
    (more / 'skew.bin').write_bytes(bytes(value % 200 for value in period[:size]))
    for distance in (2, 3, 4, 7, 8, 9, 16, 17, 31, 32):
        (short / f'run{distance:02d}.bin').write_bytes((bytes(range(distance)) * (size // distance + 1))[:size])


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('root', type=Path)
    create_inputs(parser.parse_args().root)
