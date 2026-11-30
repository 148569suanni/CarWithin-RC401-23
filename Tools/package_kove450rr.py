#!/usr/bin/env python3
"""Package the unsigned local build with the official 1.0.6 release's runtime resources.

Offline only. Never reads Keychain, signs code, or uploads anything. The public
upstream IPA digest is pinned from its GitHub release metadata. Its three bundled
accessory identity files stay inside ignored local build output, not source control.
"""
import argparse
import hashlib
import json
import plistlib
import shutil
import subprocess
import zipfile
from pathlib import Path

UPSTREAM_SHA256 = '3a8c11b4d414301d1ee94e2e6562d7adb0791adc3ac5d749a430ab315299a555'
IDENTITY_FILES = ('certificate.p7b', 'leaf.cer', 'private.x963')


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main() -> None:
    root = Path(__file__).resolve().parents[1]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--upstream-ipa', required=True, type=Path)
    parser.add_argument('--app', type=Path, default=root / 'build/kove450rr/Build/Products/Release-iphoneos/TDSCarKit.app')
    parser.add_argument('--out', type=Path, default=root / 'build/kove450rr-delivery')
    args = parser.parse_args()
    if sha256(args.upstream_ipa) != UPSTREAM_SHA256:
        raise SystemExit('Upstream IPA SHA-256 mismatch; nothing packaged')
    app = args.app.resolve()
    if not app.is_dir() or app.suffix != '.app':
        raise SystemExit('Missing built app')
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    if info['CFBundleIdentifier'] != 'com.hanlinzhou.SameDeviceCarPlayPoC':
        raise SystemExit('Unexpected bundle ID')
    if (app / '_CodeSignature').exists() or (app / 'embedded.mobileprovision').exists():
        raise SystemExit('Expected unsigned app, without provisioning profile')
    if info['CFBundleExecutable'] != 'TDSCarKit':
        raise SystemExit('Unexpected executable')
    identity = {}
    with zipfile.ZipFile(args.upstream_ipa) as upstream:
        candidates = [n for n in upstream.namelist() if n.startswith('Payload/') and n.count('/') == 2 and n.endswith('.app/Info.plist')]
        if len(candidates) != 1:
            raise SystemExit('Unexpected upstream app layout')
        prefix = candidates[0].removesuffix('Info.plist')
        original = plistlib.loads(upstream.read(candidates[0]))
        if original['CFBundleShortVersionString'] != '1.0.6' or original['CFBundleVersion'] != '18':
            raise SystemExit('Unexpected upstream version')
        for name in IDENTITY_FILES:
            member = upstream.getinfo(prefix + name)
            if not 0 < member.file_size <= 65536:
                raise SystemExit('Unexpected identity resource size')
            identity[name] = upstream.read(member)

    args.out.mkdir(parents=True, exist_ok=True, mode=0o700)
    stage = args.out / 'Payload' / 'TDSCarKit.app'
    ipa = args.out / 'CarWithin-1.0.6-KOVE450RR-test1-unsigned.ipa'
    if stage.exists() or ipa.exists():
        raise SystemExit('Delivery already exists; choose a new --out directory')
    shutil.copytree(app, stage)
    for name, data in identity.items():
        (stage / name).write_bytes(data)
        (stage / name).chmod(0o600)
    with zipfile.ZipFile(ipa, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for path in sorted(stage.rglob('*')):
            if path.is_file():
                archive.write(path, path.relative_to(args.out).as_posix())
    with zipfile.ZipFile(ipa) as archive:
        if archive.testzip() is not None:
            raise SystemExit('IPA CRC check failed')
        for name, data in identity.items():
            if archive.read('Payload/TDSCarKit.app/' + name) != data:
                raise SystemExit('Runtime resource copy mismatch')
    def git(*values: str) -> str:
        return subprocess.check_output(['git', *values], cwd=root, text=True).strip()
    manifest = {
        'artifact': ipa.name, 'sha256': sha256(ipa), 'size': ipa.stat().st_size,
        'source_commit': git('rev-parse', 'HEAD'), 'branch': git('branch', '--show-current'),
        'source_has_uncommitted_changes': bool(git('status', '--porcelain')),
        'app_version': info['CFBundleShortVersionString'], 'app_build': info['CFBundleVersion'],
        'bundle_id': info['CFBundleIdentifier'], 'minimum_os': info['MinimumOSVersion'],
        'executable_sha256': sha256(stage / 'TDSCarKit'),
        'upstream_runtime_resources': 'Official v1.0.6 unsigned IPA; only certificate.p7b, leaf.cer, private.x963',
        'upstream_ipa_sha256': UPSTREAM_SHA256,
        'code_signing': 'disabled; user signing required', 'vehicle_acceptance': 'pending',
    }
    (args.out / 'build-manifest.json').write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
    (args.out / 'SHA256SUMS').write_text(f"{manifest['sha256']}  {ipa.name}\n")
    # Avoid leaving a second loose copy of runtime private-key resources in the delivery folder.
    shutil.rmtree(stage)
    try:
        stage.parent.rmdir()
    except OSError:
        pass  # Preserve any unrelated entries in a caller-supplied output directory.
    print(json.dumps(manifest, ensure_ascii=False, indent=2))


if __name__ == '__main__':
    main()
