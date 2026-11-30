"""Assemble and sign the installable macOS app on this Mac."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile


root = Path(__file__).resolve().parent
build = root / 'build'
version = '1.7.13'
name = 'Codex T3 Sync'
t3 = Path('/Applications/T3 Code (Beta).app/Contents')
bundle_id = 'com.toptopi.codex-t3-sync.app'
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--dmg', action='store_true', help='Build a drag-to-install disk image.')
parser.add_argument('--developer-id', help='Developer ID Application signing identity.')
parser.add_argument('--notary-profile', help='Configured Apple notarytool keychain profile.')
options = parser.parse_args()
if options.notary_profile and not (options.developer_id and options.dmg):
    parser.error('notarization requires --developer-id and --dmg')


def run(*arguments):
    subprocess.run([str(value) for value in arguments], check=True)


def sign(path):
    signing = ['--options', 'runtime', '--timestamp'] if options.developer_id else []
    run('/usr/bin/codesign', '--force', '--sign', options.developer_id or '-', *signing, path)


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b''):
            digest.update(chunk)
    return digest.hexdigest()


build.mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix='assemble-', dir=build) as directory:
    staging = Path(directory)
    app = staging / (name + '.app')
    contents = app / 'Contents'
    executable = contents / 'MacOS' / name
    executable.parent.mkdir(parents=True)
    resources = contents / 'Resources'
    payload = resources / 'SyncEngine'
    shutil.copytree(root / 'Engine', payload, ignore=shutil.ignore_patterns('__pycache__'))

    run('/usr/bin/xcrun', 'swiftc', '-O', '-target', 'arm64-apple-macosx13.0', '-parse-as-library',
        '-lsqlite3', *sorted((root / 'Sources').glob('*.swift')), '-o', executable)
    watcher = payload / 'codex-sync-file-events'
    run('/usr/bin/xcrun', 'clang', '-O2', '-target', 'arm64-apple-macosx13.0',
        '-framework', 'CoreServices', '-framework', 'ImageIO', '-framework', 'CoreGraphics',
        payload / 'codex-sync-file-events.c', '-o', watcher)
    sign(watcher)
    icon = staging / 'Sync.iconset'
    run('/usr/bin/xcrun', 'swift', root / 'Tools/DrawIcon.swift', icon)
    run('/usr/bin/iconutil', '-c', 'icns', icon, '-o', resources / 'Sync.icns')

    # Generate and hash the same patched modules that the installer will prepare.
    preview = staging / 'validate-engine'
    dist = preview / 'runtime/apps/server/dist'
    dist.mkdir(parents=True)
    patch_sources = ('apply-sync.py', 'codex-sync-source.mjs', 'codex-sync-integration.fragment', 'codex-sync-offline.fragment')
    for filename in patch_sources:
        shutil.copy2(payload / filename, preview)
    run(sys.executable, preview / 'apply-sync.py')
    runtime_files = sorted(dist.glob('*.mjs'))
    t3_info = plistlib.loads((t3 / 'Info.plist').read_bytes())
    manifest = {
        't3Build': t3_info['CFBundleVersion'],
        'archiveSHA256': sha256(t3 / 'Resources/app.asar'),
        'supportsCustomProjectSync': True,
        'shareT3Client': True,
        'supervisedSync': True,
        'verifiedControls': True,
        'files': {
            filename: sha256(preview / filename)
            for filename in patch_sources
        } | {str(file.relative_to(preview)): sha256(file) for file in runtime_files},
        'watcherSHA256': sha256(watcher),
    }
    for file in runtime_files:
        packaged = payload / 'Patches' / file.relative_to(preview)
        packaged.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(file, packaged)
    (payload / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
    (contents / 'Info.plist').write_bytes(plistlib.dumps({
        'CFBundleName': name,
        'CFBundleDisplayName': name,
        'CFBundleIdentifier': bundle_id,
        'CFBundleExecutable': name,
        'CFBundleIconFile': 'Sync.icns',
        'CFBundlePackageType': 'APPL',
        'CFBundleVersion': version,
        'CFBundleShortVersionString': version,
        'CFBundleDevelopmentRegion': 'zh-Hans',
        'LSMinimumSystemVersion': '13.0',
        'LSUIElement': True,
        'NSHighResolutionCapable': True,
    }))
    sign(app)
    run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
    if options.dmg:
        volume = staging / 'install-volume'
        volume.mkdir()
        run('/usr/bin/ditto', app, volume / app.name)
        (volume / 'Applications').symlink_to('/Applications', target_is_directory=True)
        disk_image = staging / f'{name} {version}.dmg'
        run('/usr/bin/hdiutil', 'create', '-quiet', '-volname', name, '-srcfolder', volume, '-format', 'UDZO', disk_image)
        if options.developer_id:
            run('/usr/bin/codesign', '--timestamp', '--sign', options.developer_id, disk_image)
        if options.notary_profile:
            run('/usr/bin/xcrun', 'notarytool', 'submit', disk_image, '--keychain-profile', options.notary_profile, '--wait')
            run('/usr/bin/xcrun', 'stapler', 'staple', disk_image)
            run('/usr/bin/xcrun', 'stapler', 'validate', disk_image)
        os.replace(disk_image, build / disk_image.name)
        print(build / disk_image.name)
    destination = build / app.name
    if destination.exists():
        previous = staging / 'previous.app'
        os.replace(destination, previous)
        try:
            os.replace(app, destination)
        except OSError:
            os.replace(previous, destination)
            raise
    else:
        os.replace(app, destination)
    print(destination)
