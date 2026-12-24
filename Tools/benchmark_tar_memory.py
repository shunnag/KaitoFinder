#!/usr/bin/env python3
"""Measure the production compressed-tar stream without retaining a whole input."""

import hashlib
import pathlib
import subprocess
import tarfile
import tempfile

from benchmark_lha_memory import build_driver, check_peak, measure, parse_arguments, write_payload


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
                    with tarfile.open(archive, "r|*") as tar:
                        member = tar.next()
                        assert member.name == "payload.bin" and member.size == size * 1_024 * 1_024
                        digest = hashlib.sha256()
                        with tar.extractfile(member) as stream:
                            while block := stream.read(262_144):
                                digest.update(block)
                        assert digest.hexdigest() == input_digest
                        assert tar.next() is None
                    subprocess.run(["/opt/homebrew/bin/7zz", "t", str(archive)], check=True,
                                   stdout=subprocess.DEVNULL)
                    archive.unlink()


if __name__ == "__main__":
    main()
