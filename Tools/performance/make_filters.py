import pathlib
import subprocess
import sys


directory = pathlib.Path(sys.argv[1]).resolve() / 'filters'
directory.mkdir()
patterns = {
    'x86': bytes.fromhex('90 e8 03 00 00 00 0f 81 f6 ff ff ff e9 00 00 00 00'),
    'arm64': bytes.fromhex('00000094 00000095 00000096 00000097 01000090 020000b0 030000d0 040000f0'),
    'other': bytes.fromhex('10f000f8 000000eb 48000001 40000008 ef000000 97020000 93820200 00000000'),
}
for name, block in patterns.items():
    payload = (block * ((4194304 // len(block)) + 1))[:4194304]
    (directory / (name + '.bin')).write_bytes(payload)

for method in ['BCJ', 'BCJ2', 'ARM64', 'ARM', 'ARMT', 'SPARC', 'PPC', 'IA64', 'RISCV', 'Swap2', 'Swap4']:
    name = {'BCJ': 'x86', 'BCJ2': 'x86', 'ARM64': 'arm64'}.get(method, 'other')
    original = (directory / (name + '.bin')).read_bytes()[:-3]
    (directory / 'input.bin').write_bytes(original)
    archive = method + '.7z'
    options = ['-m0=' + method, '-m1=Copy']
    if method == 'BCJ2':
        options.extend(['-m2=Copy', '-m3=Copy'])
    subprocess.run(['7zz', 'a', '-t7z', '-mhc=off', *options, archive, 'input.bin'],
                   cwd=directory, check=True, stdout=subprocess.DEVNULL)
    description = subprocess.check_output(['7zz', 'l', '-slt', archive], cwd=directory, text=True)
    actual = next(line for line in description.splitlines() if line.startswith('Method = '))
    assert method.upper() in actual.upper().split(), actual
    assert subprocess.check_output(['7zz', 'x', '-so', archive], cwd=directory) == original
    print(archive, actual)
