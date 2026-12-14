"""Build level-0 LH1 test members from the KaitoAccelLab token corpus."""

import argparse
from bisect import bisect_right
from pathlib import Path
import struct

from make_larc_corpus import LArcEncoder, crc16_arc, tokens


class AdaptiveCodes:
    symbols = 314
    root = 2 * symbols - 2

    def __init__(self):
        self.frequency = [1] * self.symbols
        self.child = list(range(self.root + 1, self.root + 1 + self.symbols))
        self.parent = [0] * (self.root + 1 + self.symbols)
        self.build()

    def bind(self, node):
        child = self.child[node]
        self.parent[child] = node
        if child < self.root:
            self.parent[child + 1] = node

    def build(self):
        for left in range(0, self.root, 2):
            weight = self.frequency[left] + self.frequency[left + 1]
            index = bisect_right(self.frequency, weight)
            self.frequency.insert(index, weight)
            self.child.insert(index, left)
        for node in range(self.root + 1):
            self.bind(node)

    def write(self, output, symbol):
        node = self.parent[self.root + 1 + symbol]
        code = width = 0
        while node != self.root:
            code |= (node & 1) << width
            width += 1
            node = self.parent[node]
        output.bits(code, width)
        if self.frequency[self.root] == 32768:
            leaves = [index for index, child in enumerate(self.child) if child > self.root]
            self.frequency = [(self.frequency[index] + 1) // 2 for index in leaves]
            self.child = [self.child[index] for index in leaves]
            self.build()
        node = self.parent[self.root + 1 + symbol]
        while node != self.root:
            target = bisect_right(self.frequency, self.frequency[node], node + 1) - 1
            if target != node:
                self.child[node], self.child[target] = self.child[target], self.child[node]
                self.bind(node)
                self.bind(target)
            self.frequency[target] += 1
            node = self.parent[target]
        self.frequency[self.root] += 1


def encode(data):
    codes = AdaptiveCodes()
    output = LArcEncoder('-lh1-')
    prefixes = []
    start = 0
    for width, count in enumerate((1, 3, 8, 12, 24, 16), start=3):
        for prefix in range(start, start + count):
            prefixes.append((prefix, width))
        start = (start + count) * 2
    position = 0
    for literal, source, length in tokens(data, 4096, 60):
        if literal >= 0:
            codes.write(output, literal)
            position += 1
        else:
            codes.write(output, length + 253)
            distance = position - source - 1
            output.bits(*prefixes[distance >> 6])
            output.bits(distance & 63, 6)
            position += length
    return output.finish()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    parser.add_argument('inputs', type=Path, nargs='+')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    for path in args.inputs:
        name = path.name.encode('utf8')
        data = path.read_bytes()
        packed = encode(data)
        header = b'-lh1-' + struct.pack('<IIIBBB', len(packed), len(data), 0, 32, 0, len(name))
        header += name + struct.pack('<H', crc16_arc(data)) + b'U'
        destination = args.output / f'{path.stem}-lh1.lzh'
        with destination.open('xb') as archive:
            archive.write(bytes([len(header), sum(header) & 255]) + header + packed + b'\0')
        print(destination, len(data), len(packed), flush=True)


if __name__ == '__main__':
    main()
