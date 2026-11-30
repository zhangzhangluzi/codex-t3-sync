"""Prepare a clean, compatible sync runtime in an empty staging directory."""

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys


engine = Path(__file__).resolve().parent
application = Path(sys.argv[2]) if len(sys.argv) > 2 else Path('/Applications/T3 Code (Beta).app')
archive = application / 'Contents/Resources/app.asar'
manifest = json.loads((engine / 'manifest.json').read_text())


def signing_team(path):
    result = subprocess.run(['/usr/bin/codesign', '-dv', str(path)], capture_output=True, text=True, timeout=15)
    found = re.search(r'^TeamIdentifier=([A-Z0-9]{10})$', result.stderr, re.M)
    return found[1] if result.returncode == 0 and found else None


def signed_native_file(path, data):
    """T3 signs native modules after packing; accept them only with T3's own valid signature."""
    if data[:4] not in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe'):
        return False
    team = signing_team(application)
    verified = subprocess.run(['/usr/bin/codesign', '--verify', '--strict', str(path)], capture_output=True, timeout=15)
    return team is not None and verified.returncode == 0 and signing_team(path) == team


def extract(bundle, archive_size, payload_offset, name, entry, runtime, unpacked):
    destination = runtime / name
    if 'files' in entry:
        destination.mkdir(parents=True, exist_ok=True)
        for child, item in entry['files'].items():
            if child in ('.', '..') or Path(child).name != child:
                raise ValueError('Invalid T3 archive member')
            extract(bundle, archive_size, payload_offset, name / child, item, runtime, unpacked)
        return
    if 'link' in entry:
        raise ValueError('Unexpected symbolic link in the supported T3 runtime')
    destination.parent.mkdir(parents=True, exist_ok=True)
    if entry.get('unpacked'):
        # Files outside app.asar are checked against the integrity hash in its verified header.
        integrity = entry.get('integrity') or {}
        if integrity.get('algorithm') != 'SHA256' or not isinstance(integrity.get('hash'), str):
            raise ValueError('Unverifiable unpacked T3 archive member')
        shutil.copy2(unpacked / name, destination)
        data = destination.read_bytes()
        if (len(data) != entry['size'] or hashlib.sha256(data).hexdigest() != integrity['hash']) and \
                not signed_native_file(destination, data):
            raise ValueError('An unpacked T3 archive member failed verification')
    else:
        start, length = int(entry['offset']), entry['size']
        if start < 0 or length < 0 or payload_offset + start + length > archive_size:
            raise ValueError('Invalid T3 archive extent')
        bundle.seek(payload_offset + start)
        data = bundle.read(length)
        if len(data) != length:
            raise ValueError('Incomplete T3 archive member')
        destination.write_bytes(data)
        destination.chmod(0o755 if entry.get('executable') else 0o644)


def archive_identity(info):
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def prepare(directory):
    if not directory.is_dir() or any(directory.iterdir()):
        raise ValueError('The engine staging directory must be empty')
    runtime = directory / 'runtime'
    unpacked = archive.with_name(archive.name + '.unpacked')
    with archive.open('rb') as bundle:
        identity = archive_identity(os.fstat(bundle.fileno()))
        digest = hashlib.sha256()
        for part in iter(lambda: bundle.read(1024 * 1024), b''):
            digest.update(part)
        if digest.hexdigest() != manifest['archiveSHA256']:
            raise ValueError('The installed T3 archive differs from the supported build')
        size = bundle.tell()
        bundle.seek(0)
        prefix = struct.unpack('<4I', bundle.read(16))
        files = json.loads(bundle.read(prefix[3]))['files']
        for name in ('apps/server', 'node_modules', 'package.json', 'pnpm-workspace.yaml'):
            path = Path(name)
            entries = {'files': files}
            for part in path.parts:
                entries = entries['files'][part]
            extract(bundle, size, 8 + prefix[1], path, entries, runtime, unpacked)

    for name in ('apply-sync.py', 'codex-sync-source.mjs', 'codex-sync-integration.fragment', 'codex-sync-offline.fragment', 'codex-sync-native'):
        shutil.copy2(engine / name, directory / name)
    subprocess.run([sys.executable, str(directory / 'apply-sync.py'), str(application)], check=True)
    # apply-sync.py reads the archive again by path; it must still be the verified file.
    if archive_identity(os.stat(archive)) != identity:
        raise ValueError('The installed T3 archive changed while the sync engine was being prepared')
    for name, expected in manifest['files'].items():
        if hashlib.sha256((directory / name).read_bytes()).hexdigest() != expected:
            raise ValueError('The prepared sync component failed verification')
    if hashlib.sha256((directory / 'codex-sync-native').read_bytes()).hexdigest() != manifest['nativeHelperSHA256']:
        raise ValueError('The prepared native helper failed verification')


if __name__ == '__main__':
    prepare(Path(sys.argv[1]).resolve())
