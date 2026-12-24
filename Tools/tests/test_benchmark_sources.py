"""計測の道具が読むソースと module map が、いまの checkout にあることを確かめる。計測とビルドはしない。"""
import bz2
import contextlib
import hashlib
import importlib
import io
import lzma
import pathlib
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch


ROOT = pathlib.Path(__file__).resolve().parents[2]
with patch.object(sys, 'path', [str(ROOT / 'Tools'), *sys.path]):
    conflict = importlib.import_module('benchmark_conflict_paths')
    lha = importlib.import_module('benchmark_lha_memory')
    tar = importlib.import_module('benchmark_tar_memory')


class BenchmarkSourceTests(unittest.TestCase):
    def test_conflict_benchmark_compiles_existing_sources(self):
        commands = []

        def record(command, **_):
            commands.append(command)
            for argument in command:
                if argument.endswith('.swift'):
                    self.assertTrue(pathlib.Path(argument).is_file(), argument)

        with patch.object(conflict.subprocess, 'run', side_effect=record), \
                patch.object(sys, 'argv', ['benchmark_conflict_paths.py']), contextlib.redirect_stdout(io.StringIO()):
            conflict.main()
        self.assertEqual(commands[0][0], 'swiftc')

    def test_memory_benchmarks_link_the_sibling_packages(self):
        with patch.object(sys, 'argv', ['benchmark_lha_memory.py']):
            writer = lha.parse_arguments('').writer
        self.assertEqual(writer, ROOT.parent / 'GyoshukuKit')
        self.assertIs(tar.build_driver, lha.build_driver)
        if not (writer / 'Package.swift').is_file():
            self.skipTest('隣に GyoshukuKit の checkout がありません')
        self.assertTrue(lha.writer_sources(writer))
        for path in lha.module_maps(writer):
            self.assertTrue(path.is_file(), path)

        commands = []

        def record(command, **_):
            commands.append(command)
            return unittest.mock.Mock(stdout='/products\n')

        with tempfile.TemporaryDirectory(prefix='kaito-benchmark-sources-') as temporary, \
                patch.object(lha.subprocess, 'run', side_effect=record), contextlib.redirect_stdout(io.StringIO()):
            lha.build_driver(writer, pathlib.Path(temporary))
        self.assertEqual([command[0] for command in commands], ['swift', 'swift', 'swiftc'])
        includes = [value for option, value in zip(commands[-1], commands[-1][1:]) if option == '-I']
        self.assertEqual(includes, ['/products', *(str(path.parent) for path in lha.module_maps(writer))])

    def test_tar_benchmark_reads_every_compressed_stream(self):
        contents, plain = b'A' * (1 << 20), io.BytesIO()
        with tarfile.open(fileobj=plain, mode='w') as archive:
            member = tarfile.TarInfo('payload.bin')
            member.size = len(contents)
            archive.addfile(member, io.BytesIO(contents))
        halves = [plain.getvalue()[:1 << 19], plain.getvalue()[1 << 19:]]
        digest = hashlib.sha256(contents).hexdigest()
        with tempfile.TemporaryDirectory(prefix='kaito-benchmark-sources-') as temporary:
            for kind, codec in [('xz', lzma), ('bz2', bz2)]:
                with self.subTest(kind):
                    path = pathlib.Path(temporary, 'payload.tar.' + kind)
                    path.write_bytes(b''.join(map(codec.compress, halves)))
                    tar.check_payload(path, kind, 1, digest)
                    with self.assertRaises(AssertionError):
                        tar.check_payload(path, kind, 1, hashlib.sha256(b'').hexdigest())


if __name__ == '__main__':
    unittest.main()
