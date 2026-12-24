#!/usr/bin/env python3
"""Measure the sibling GyoshukuKit's LHA writer without retaining a whole input in the driver."""

import argparse
import hashlib
import os
import pathlib
import random
import subprocess
import sys
import tempfile


# The input is read from disk, so the peak RSS is what the writer itself keeps. One thread keeps that figure
# independent of the core count of the machine.
DRIVER = r'''
private import Darwin
import Foundation
import GyoshukuKit
@main struct Benchmark {
    static func main() throws {
        let formats: [String: ArchiveFormat] = ["lha": .lha, "xz": .tarXZ, "bz2": .tarBzip2]
        let format = formats[CommandLine.arguments[1]]!
        let payload = URL(fileURLWithPath: CommandLine.arguments[2])
        let url = URL(fileURLWithPath: CommandLine.arguments[3])
        var options = WriterOptions()
        options.compressionThreads = 1
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let writer = try ArchiveWriter.create(url: url, format: format, options: options)
        try writer.add(contentsOf: payload, as: "payload.bin")
        try writer.finish()
        let seconds = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1e9
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw CocoaError(.fileReadUnknown) }
        let packed = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! NSNumber
        print("\(seconds),\(usage.ru_maxrss),\(packed)")
    }
}
'''


def parse_arguments(description):
    repository = pathlib.Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--writer", type=pathlib.Path, default=repository.parent / "GyoshukuKit")
    parser.add_argument("--sizes", type=int, nargs="+", default=[16, 64, 256], help="Input sizes in MiB")
    parser.add_argument("--max-rss-mib", type=int, help="Fail if any measured process exceeds this peak RSS")
    args = parser.parse_args()
    if any(size <= 0 or size > 512 for size in args.sizes):
        parser.error("Use sizes between 1 and 512 MiB.")
    if args.max_rss_mib is not None and args.max_rss_mib <= 0:
        parser.error("The peak RSS bound must be positive.")
    return args


def writer_sources(writer):
    return sorted((writer / "Sources/GyoshukuKit").rglob("*.swift"))


def module_maps(writer):
    """The C modules that the built Swift modules import. KaitoKit is the sibling that GyoshukuKit builds against."""
    return [writer.parent / "KaitoKit/Sources/CBzip2/module.modulemap",
            writer / "Sources/CGyoshukuBzip2/module.modulemap"]


def build_driver(writer, root):
    """Link the driver with the release build of the package, as Tools/performance/build-probe.sh does."""
    print("source SHA256:", hashlib.sha256(b"".join(path.read_bytes() for path in writer_sources(writer))).hexdigest(),
          flush=True)
    package = ["swift", "build", "--package-path", str(writer), "-c", "release"]
    subprocess.run([*package, "--target", "GyoshukuKit"], check=True, stdout=sys.stderr)
    products = pathlib.Path(subprocess.run([*package, "--show-bin-path"], check=True, stdout=subprocess.PIPE,
                                           text=True).stdout.strip())
    swift = root / "Benchmark.swift"
    swift.write_text(DRIVER)
    binary = root / "benchmark"
    includes = [option for path in [products, *(path.parent for path in module_maps(writer))] for option in ("-I", str(path))]
    subprocess.run(["swiftc", "-O", "-swift-version", "6", "-target", "arm64-apple-macosx26.0", "-parse-as-library",
                    "-module-cache-path", str(root / "cache"), *includes, str(swift),
                    str(products / "KaitoKit.o"), str(products / "GyoshukuKit.o"), "-lz", "-lbz2", "-o", str(binary)],
                   check=True)
    return binary


def write_payload(path, size, pattern):
    """Write size MiB in small pieces and return their SHA-256."""
    generator, digest = random.Random(0x4c48_4120_2026), hashlib.sha256()
    with path.open("wb") as file:
        for _ in range(size):
            block = generator.randbytes(1 << 20) if pattern == "random" else b"A" * (1 << 20)
            digest.update(block)
            file.write(block)
    os.utime(path, (1_700_000_000, 1_700_000_000))
    return digest.hexdigest()


def measure(binary, kind, payload, archive):
    """Write one archive in its own process and return "seconds,peak RSS,archive size"."""
    return subprocess.run([str(binary), kind, str(payload), str(archive)], check=True, stdout=subprocess.PIPE,
                          text=True).stdout.strip()


def check_peak(name, row, max_rss_mib):
    peak = int(row.split(",")[1])
    if max_rss_mib is not None and peak > max_rss_mib * 1_024 * 1_024:
        raise RuntimeError(f"{name} peak RSS {peak} bytes exceeds {max_rss_mib} MiB")


def main():
    args = parse_arguments(__doc__)
    with tempfile.TemporaryDirectory(prefix="kaitofinder-lha-benchmark-") as temporary:
        root = pathlib.Path(temporary)
        binary = build_driver(args.writer.resolve(), root)
        payload = root / "payload.bin"
        print("input_bytes,pattern,seconds,peak_rss_bytes,archive_bytes", flush=True)
        for pattern in ["repeat", "random"]:
            for size in args.sizes:
                write_payload(payload, size, pattern)
                archive = root / f"{pattern}-{size}.lzh"
                row = measure(binary, "lha", payload, archive)
                print(f"{size << 20},{pattern},{row}", flush=True)
                check_peak("LHA", row, args.max_rss_mib)
                subprocess.run(["/opt/homebrew/bin/lha", "t", str(archive)], check=True,
                               stdout=subprocess.DEVNULL)
                archive.unlink()


if __name__ == "__main__":
    main()
