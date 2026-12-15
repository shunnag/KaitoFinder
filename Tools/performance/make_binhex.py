import base64
import binascii
from pathlib import Path
import struct
import sys


def checksum(data):
    return struct.pack(">H", binascii.crc_hqx(data, 0))


def escaped(data):
    return data.replace(b"\x90", b"\x90\0")


def archive(data, runs):
    header = b"\x01A" + bytes(11) + struct.pack(">II", len(data), 0)
    transport = escaped(header + checksum(header)) + runs + escaped(checksum(data)) + bytes(2)
    digits = b'!"#$%&\'()*+,-012345689@ABCDEFGHIJKLMNPQRSTUVXYZ[`abcdefhijklmpqr'
    source = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    encoded = base64.b64encode(transport).rstrip(b"=").translate(bytes.maketrans(source, digits))
    lines = (encoded[start:start + 64] for start in range(0, len(encoded), 64))
    return b"(This file must be converted with BinHex 4.0)\r\n\r\n:" + b"\r\n".join(lines) + b":\r\n"


def main(root):
    directory = root / "binhex"
    directory.mkdir(exist_ok=True)
    literals = bytes(range(256)) * 16384
    repeats = b"A" * (255 * 16384)
    for name, data, runs in [("literals", literals, escaped(literals)),
                             ("repeat", repeats, b"A\x90\xff" * 16384)]:
        (directory / (name + ".hqx")).write_bytes(archive(data, runs))


if __name__ == "__main__":
    main(Path(sys.argv[1]))
