import json
import os
import pathlib
import re
import subprocess


def git(*args):
    return subprocess.check_output(['git', *args])


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError(f'duplicate catalog key: {key}')
        result[key] = value
    return result


file = 'desktop-releases.json'
commit = os.environ['COMMIT']
mac = {'Morse.app.tar.gz', 'Morse.dmg'}
mac_linux = mac | {'Morse-amd64.deb', 'Morse-x86_64.rpm', 'Morse-x86_64.AppImage'}
every = mac_linux | {'Morse-x64-setup.exe', 'Morse-arm64-setup.exe'}


def snapshot(revision, previous):
    entry = git('ls-tree', revision, '--', file)
    if not entry.startswith(b'100644 blob '):
        raise ValueError('desktop catalog must remain a regular tracked file')
    catalog = json.loads(git('show', f'{revision}:{file}'), object_pairs_hook=unique)
    if not isinstance(catalog, dict) or not previous.keys() <= catalog.keys():
        raise ValueError('desktop records must not be removed; revoke them instead')
    for tag, release in catalog.items():
        if not re.fullmatch(r'desktop-v(?:0|[1-9][0-9]{0,18})(?:\.(?:0|[1-9][0-9]{0,18})){2}', tag):
            raise ValueError(f'invalid desktop tag: {tag}')
        if release == {'status': 'revoked'}:
            continue
        if tag in previous and previous[tag] != release:
            raise ValueError(f'{tag}: published files cannot change and revocation is permanent')
        if (not isinstance(release, dict) or set(release) != {'status', 'commit', 'files'}
                or release['status'] != 'active' or not re.fullmatch(r'[0-9a-f]{40}', release['commit'])
                or not isinstance(release['files'], dict) or set(release['files']) not in (mac, mac_linux, every)
                or not all(re.fullmatch(r'[0-9a-f]{64}', digest) for digest in release['files'].values())):
            raise ValueError(f'{tag}: invalid desktop release record')
    return catalog


revisions = git('log', '--first-parent', '--full-history', '--reverse', '--format=%H', commit, '--', file).decode().splitlines()
if not revisions:
    raise SystemExit(0)
previous = {}
# why: only protected main defines revocation history; statements/index data cannot reset it.
for revision in revisions:
    try:
        previous = snapshot(revision, previous)
    except (ValueError, TypeError) as error:
        if revision == revisions[-1]:
            raise
        print(f'Skipping rejected catalog revision {revision}: {error}')
# why: limit the downloadable proof, not protected main's permanent release and revocation history.
newest = sorted(previous, key=lambda tag: tuple(map(int, tag[9:].split('.'))), reverse=True)[:64]
catalog = {
    tag: previous[tag] if index < 32 or previous[tag]['status'] == 'revoked' else {'status': 'archived'}
    for index, tag in enumerate(newest)
}
statement = {'type': 'morse-desktop-releases-v1', 'pins_commit': commit, 'releases': catalog,
             'sequence': int(os.environ['SEQUENCE']), 'time': os.environ['TIME']}
output = pathlib.Path(os.environ['RUNNER_TEMP']) / 'signed/desktop.statement.json'
pending = output.with_suffix('.pending')
pending.write_text(json.dumps(statement, sort_keys=True, separators=(',', ':')), encoding='ascii')
pending.replace(output)
