"""Restore only matching main builds, including completed legs of failed runs."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

repo = 'nogipx/v8-build'
workflow = '.github/workflows/build.yml'
dist = Path('dist')


def key(target):
    paths = ['v8.env', 'build.sh', 'bridge.gn', 'native/v8.cpp', 'LICENSE',
             'targets/' + target.split('-')[0] + '.sh']
    if target.startswith('android-'):
        paths.append('native/android.exports')
    digest = hashlib.sha256(target.encode())
    for name in paths:
        digest.update(name.encode() + b'\0')
        digest.update(hashlib.sha256(Path(name).read_bytes()).digest())
    # The two iOS builds from 287578e already use the identical revision,
    # bridge and flags. Only these exact inputs can reuse the pre-move keys.
    current = digest.hexdigest()
    return {
        '402dc3ad8ae2f050aed845ad45d902074221e02656863d29e5a5f5c271217b5b':
            '574d57473b978c62fd6b706f69c841ebee7922837205840bbedbdd2c5f0d02d8',
        'b383f69cdbc6b349b89247346078e04599e15f1654c4ce4581240778522fa9a5':
            'e045656af7d5d53e8547c1e861a1da34a10eaa01ca305317d5e0d66623cd29f7',
    }.get(current, current)


def gh(*args):
    return subprocess.check_output(['gh', *args], text=True).strip()


def api(path):
    return json.loads(gh('api', f'repos/{repo}/{path}'))


def hashes(target):
    ext = {'windows': 'dll', 'linux': 'so', 'android': 'so'}.get(target.split('-')[0], 'dylib')
    files = [f'{target}.gn', f'NOTICE-{target}.txt', f'rpc_dart_wasm_v8-{target}.{ext}']
    return {name: hashlib.sha256((dist / name).read_bytes()).hexdigest() for name in files}


def download(tag, names):
    args = [part for name in names for part in ('-p', name)]
    gh('release', 'download', tag, '--repo', repo, '-D', 'dist', *args)


def restore(target, name, manifest, requested):
    if requested and not requested.isdecimal():
        raise ValueError('Expected a numeric run ID')
    prefix = f'runs/{requested}/' if requested else ''
    artifacts = api(f'actions/{prefix}artifacts?name={name}&per_page=100')['artifacts']
    for item in artifacts:
        if item['expired'] or item['name'] != name:
            continue
        rid = requested or item['workflow_run']['id']
        run = api(f'actions/runs/{rid}')
        if (run['head_repository']['full_name'] != repo or run['head_branch'] != 'main'
                or run['path'] != workflow or run['event'] not in ('push', 'workflow_dispatch')):
            continue
        gh('run', 'download', str(rid), '--repo', repo, '-n', name, '-D', 'dist')
        return f'run {rid}'
    if requested:
        raise ValueError('No matching trusted artifact in requested run')

    for release in api('releases?per_page=100'):
        if release['draft'] or not any(a['name'] == manifest.name for a in release['assets']):
            continue
        tag = release['tag_name']
        download(tag, [manifest.name])
        gh('attestation', 'verify', str(manifest), '--repo', repo,
           '--signer-workflow', f'{repo}/{workflow}', '--source-ref', 'refs/heads/main',
           '--deny-self-hosted-runners')
        download(tag, [f'{target}.gn', f'NOTICE-{target}.txt', f'rpc_dart_wasm_v8-{target}.*'])
        return tag
    return None


def main(mode, target):
    name = target + '-' + key(target)
    dist.mkdir(exist_ok=True)
    manifest = dist / (name + '.json')
    if mode == 'lookup':
        source = restore(target, name, manifest, os.getenv('BUILD_RUN'))
        with open(os.environ['GITHUB_OUTPUT'], 'a') as out:
            print(f'name={name}', file=out)
            print('hit=' + ('true' if source else 'false'), file=out)
        if not source:
            print('No matching build for', name)
            return
        print(f'::notice::Reusing {target} from {source}')
    elif mode == 'record':
        data = dict(run=os.environ['GITHUB_RUN_ID'], sha=os.environ['GITHUB_SHA'],
                    name=name, files=hashes(target))
        manifest.write_text(json.dumps(data, indent=2) + '\n')
    elif mode != 'check':
        raise ValueError(mode)
    data = json.loads(manifest.read_text())
    files = hashes(target)
    if (data['name'] != name or data['files'] != files or
            set(os.listdir(dist)) != set(files) | {manifest.name}):
        raise ValueError('Unexpected artifact contents or checksum mismatch')


if __name__ == '__main__':
    main(*sys.argv[1:])
