#!/usr/bin/env python3
"""Refuse a YukiZygisk kernel module that this exact kernel would not accept.

The modules Kleaf built together with the kernel image are the reference. A
mismatch caught here costs a log line; the same mismatch on the tablet is a
module that fails to load, or loads with the wrong structure layout.
"""
import argparse
import os
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

MAGIC = b'~Module signature appended~\n'


class Module:
    """The parts of a little-endian ELF64 relocatable that matter for loading."""

    def __init__(self, path):
        self.path, self.data = Path(path), Path(path).read_bytes()
        d = self.data
        if len(d) < 64 or d[:6] != b'\x7fELF\x02\x01':
            raise ValueError(f'{self.path.name}: not a 64-bit little-endian ELF file')
        shoff = struct.unpack_from('<Q', d, 40)[0]
        entsize, count, names = struct.unpack_from('<HHH', d, 58)
        rows = [struct.unpack_from('<IIQQQQIIQQ', d, shoff + i * entsize) for i in range(count)]
        self.rows = rows
        self.sections = {self._string(rows[names], r[0]): r for r in rows}

    def _string(self, row, offset):
        start = row[4] + offset
        return self.data[start:self.data.index(b'\0', start)].decode()

    def section(self, name):
        row = self.sections.get(name)
        return self.data[row[4]:row[4] + row[5]] if row else b''

    def symbols(self):
        row = self.sections['.symtab']
        for offset in range(row[4], row[4] + row[5], 24):
            name, _info, _other, index = struct.unpack_from('<IBBH', self.data, offset)
            yield self._string(self.rows[row[6]], name) if name else '', index

    def imports(self):
        return {name for name, index in self.symbols() if name and index == 0}

    def vermagic(self):
        for item in self.section('.modinfo').split(b'\0'):
            if item.startswith(b'vermagic='):
                return item[9:].decode().strip()
        raise ValueError(f'{self.path.name}: no vermagic')

    def versions(self):
        data = self.section('__versions')
        return {data[i + 8:i + 64].split(b'\0', 1)[0].decode(): struct.unpack_from('<Q', data, i)[0]
                for i in range(0, len(data) - 63, 64)}

    def layout(self):
        """Size of struct module, and where its init/exit pointers were placed."""
        names = [name for name, _ in self.symbols()]
        relocations, found = self.section('.rela.gnu.linkonce.this_module'), {}
        for offset in range(0, len(relocations) - 23, 24):
            where, info = struct.unpack_from('<QQ', relocations, offset)
            found[names[info >> 32]] = where
        return len(self.section('.gnu.linkonce.this_module')), {
            key: found[key] for key in ('init_module', 'cleanup_module') if key in found}


def read_symvers(path):
    exports = {}
    for line in Path(path).read_text().splitlines():
        fields = line.split('\t')
        if len(fields) >= 4 and fields[2] == 'vmlinux':
            exports[fields[1]] = int(fields[0], 16)
    return exports


def references(dist):
    modules = [Module(p) for p in sorted(Path(dist).glob('*.ko'))]
    if not modules:
        raise ValueError(f'No reference modules in {dist}')
    return modules


def symvers_problem(exports, modules):
    """Return why this symvers file is not the one these modules were built with."""
    if 'module_layout' not in exports:
        return 'module_layout is not exported'
    checked = 0
    for module in modules:
        for name, crc in module.versions().items():
            if name in exports:
                checked += 1
                if exports[name] != crc:
                    return f'{name} differs from {module.path.name}'
    return None if checked else 'shares no symbols with the built modules'


def pick_symvers(args):
    modules = references(args.dist)
    for line in Path(args.candidates).read_text().splitlines():
        problem = symvers_problem(read_symvers(line), modules)
        print(f'symvers {line}: {problem or "matches the built modules"}', file=sys.stderr)
        if not problem:
            print(line)
            return
    raise ValueError('No symvers file matches the modules built for this kernel')


def der_certificate(pem):
    result = subprocess.run(['openssl', 'x509', '-in', str(pem), '-outform', 'DER'], capture_output=True)
    return result.stdout if result.returncode == 0 else b''


def pick_key(args):
    image = Path(args.image).read_bytes()
    for line in Path(args.candidates).read_text().splitlines():
        certificate = der_certificate(line)
        trusted = bool(certificate) and certificate in image
        print(f'module key {line}: {"trusted by" if trusted else "not inside"} this kernel image', file=sys.stderr)
        if trusted:
            Path(args.certificate).write_bytes(certificate)
            print(line)
            return
    raise ValueError('No module signing key on disk matches a certificate inside this kernel image')


def embedded_certificates(image):
    found = []
    for match in re.finditer(b'\x30\x82', image):
        size = int.from_bytes(image[match.start() + 2:match.start() + 4], 'big') + 4
        if 500 <= size <= 10000:
            result = subprocess.run(['openssl', 'x509', '-inform', 'DER', '-outform', 'PEM'],
                                    input=image[match.start():match.start() + size], capture_output=True)
            if result.returncode == 0:
                found.append(result.stdout)
    if not found:
        raise ValueError('No certificates found inside the kernel image')
    return b''.join(found)


def verify_signature(module, image):
    data = module.data
    if not data.endswith(MAGIC):
        raise ValueError('module is not signed')
    end = len(data) - len(MAGIC)
    header = data[end - 12:end]
    start = end - 12 - int.from_bytes(header[8:12], 'big')
    if header[2] != 2 or start <= 0:
        raise ValueError('unsupported module signature')
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / 'signature').write_bytes(data[start:end - 12])
        (root / 'content').write_bytes(data[:start])
        (root / 'certificates').write_bytes(embedded_certificates(image))
        result = subprocess.run(['openssl', 'cms', '-verify', '-binary', '-inform', 'DER',
                                 '-in', root / 'signature', '-content', root / 'content',
                                 '-certfile', root / 'certificates', '-nointern', '-noverify',
                                 '-out', os.devnull], capture_output=True, text=True)
    if result.returncode:
        raise ValueError('signature was not made by a key inside this kernel: ' + result.stderr.strip())


def check(args):
    modules, yuki = references(args.dist), Module(args.module)
    expected = {m.vermagic() for m in modules}
    if len(expected) != 1:
        raise ValueError(f'Reference modules disagree on vermagic: {sorted(expected)}')
    if yuki.vermagic() != next(iter(expected)):
        raise ValueError(f'vermagic differs\n  kernel: {next(iter(expected))}\n  yuki:   {yuki.vermagic()}')
    size, places = yuki.layout()
    if set(places) != {'init_module', 'cleanup_module'}:
        raise ValueError('module has no init or exit function')
    for module in modules:
        other_size, other = module.layout()
        if other_size != size or any(places[key] != value for key, value in other.items()):
            raise ValueError(f'struct module layout differs from {module.path.name}')
    exports, versions = read_symvers(args.symvers), yuki.versions()
    missing = sorted(n for n in yuki.imports() if n not in exports)
    if missing:
        raise ValueError('kernel does not export: ' + ' '.join(missing))
    wrong = sorted(n for n in yuki.imports() | {'module_layout'} if versions.get(n) != exports[n])
    if wrong:
        raise ValueError('symbol versions differ: ' + ' '.join(wrong))
    verify_signature(yuki, Path(args.image).read_bytes())
    print(f'vermagic: {yuki.vermagic()}')
    print(f'Checked against {len(modules)} kernel modules: same vermagic, same struct module layout, '
          f'{len(yuki.imports())} imports exported with matching versions, signature trusted by this kernel')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    command = commands.add_parser('pick-symvers')
    command.add_argument('--dist', required=True)
    command.add_argument('--candidates', required=True)
    command.set_defaults(run=pick_symvers)
    command = commands.add_parser('pick-key')
    command.add_argument('--image', required=True)
    command.add_argument('--candidates', required=True)
    command.add_argument('--certificate', required=True)
    command.set_defaults(run=pick_key)
    command = commands.add_parser('check')
    for name in ('--dist', '--image', '--symvers', '--module'):
        command.add_argument(name, required=True)
    command.set_defaults(run=check)
    args = parser.parse_args()
    try:
        args.run(args)
    except (ValueError, KeyError, OSError, struct.error) as error:
        raise SystemExit(f'YukiZygisk check failed: {error}')


if __name__ == '__main__':
    main()
