import argparse
import base64
import csv
import gzip
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile


def word_payload(size):
    words = (b"archive buffer branch byte cache change check chunk code compression context data decoder dictionary "
             b"distance document encoder error file filter format header history index input integer length library "
             b"literal match memory method model normal offset option output parser payload pointer position price "
             b"probability property range reader record reset result size source state stream symbol table target "
             b"test thread tree value window word writer").split()
    result = bytearray()
    state = 0x123456789ABCDEF1
    mask = (1 << 64) - 1
    while len(result) < size:
        for _ in range(12):
            state ^= (state << 13) & mask
            state ^= state >> 7
            state ^= (state << 17) & mask
            result.extend(words[state % len(words)])
            result.append(10 if state & 31 == 0 else 32)
        result.append(10)
    return result[:size]


def payload(kind, size):
    if kind == "words":
        return word_payload(size)
    if kind == "repeat":
        return b"A" * size
    noise = hashlib.shake_256(b"KaitoFinder/codec-v1").digest(size)
    if kind == "random":
        return noise
    result = bytearray()
    while len(result) < size:
        index = len(result)
        for line in range(48):
            number = index // 4096 * 48 + line
            result.extend(f"2026-12-14 host={number % 113:03} file={number:09} bytes={number * 127 % 65536:05} status=ok\n".encode())
        result.extend(noise[index:index + 512])
        result.extend(bytes(4096 - (len(result) - index)))
    return result[:size]


def inputs(args, directory):
    kinds = args.corpus or ([] if args.fixture or args.fixtures or args.input else ["mixed"])
    for kind in [*kinds, *args.input]:
        source = directory / ("payload.bin" if args.files == 1 else "batch")
        if args.files > 1:
            source.mkdir(exist_ok=True)
        content = kind.read_bytes() if isinstance(kind, Path) else payload(kind, args.size)
        for index in range(args.files):
            path = source if args.files == 1 else source / f"payload-{index:08}.bin"
            if args.files == 1:
                path.write_bytes(content)
            else:
                path.write_bytes(index.to_bytes(8, "little")[:len(content)] + content[8:])
            path.chmod(0o644)
            os.utime(path, (1700000000, 1700000000))
        if args.levels:
            listing = "--list-levels" if args.files == 1 else "--list-archive-levels"
        else:
            listing = "--list" if args.files == 1 else "--list-archives"
        for scenario in args.cases or subprocess.check_output([args.probes[0], listing], text=True).splitlines():
            label = kind.name if isinstance(kind, Path) else kind
            yield label, scenario, source
            if args.include_speed:
                yield label, scenario + "-speed", source
    fixtures = args.fixture.copy()
    if args.fixtures:
        manifest = Path(__file__).with_name("fixtures.txt")
        fixtures.extend(args.fixtures / name for name in manifest.read_text().splitlines())
    for fixture in fixtures:
        if fixture.suffix == ".b64":
            source = directory / fixture.stem
            content = base64.b64decode(b"".join(fixture.read_bytes().split()), validate=True)
            if source.suffix == ".gz" and source.stem.endswith((".cfb", ".chm", ".dmg", ".img", ".iso")):
                source = source.with_suffix("")
                content = gzip.decompress(content)
            source.write_bytes(content)
        else:
            source = fixture
        yield fixture.parent.name + "/" + fixture.name, "read", source


def collect(args, scenario, source):
    samples = {probe: [] for probe in args.probes}
    reference = None
    for turn in range(args.rounds):
        for probe in args.probes[::1 if turn % 2 == 0 else -1]:
            lines = subprocess.check_output([probe, scenario, source, str(args.runs + 1), str(args.threads)],
                                            text=True, timeout=args.timeout).splitlines()
            if len(lines) != args.runs + 1:
                raise ValueError("missing observations")
            for index, line in enumerate(lines):
                sample = json.loads(line)
                identity = {key: sample[key] for key in ("format", "methods", "files", "bytes", "sha256")}
                identity["entrySHA256"] = sample.get("entrySHA256")
                if args.require_identical:
                    identity["packedSHA256"] = sample["packedSHA256"]
                if reference is None:
                    reference = identity
                if identity != reference:
                    raise ValueError(f"different decoded content: {probe} {scenario} {identity} != {reference}")
                if index:
                    samples[probe].append(sample)
    return samples


def report(writer, args, label, scenario, source):
    samples = collect(args, scenario, source)
    for probe, rows in samples.items():
        writes = [row["writeNS"] for row in rows if "writeNS" in row]
        opens = [row["openNS"] for row in rows]
        streams = [row["streamNS"] for row in rows]
        reads = [opened + streamed for opened, streamed in zip(opens, streams)]
        sizes = sorted({row["packedBytes"] for row in rows})
        hashes = {row["packedSHA256"] for row in rows}
        first = rows[0]
        writer.writerow([probe.name, args.threads, label, scenario, first["format"], ";".join(first["methods"]),
                         first["files"], first["bytes"], "/".join(map(str, sizes)), first["sha256"],
                         first["packedSHA256"] if len(hashes) == 1 else "varies",
                         int(statistics.median(writes)) if writes else "", int(statistics.median(reads)),
                         *(",".join(map(str, values)) for values in (writes, opens, streams)), first.get("entrySHA256", "")])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("probes", type=Path, nargs="+")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--size", type=int, default=4 << 20)
    parser.add_argument("--files", type=int, default=1, help="number of files of --size bytes for batch writes")
    parser.add_argument("--corpus", action="append", choices=["mixed", "repeat", "random", "words"])
    parser.add_argument("--input", type=Path, action="append", default=[], help="use an entire file as a corpus")
    parser.add_argument("--include-speed", action="store_true", help="also run each writer with prefersSpeed enabled")
    parser.add_argument("--require-identical", action="store_true", help="also require matching packed bytes across all runs")
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument("--case", action="append", dest="cases")
    selection.add_argument("--levels", action="store_true", help="test every supported compression level, including LZMA extreme")
    parser.add_argument("--fixture", type=Path, action="append", default=[])
    parser.add_argument("--fixtures", type=Path, help="KaitoKit Tests/Fixtures root for fixtures.txt")
    parser.add_argument("--rounds", type=int, default=2)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--threads", type=int, default=0)
    parser.add_argument("--timeout", type=int, default=300)
    args = parser.parse_args()
    args.probes = [path.resolve() for path in args.probes]
    if len({path.name for path in args.probes}) != len(args.probes):
        parser.error("use distinct executable names")
    if min(args.rounds, args.runs, args.timeout, args.files) < 1 or min(args.size, args.threads) < 0:
        parser.error("invalid run parameters")
    with tempfile.TemporaryDirectory() as temporary, args.output.open("x", newline="") as results:
        writer = csv.writer(results, delimiter="\t", lineterminator="\n")
        writer.writerow("probe threads input case format methods files bytes packed sha256 packedSHA256 "
                        "writeMedianNS readMedianNS writeNS openNS streamNS entrySHA256".split())
        for label, scenario, source in inputs(args, Path(temporary)):
            print(label, scenario, flush=True)
            report(writer, args, label, scenario, source)
            results.flush()


if __name__ == "__main__":
    main()
