#!/usr/bin/env python3
"""Measure the production compressed-tar stream without retaining a whole input."""

import bz2
import hashlib
import lzma
import pathlib
import subprocess
import tarfile
import tempfile

from benchmark_lha_memory import build_driver, check_peak, measure, parse_arguments, write_payload


def check_payload(archive, kind, size, input_digest):
    """Compare the only member with the input. tar.bz2 is a series of bzip2 streams, and tarfile's "r|*" stops after one."""
    with {"xz": lzma, "bz2": bz2}[kind].open(archive) as stream, tarfile.open(fileobj=stream, mode="r|") as tar:
        member = tar.next()
        assert member.name == "payload.bin" and member.size == size * 1_024 * 1_024
        digest = hashlib.sha256()
        with tar.extractfile(member) as contents:
            while block := contents.read(262_144):
                digest.update(block)
        assert digest.hexdigest() == input_digest
        assert tar.next() is None


def main():
    args = parse_arguments(__doc__)
    with tempfile.TemporaryDirectory(prefix="kaitofinder-tar-benchmark-") as temporary:
        root = pathlib.Path(temporary)
        binary = build_driver(args.writer.resolve(), root)
        payload = root / "payload.bin"
        print("format,input_bytes,pattern,seconds,peak_rss_bytes,archive_bytes,input_sha256", flush=True)
        for kind in ["xz", "bz2"]:
            for pattern in ["repeat", "random"]:
                for size in args.sizes:
                    input_digest = write_payload(payload, size, pattern)
                    archive = root / f"{pattern}-{size}.tar.{kind}"
                    row = measure(binary, kind, payload, archive)
                    print(f"{kind},{size << 20},{pattern},{row},{input_digest}", flush=True)
                    check_peak(kind, row, args.max_rss_mib)
                    check_payload(archive, kind, size, input_digest)
                    subprocess.run(["/opt/homebrew/bin/7zz", "t", str(archive)], check=True,
                                   stdout=subprocess.DEVNULL)
                    archive.unlink()


if __name__ == "__main__":
    main()
