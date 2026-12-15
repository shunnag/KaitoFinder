import argparse
import ctypes
from pathlib import Path

from compare import payload


def crc_entry(value):
    for _ in range(8):
        value = (value >> 1) ^ (0x82F63B78 if value & 1 else 0)
    return value


CRC_TABLE = tuple(map(crc_entry, range(256)))


def masked_crc(data):
    crc = 0xFFFFFFFF
    for byte in data:
        crc = (crc >> 8) ^ CRC_TABLE[(crc ^ byte) & 255]
    crc ^= 0xFFFFFFFF
    return (((crc >> 15) | (crc << 17)) + 0xA282EAD8) & 0xFFFFFFFF


def encode(library, data, block_size):
    output = bytearray(b'\xff\x06\x00\x00sNaPpY')
    buffer = ctypes.create_string_buffer(library.snappy_max_compressed_length(block_size))
    for start in range(0, len(data), block_size):
        chunk = data[start:start + block_size]
        length = ctypes.c_size_t(len(buffer))
        if library.snappy_compress(chunk, len(chunk), buffer, ctypes.byref(length)) != 0:
            raise ValueError('snappy_compress failed')
        stored = length.value >= len(chunk)
        body = chunk if stored else buffer.raw[:length.value]
        output.append(int(stored))
        output.extend((4 + len(body)).to_bytes(3, 'little'))
        output.extend(masked_crc(chunk).to_bytes(4, 'little'))
        output.extend(body)
    return output


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('root', type=Path)
    parser.add_argument('--block-size', type=int, default=65536)
    parser.add_argument('--library', default='/opt/homebrew/opt/snappy/lib/libsnappy.dylib')
    args = parser.parse_args()
    library = ctypes.CDLL(args.library)
    library.snappy_max_compressed_length.argtypes = [ctypes.c_size_t]
    library.snappy_max_compressed_length.restype = ctypes.c_size_t
    library.snappy_compress.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t)]
    library.snappy_compress.restype = ctypes.c_int
    if not 1 <= args.block_size <= 65536:
        parser.error('block size must be in 1...65536')
    directory = args.root / ('snappy' if args.block_size == 65536 else f'snappy-{args.block_size}')
    directory.mkdir()
    size = 4 << 20
    for kind in ('mixed', 'words', 'repeat', 'random', 'run03', 'run08', 'run16', 'source'):
        if kind == 'source':
            data = (args.root / 'kaito-sources.tar').read_bytes()
        elif kind.startswith('run'):
            period = bytes(range(int(kind[3:])))
            data = (period * (size // len(period) + 1))[:size]
        else:
            data = bytes(payload(kind, size))
        (directory / f'{kind}.bin').write_bytes(data)
        (directory / f'{kind}.sz').write_bytes(encode(library, data, args.block_size))


if __name__ == '__main__':
    main()
