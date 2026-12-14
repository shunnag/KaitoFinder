import importlib.util
import sys
from pathlib import Path

from compare import payload


def load_encoder(package):
    spec = importlib.util.spec_from_file_location("encoder", package / "Tests/Fixtures/wim/generate.py")
    encoder = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(encoder)
    original = encoder.huffman_lengths

    def complete_tree(freqs, limit):
        lengths = original(freqs, limit)
        if lengths.count(0) == len(lengths) - 1:
            lengths[lengths.index(1) ^ 1] = 1
        return lengths

    encoder.huffman_lengths = complete_tree
    return encoder


def main(root):
    encoder = load_encoder(root / "KaitoKit")
    destination = root / "wim-blocks"
    destination.mkdir()
    size = 1 << 20
    samples = {kind: bytes(payload(kind, size)) for kind in ("mixed", "words", "random", "repeat")}
    samples["source"] = (root / "kaito-sources.tar").read_bytes()[:size]
    samples["literal"] = bytes(value & 127 for value in samples["random"])
    samples["run03"] = (b"abc" * size)[:size]
    samples["e8"] = (b"\xe8\x04\0\0\0\x90\x55" * size)[:size]
    for name, data in samples.items():
        chunk = data[:32768]
        (destination / f"{name}.bin").write_bytes(chunk)
        (destination / f"{name}.xpress").write_bytes(encoder.xpress_compress(chunk))
        (destination / f"{name}.lzx").write_bytes(encoder.lzx_compress_chunk(chunk, 1))
        (destination / f"{name}.raw").write_bytes(encoder.lzx_compress_chunk(chunk, 1, len(chunk)))
        if name not in ("mixed", "words", "source", "literal"):
            continue
        (destination / f"{name}.aligned").write_bytes(encoder.lzx_compress_chunk(chunk, 2))
        files = {"payload.bin": data}
        for method in ("xpress", "lzx"):
            path = destination / f"{name}-{method}.wim"
            path.write_bytes(encoder.build_wim([(encoder.nest(files), {})], method, chunk_size=len(chunk)))
            encoder.verify_with_7zz(path, files)


if __name__ == "__main__":
    main(Path(sys.argv[1]))
