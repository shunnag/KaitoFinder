"""Create single-member ZIP archives with KaitoKit's independent fixture writers."""

import argparse
from pathlib import Path

from generate import implode, reduce, shrink, verify, zip_archive


def encodings(data):
    yield 'shrink', 1, 0, shrink(data)
    for factor in (1, 4):
        yield f'reduce{factor}', 1 + factor, 0, reduce(data, factor)
    yield 'empty', 2, 0, reduce(data, 1, use_followers=False)
    for flags in (0, 6):
        yield f'implode{flags}', 6, flags, implode(data, bool(flags & 2), bool(flags & 4))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('inputs', type=Path, nargs='+')
    parser.add_argument('--size', type=int, default=98_305)
    parser.add_argument('--verify', action='store_true')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    for path in args.inputs:
        data = path.read_bytes()[:args.size]
        if not data:
            parser.error('input must be nonempty')
        for name, method, flags, packed in encodings(data):
            destination = args.output / f'{path.stem}-{name}.zip'
            with destination.open('xb') as archive:
                archive.write(zip_archive([(path.name, method, flags, packed, data)]))
            if args.verify:
                readers = ['unzip', '7zz', 'deark'] if method in (1, 6) else ['deark']
                verify(destination.resolve(), {path.name: data}, readers)
            print(destination, len(data), len(packed), flush=True)


if __name__ == '__main__':
    main()
