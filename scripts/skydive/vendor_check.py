"""Watch the exact upstream files that vendored Godspeed recipes came from.

`check` compares each pinned upstream blob with the same path at upstream HEAD
and lists the recipes whose sources moved. It reads Git metadata only, runs no
fetched code and edits nothing. Exit 0 means no change, 2 means a recipe needs
review, 1 means the check failed or was incomplete.

`pin RECIPE COMMIT` records blob hashes at COMMIT for one recipe after a person
reviewed the port. It is the only command that edits the manifest.
"""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request

HERE = Path(__file__).resolve().parent
MANIFEST = HERE / 'vendor.json'
SHA = re.compile(r'[0-9a-f]{40}')


def github(path):
    """GET one GitHub API path. Uses the gh CLI when present, else anonymous HTTPS."""
    if shutil.which('gh'):
        r = subprocess.run(['gh', 'api', path], capture_output=True, text=True, timeout=30)
        if not r.returncode:
            return json.loads(r.stdout)
        if '"status":"404"' in r.stdout.replace(' ', '') or 'Not Found' in r.stdout + r.stderr:
            return None
        # gh can lack its keychain login inside a sandboxed job; public reads still work anonymously.
    request = urllib.request.Request('https://api.github.com/' + path,
                                     headers={'Accept': 'application/vnd.github+json', 'User-Agent': 'godspeed-vendor-check'})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def blob(fetch, repo, path, ref):
    """The blob SHA of path at ref, or None when the file does not exist there."""
    data = fetch(f'repos/{repo}/contents/{path}?ref={ref}')
    if data is None:
        return None
    sha = data.get('sha') if isinstance(data, dict) else None
    if not isinstance(sha, str) or not SHA.fullmatch(sha):
        raise RuntimeError('unexpected contents reply')
    return sha


def head(fetch, repo):
    data = fetch(f'repos/{repo}/commits/HEAD')
    sha = data.get('sha') if isinstance(data, dict) else None
    if not isinstance(sha, str) or not SHA.fullmatch(sha):
        raise RuntimeError('unexpected commit reply')
    return sha


def load(path=MANIFEST):
    manifest = json.loads(Path(path).read_text())
    names = [r['name'] for r in manifest['recipes']]
    if len(names) != len(set(names)):
        raise ValueError('duplicate recipe name')
    for recipe in manifest['recipes']:
        if not SHA.fullmatch(recipe['commit']):
            raise ValueError('bad pinned commit')
        for value in recipe['upstream'].values():
            if value is not None and not SHA.fullmatch(value):
                raise ValueError('bad pinned blob')
    return manifest


def check(manifest, fetch, *, tip=None):
    """Return (report lines, changed recipe names, ok)."""
    repo = manifest['repo']
    tip = tip or head(fetch, repo)
    lines, changed, ok = [], [], True
    for recipe in manifest['recipes']:
        moved = []
        for path, pinned in recipe['upstream'].items():
            try:
                current = blob(fetch, repo, path, tip)
            except Exception:
                ok = False
                moved.append(f'{path} unreadable')
                continue
            if current != pinned:
                state = 'added' if pinned is None else 'removed' if current is None else 'changed'
                moved.append(f'{path} {state}')
        if moved:
            changed.append(recipe['name'])
            lines.append(f"{recipe['name']} review https://github.com/{repo}/compare/{recipe['commit']}...{tip}")
            lines.extend('  ' + m for m in moved)
            lines.extend('  local ' + p for p in recipe['local'])
        else:
            lines.append(f"{recipe['name']} unchanged")
    return lines, changed, ok


def pin(manifest, name, commit, fetch):
    if not SHA.fullmatch(commit):
        raise ValueError('pin needs a full 40-character commit')
    recipe = next((r for r in manifest['recipes'] if r['name'] == name), None)
    if recipe is None:
        raise ValueError('unknown recipe')
    recipe['upstream'] = {p: blob(fetch, manifest['repo'], p, commit) for p in recipe['upstream']}
    recipe['commit'] = commit
    return manifest


def main(argv=None, fetch=github, manifest_path=MANIFEST):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest='command', required=True)
    sub.add_parser('check')
    p = sub.add_parser('pin')
    p.add_argument('recipe')
    p.add_argument('commit')
    args = parser.parse_args(argv)
    manifest = load(manifest_path)
    if args.command == 'pin':
        updated = pin(manifest, args.recipe, args.commit, fetch)
        Path(manifest_path).write_text(json.dumps(updated, indent=2) + '\n')
        print(f'{args.recipe} pinned at {args.commit}')
        return 0
    try:
        lines, changed, ok = check(manifest, fetch)
    except Exception as error:
        print(f'check failed: {type(error).__name__}', file=sys.stderr)
        return 1
    print('\n'.join(lines))
    if not ok:
        return 1
    return 2 if changed else 0


if __name__ == '__main__':
    sys.exit(main())
