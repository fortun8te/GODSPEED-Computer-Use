"""Stage upstream changes for an offline review.

Runs both read-only checks, then saves the old and new copy of every file they
list under OUT/<date>/: vendored Cua recipe sources, and each changed project's
review paths. A later sandboxed reviewer reads only that folder, so it needs no
network and never fetches anything itself. Nothing fetched is executed.
Exit 0 nothing moved, 2 staged changes, 1 a check failed.
"""
import argparse
import base64
import datetime
import json
from pathlib import Path
import re
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import vendor_check  # noqa: E402
import discover  # noqa: E402

LIMIT = 400_000  # bytes per staged file; larger files are listed, not copied


def content(fetch, repo, path, ref):
    data = fetch(f'repos/{repo}/contents/{path}?ref={ref}')
    if not isinstance(data, dict) or data.get('encoding') not in ('base64', 'none'):
        return None
    # GitHub answers 'none' with no content for a file over 1 MB.
    raw = base64.b64decode(data.get('content') or '') if data['encoding'] == 'base64' else None
    return raw if raw is not None and len(raw) <= LIMIT else b'(file larger than staging limit)\n'


def safe(path):
    return re.sub(r'[^A-Za-z0-9._-]+', '__', path)


def parse_upstream(text):
    """Projects that check.py marked for review: repo, old, new, license, paths."""
    items, current = [], None
    for line in text.splitlines():
        m = re.fullmatch(r'(\S+/\S+) ([0-9a-f]{40}) review', line.strip())
        if m:
            current = {'repo': m[1], 'new': m[2]}
            items.append(current)
            continue
        m = re.search(r'/compare/([0-9a-f]{40})\.\.\.([0-9a-f]{40})', line)
        if current and m:
            current['old'] = m[1]
            continue
        if current and line.startswith('Review '):
            parts = line.split()
            current['license'], current['paths'] = parts[1], parts[2:]
    return [i for i in items if 'old' in i and 'paths' in i]


def stage(out, fetch, upstream_text, manifest):
    out.mkdir(parents=True, exist_ok=True)
    summary = []
    try:
        tip = vendor_check.head(fetch, manifest['repo'])
        lines, changed, ok = vendor_check.check(manifest, fetch, tip=tip)
    except Exception as error:  # the other projects can still be staged
        lines, changed, ok, tip = [f"{manifest['repo']} check failed: {type(error).__name__}"], [], False, None
    for recipe in manifest['recipes']:
        if recipe['name'] not in changed:
            continue
        folder = out / 'recipes' / recipe['name']
        folder.mkdir(parents=True, exist_ok=True)
        for path in recipe['upstream']:
            for tag, ref in (('old', recipe['commit']), ('new', tip)):
                data = content(fetch, manifest['repo'], path, ref)
                if data is not None:
                    (folder / f'{tag}__{safe(path)}').write_bytes(data)
        # The offline reviewer advances a pin by copying these into vendor.json.
        pinned = {path: vendor_check.blob(fetch, manifest['repo'], path, tip) for path in recipe['upstream']}
        (folder / 'INFO.json').write_text(json.dumps({**recipe, 'tip': tip, 'tip_upstream': pinned}, indent=2))
    summary.extend(lines)
    projects = parse_upstream(upstream_text)
    for project in projects:
        folder = out / 'projects' / safe(project['repo'])
        folder.mkdir(parents=True, exist_ok=True)
        try:
            for path in project['paths']:
                for tag in ('old', 'new'):
                    data = content(fetch, project['repo'], path, project[tag])
                    if data is not None:
                        (folder / f'{tag}__{safe(path)}').write_bytes(data)
        except Exception as error:
            ok = False
            summary.append(f"{project['repo']} incomplete: {type(error).__name__}")
        (folder / 'INFO.json').write_text(json.dumps(project, indent=2))
        summary.append(f"{project['repo']} {project['license']} {project['old'][:12]}..{project['new'][:12]}")
    (out / 'SUMMARY.txt').write_text('\n'.join(summary) + '\n')
    return ok, bool(changed or projects)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--out', default=str(Path.home() / '.godspeed/research/upstream/inbox'))
    args = parser.parse_args(argv)
    out = Path(args.out) / datetime.date.today().isoformat()
    r = subprocess.run([sys.executable, '-I', str(HERE / 'check.py'), 'upstream'],
                       capture_output=True, text=True, timeout=600)
    if r.returncode == 1:
        # One project that could not be reached is no reason to skip the ones that answered.
        print('check.py upstream was incomplete: ' + r.stderr.strip()[:300], file=sys.stderr)
    try:
        ok, moved = stage(out, vendor_check.github, r.stdout, vendor_check.load())
    except Exception as error:
        print(f'staging failed: {type(error).__name__}', file=sys.stderr)
        return 1
    # Keep discovery separate from the manually verified revision list.
    report = discover.run()
    (out / "DISCOVERY.json").write_text(json.dumps(report,indent=2)+"\n")
    print("Public candidates for manual review:", len(report["candidates"]),
          "| partial searches:",report["partial_searches"])
    print((out / 'SUMMARY.txt').read_text(), end='')
    if not ok or r.returncode not in (0,2):
        return 1
    return 2 if moved else 0


if __name__ == '__main__':
    sys.exit(main())
