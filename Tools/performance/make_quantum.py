import random
import struct
import subprocess
import sys
from pathlib import Path


class Distribution:
    def __init__(self, count):
        self.order = list(range(count))
        self.totals = list(range(count, -1, -1))
        self.timer = 4

    def interval(self, symbol):
        slot = self.order.index(symbol)
        totals = self.totals
        bounds = totals[slot + 1], totals[slot], totals[0]
        for index in range(slot + 1):
            totals[index] += 8
        if totals[0] > 3800:
            self.timer -= 1
            if self.timer:
                for index in reversed(range(len(self.order))):
                    totals[index] = max(totals[index] // 2, totals[index + 1] + 1)
            else:
                self.timer = 50
                weights = [(above - below + 1) // 2 for above, below in zip(totals, totals[1:])]
                for left in range(len(weights)):
                    for right in range(left + 1, len(weights)):
                        if weights[left] < weights[right]:
                            for array in [weights, self.order]:
                                array[left], array[right] = array[right], array[left]
                for index in reversed(range(len(weights))):
                    totals[index] = totals[index + 1] + weights[index]
        return bounds


class Frame:
    def __init__(self):
        self.lower, self.upper = 0, 65535
        self.deferred = 0
        self.bits = bytearray()
        self.extras = []

    def insert(self, value, width):
        self.extras.append((len(self.bits) + self.deferred + 16, [(value >> shift) & 1 for shift in reversed(range(width))]))

    def emit(self, bit):
        self.bits.append(bit)
        self.bits.extend([1 - bit] * self.deferred)
        self.deferred = 0

    def write(self, model, symbol):
        start, stop, total = model.interval(symbol)
        width = self.upper + 1 - self.lower
        lower = self.lower + start * width // total
        upper = self.lower + stop * width // total - 1
        while True:
            if lower >> 15 == upper >> 15:
                self.emit(lower >> 15)
            elif lower >= 16384 and upper < 49152:
                lower -= 16384
                upper -= 16384
                self.deferred += 1
            else:
                break
            lower = lower * 2 & 65535
            upper = (upper * 2 + 1) & 65535
        self.lower, self.upper = lower, upper

    def finish(self):
        self.deferred += 1
        self.emit(int(self.lower >= 16384))
        self.bits.extend([0] * 16)
        for offset, values in reversed(self.extras):
            self.bits[offset:offset] = values
        self.bits.extend([0] * (-len(self.bits) % 8))
        return bytes(sum(bit << (7 - index) for index, bit in enumerate(self.bits[pos:pos+8]))
                     for pos in range(0, len(self.bits), 8))


def boundary():
    selector = Distribution(7)
    letters = Distribution(64)
    lengths = Distribution(27)
    positions = Distribution(20)
    first, last = Frame(), Frame()
    for value in b'abcd':
        first.write(selector, 1)
        first.write(letters, value % 64)
    for _ in range(126):
        first.write(selector, 6)
        first.write(lengths, 26)
        first.write(positions, 3)
    for _ in range(130):
        first.write(selector, 1)
        first.write(letters, 37)
    last.write(selector, 6)
    last.write(lengths, 26)
    last.write(positions, 19)
    last.insert(255, 8)
    last.write(selector, 6)
    last.write(lengths, 6)
    last.insert(1, 1)
    last.write(positions, 2)
    last.write(selector, 1)
    last.write(letters, 58)
    chunks = [first.finish(), last.finish()]
    original = (b'abcd' * 8192)[:32638] + b'e' * 130 + b'abcd' * 64 + b'abc' * 5 + b'z'
    return original, chunks


def save(directory, kind, bits, output, chunks):
    records = bytearray()
    for index, packed in enumerate(chunks):
        size = min(32768, len(output) - index * 32768)
        records.extend(struct.pack('<IHH', 0, len(packed), size) + packed)
    entry = struct.pack('<II4H', len(output), 0, 0, 0, 0, 0) + b'data.bin\0'
    first = 44 + len(entry)
    header = struct.pack('<4s5I2B5H', b'MSCF', 0, first + len(records), 0, 44, 0, 3, 1, 1, 1, 0, 0, 0)
    folder = struct.pack('<IHH', first, len(chunks), bits * 256 + 0x72)
    path = directory / f'{kind}-{bits}.cab'
    path.write_bytes(header + folder + entry + records)
    if subprocess.check_output(['7zz', 'x', '-so', path]) != output:
        raise ValueError(path)
    if kind == 'skew' or kind == 'random' or bits == 18:
        if subprocess.check_output(['cabextract', '-p', path]) != output:
            raise ValueError(path)
    print(path, len(records), len(output))


def generate(directory, kind, bits, count=4):
    generator = random.Random(20261215)
    selector = Distribution(7)
    literals = [Distribution(64) for _ in range(4)]
    lengths = Distribution(27)
    positions = [Distribution(min(maximum, 2 * bits)) for maximum in [24, 36, 42]]
    output = bytearray()
    chunks = []
    for number in range(count):
        frame = Frame()
        end = 32768 * (number + 1)
        while len(output) < end:
            if kind == 'matches' and len(output) >= 4 and end - len(output) >= 10 and generator.randrange(4):
                length = generator.choice([3, 4, 5, 6, 7, 8, 9, 10, 259])
                if length > end - len(output):
                    length = 10
                distance = generator.randint(1, 4)
                tag = min(6, length + 1)
                frame.write(selector, tag)
                if tag == 6:
                    frame.write(lengths, 26 if length == 259 else length - 5)
                frame.write(positions[tag - 4], distance - 1)
                for _ in range(length):
                    output.append(output[-distance])
            else:
                value = generator.randrange(256) if kind == 'random' else generator.choice(b'aaaabbbbccde QR')
                frame.write(selector, value // 64)
                frame.write(literals[value // 64], value % 64)
                output.append(value)
        chunks.append(frame.finish())
    save(directory, kind, bits, output, chunks)


if __name__ == '__main__':
    destination = Path(sys.argv[1]) / 'quantum'
    destination.mkdir(exist_ok=True)
    save(destination, 'boundary', 10, *boundary())
    for kind in ['matches', 'random', 'skew']:
        for bits in [10, 18]:
            generate(destination, kind, bits)
