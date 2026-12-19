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
    paths = ['build.sh', 'bridge.gn', 'native/v8.cpp', 'LICENSE',
             'targets/' + target.split('-')[0] + '.sh']
    if target.startswith('android-'):
        paths.append('native/android.exports')
    digest = hashlib.sha256(target.encode())
    for name in paths:
        digest.update(name.encode() + b'\0')
        fingerprint = hashlib.sha256(Path(name).read_bytes()).hexdigest()
        # One-time compatibility with the identical non-Windows build in
        # 76d9fc2. Any subsequent build.sh edit invalidates this mapping.
        if (name == 'build.sh' and not target.startswith('windows-') and
                fingerprint == 'db4ded7b818c50c121a037ef0d5af44030128fbec6e505d62efb094da8ea8a2f'):
            fingerprint = 'af31a7dc3d47dbaf418872482f17b19a5c0fff105977fd6efc8b20192ae9a866'
        # Only the RPC_WASM_DRUMBRAKE branch changed since release 10.
        if (name == 'native/v8.cpp' and not target.startswith('ios-') and
                fingerprint == '0daa305577b763a2692fc03db027f39aebcf383f3561552ca09cfa3cafcbccb5'):
            fingerprint = '6a09a5f4b9a6598632b16543814d389c68820203745f8170b41bb8a3e3c41d8f'
        digest.update(bytes.fromhex(fingerprint))
    return digest.hexdigest()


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
    seeds = json.loads(Path('ci/seed.json').read_text())
    if name in seeds and not requested:
        seed = seeds[name]
        download(seed['tag'], seed['files'])
        manifest.write_text(json.dumps(seed, indent=2) + '\n')
        return seed['tag']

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
