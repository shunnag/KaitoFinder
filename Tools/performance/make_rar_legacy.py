import argparse
import base64
import runpy
import struct
import subprocess
import zlib
from pathlib import Path


def emit(directory, name, archive, expected=None):
    path = directory / (name + '.rar')
    with path.open('xb') as output:
        output.write(archive)
    decoded = subprocess.check_output(['unrar', 'p', '-inul', '-p-', str(path)])
    if expected is not None and decoded != expected:
        raise ValueError(name)
    with path.with_suffix('.bin').open('xb') as output:
        output.write(decoded)
    print(name, len(archive), len(decoded), flush=True)


def rar15(helpers, data):
    encoder = helpers['Encoder']()
    encoder.start_file()
    plain = bytearray(data[:8])
    encoder.literals(plain)
    for index in range(16384):
        distance = min(1 + index % 256, len(plain))
        length = 2 + index % 4
        encoder.short_match(distance, length)
        for _ in range(length):
            plain.append(plain[-distance])
        start = 8 + index * 6
        encoder.literals(data[start:start + 6])
        plain.extend(data[start:start + 6])
    return helpers['archive']([(b'test.bin', plain, encoder.finish_file())]), plain


def table(count):
    width = (count - 1).bit_length()
    short = (1 << width) - count
    return [(index, width - 1) if index < short else (index + short, width) for index in range(count)]


def put_tables(bits, channels=None, long_codes=False):
    if channels:
        bits.put(8 + channels - 1, 4)
        tables = [table(257)] * channels
    else:
        bits.put(0, 2)
        tables = [table(298), table(48), table(28)]
        if long_codes:
            tables[0] = [((1 << width) - 2, width) for width in range(1, 7)]
            tables[0].extend(((63 << 8) + index, 14) for index in range(220))
            tables[0].extend(((1 << 15) - 72 + index, 15) for index in range(72))
    levels = table(19)
    for _, width in levels:
        bits.put(width, 4)
    for codes in tables:
        for _, width in codes:
            bits.put(*levels[width])
    return tables


def rar20(helpers, data, channels=None, match=False, long_codes=False, transition=False):
    bits = helpers['Bits']()
    tables = put_tables(bits, channels, long_codes)
    plain = bytearray()
    if channels:
        predictors = [Predictor() for _ in range(channels)]
        delta = 0
        for index, value in enumerate(data):
            if transition and index == 1023:
                bits.put(*tables[0][256])
                tables = put_tables(bits)
                bits.put(*tables[0][270])
                bits.put(*tables[1][0])
                plain.extend([plain[-1]] * 3)
                bits.put(*tables[0][269])
                channels = 1
                tables = put_tables(bits, channels)
            predictor = predictors[index % channels]
            symbol, delta = predictor.encode(value, delta)
            bits.put(*tables[0][symbol])
            plain.append(value)
    else:
        for index, value in enumerate(data):
            bits.put(*tables[0][value])
            plain.append(value)
            if match and index % 8 == 7:
                slot = index // 8 % 28
                length = slot if slot < 8 else (4 + slot % 4) << (slot // 4 - 1)
                bits.put(*tables[0][270 + slot])
                if slot >= 8:
                    bits.put(0, slot // 4 - 1)
                position = min((index // 8) % 40, 2 * (len(plain).bit_length() - 1))
                if position >= 34:
                    distance = 1 + ((position - 32) << 16)
                else:
                    distance = 1 + (position if position < 4 else (2 + position % 2) << (position // 2 - 1))
                if distance > len(plain):
                    position, distance = 0, 1
                bits.put(*tables[1][position])
                if position >= 4:
                    bits.put(0, min(16, position // 2 - 1))
                length += 3 + (distance >= 8192) + (distance >= 262144)
                for _ in range(length):
                    plain.append(plain[-distance])
    packed = bits.finish()
    header = helpers['header']
    fields = struct.pack('<IIBIIBBHI', len(packed), len(plain), 2, zlib.crc32(plain), 0, 20, 0x35, 8, 0x20)
    archive = b'Rar!\x1A\x07\x00' + header(0x73, 0, bytes(6)) + header(0x74, 0x8080, fields + b'test.bin') + packed
    return archive, plain


def signed(value):
    return (value + 128) % 256 - 128


def real15(directory, source):
    for name, indices in [('audio_win_names_unpack15', (0,)), ('doc_154_best', (3, 9, 11))]:
        data = (source / (name + '.rar')).read_bytes()
        if data[9:14] != b'\x73\x00\x00\x0d\x00':
            raise ValueError('expected a non-solid main header')
        start = 20
        for index in range(max(indices) + 1):
            kind, flags, header, packed = struct.unpack_from('<BHHI', data, start + 2)
            end = start + header + packed
            if kind != 0x74 or flags != 0x8000 or data[start + 24] != 15 or end > len(data):
                raise ValueError('expected unpack 15 member')
            if index in indices:
                emit(directory, f'real-{index}-15', data[:20] + data[start:end])
            start = end


class Predictor:
    def __init__(self):
        self.weights = [0] * 5
        self.history = [0] * 5
        self.score = [0] * 11
        self.count = 0

    def encode(self, value, channel_delta):
        deltas = [signed(now - previous) for now, previous in zip(self.history, self.history[1:])]
        features = [deltas[0], *(now - previous for now, previous in zip(deltas, deltas[1:])), channel_delta]
        prediction = self.history[0] + sum(weight * item for weight, item in zip(self.weights, features)) // 8
        symbol = (prediction - value) % 256
        differences = [0] + [term for item in features for term in (item, -item)]
        for index, term in enumerate(differences):
            self.score[index] += abs(8 * signed(symbol) - term)
        self.count += 1
        if self.count % 32 == 0:
            winner = self.score.index(min(self.score))
            if winner:
                slot = (winner - 1) // 2
                self.weights[slot] = min(16, max(-17, self.weights[slot] + (1 if winner % 2 == 0 else -1)))
            self.score = [0] * 11
        self.history = [value, *self.history[:4]]
        return symbol, signed(value - self.history[1])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('package', type=Path)
    parser.add_argument('corpora', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--real15', type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=False)
    helpers = runpy.run_path(str(args.package / 'Scripts/fixtures/make-rar15.py'))
    if args.real15:
        real15(args.output, args.real15)
    for name in ('audio', 'biglz', 'autorej'):
        path = args.package / 'Tests/Fixtures/rar20' / (name + '.rar.b64')
        emit(args.output, name, base64.b64decode(path.read_bytes()))
    for name in ('mixed', 'random', 'source'):
        data = (args.corpora / (name + '.bin')).read_bytes()
        if len(data) != 1 << 20:
            raise ValueError('1 MiB input required')
        emit(args.output, name + '-15', *rar15(helpers, data))
        if name == 'random':
            emit(args.output, 'literal-20', *rar20(helpers, data))
            emit(args.output, 'match-20', *rar20(helpers, data[:262144], match=True))
            for channels in range(1, 5):
                emit(args.output, f'audio{channels}-20', *rar20(helpers, data[:131072], channels=channels))
            emit(args.output, 'long-20', *rar20(helpers, data[:131072], long_codes=True))
            emit(args.output, 'switch-20', *rar20(helpers, data[:4096], channels=4, transition=True))


if __name__ == '__main__':
    main()
