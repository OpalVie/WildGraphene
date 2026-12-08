#!/usr/bin/env python3
"""Embed verified Custota release files in tangorpro ext4 images before signing."""
import argparse
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
import zipfile

APP = 'com.chiller3.custota'
APK = f'system/priv-app/{APP}/app-release.apk'
FILES = [
    APK,
    f'system/etc/sysconfig/config-{APP}.xml',
    f'system/etc/permissions/privapp-permissions-{APP}.xml',
]


def run(*args, cwd=None):
    subprocess.run(args, cwd=cwd, check=True)


def add_entry(metadata, path, kind, mode):
    # Newly introduced paths all live under /system and carry system_file.
    with metadata.open('a') as stream:
        stream.write(f'\n[[entries]]\npath = "/{path}"\nfile_type = "{kind}"\n'
                     f'file_mode = "{mode}"\nuid = 0\ngid = 0\n'
                     "[entries.xattrs]\n\"security.selinux\" = 'u:object_r:system_file:s0\\0'\n")


def modify_system(tree, metadata, archive):
    existing = {e['path'] for e in tomllib.loads(metadata.read_text())['entries']}
    directory = Path(APK).parent
    for item in [directory, *map(Path, FILES)]:
        if '/' + str(item) in existing:
            raise ValueError(f'Custota path already in upstream image: {item}')
    (tree / directory).mkdir()
    add_entry(metadata, directory, 'Directory', '755')
    for name in FILES:
        (tree / name).write_bytes(archive.read(name))
        add_entry(metadata, name, 'RegularFile', '644')
    contexts = tree / 'system/etc/selinux/plat_seapp_contexts'
    rule = archive.read('plat_seapp_contexts').strip()
    if rule in contexts.read_bytes().splitlines():
        raise ValueError('Custota already has a platform seapp rule')
    with contexts.open('ab') as stream:
        stream.write(b'\n' + rule + b'\n')
    # update_engine uses the system TLS store on this Android release.
    if not any((tree / 'system/etc/security/cacerts').glob('*.0')):
        raise ValueError('No TLS CA certificates for update_engine')


def prepare(part, original, output, work, archive):
    with tempfile.TemporaryDirectory(dir=work, prefix=part+'-') as tmp:
        root = Path(tmp)
        raw = root / 'raw.img'
        tree = root / 'fs_tree'
        run('avbroot', 'avb', 'unpack', '-q', '-i', original / (part+'.img'), cwd=root)
        run('afsr', 'unpack', '-i', raw, cwd=root)
        raw.unlink()
        if part == 'system':
            modify_system(tree, root / 'fs_metadata.toml', archive)
        else:
            policy = tree / 'etc/selinux/precompiled_sepolicy'
            patcher = root / 'custota-selinux'
            patcher.write_bytes(archive.read('custota-selinux.x86_64'))
            patcher.chmod(0o700)
            patched = root / 'patched.policy'
            run(patcher, '-s', policy, '-t', patched)
            if not patched.stat().st_size or patched.read_bytes() == policy.read_bytes():
                raise ValueError('Custota policy patch did not produce a modified policy')
            shutil.copyfile(patched, policy)
        run('afsr', 'pack', '-o', raw, cwd=root)
        run('e2fsck', '-fn', raw)
        if part == 'system':
            for name in FILES:
                extracted = root / 'verify-file'
                run('debugfs', '-R', f'dump /{name} {extracted}', raw)
                if extracted.read_bytes() != archive.read(name):
                    raise ValueError(f'Packed file mismatch: {name}')
                extracted.unlink()
        image = output / (part+'.img')
        run('avbroot', 'avb', 'pack', '-q', '--recompute-size', '-o', image, cwd=root)
        run('avbroot', 'avb', 'verify', '-i', image)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    for name in ['original', 'output', 'work', 'module']:
        parser.add_argument('--'+name, type=Path, required=True)
    args = parser.parse_args()
    with zipfile.ZipFile(args.module) as archive:
        for part in ['system', 'vendor']:
            prepare(part, args.original.resolve(), args.output.resolve(),
                    args.work.resolve(), archive)
