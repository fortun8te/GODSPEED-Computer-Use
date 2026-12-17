"""Offline compatibility checks. Only the explicit 'upstream' command uses the network."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
BANK = HERE / 'cases.jsonl'
VERSION = 1


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError('duplicate JSON key')
        result[key] = value
    return result


def examples():
    raw = BANK.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    rows = [json.loads(line, object_pairs_hook=unique) for line in raw.splitlines()]
    if not rows or len({r['id'] for r in rows}) != len(rows):
        raise ValueError('bad fixture ids')
    return [{'v': VERSION, 'bank': digest, 'id': r['id'], 'goal': r['goal']} for r in rows]


def number(value, limit):
    return type(value) in (float, int) and 0 <= value <= limit and math.isfinite(value)


def validate(raw, cases):
    if len(raw) > 1024 * 1024:
        raise ValueError('prediction file exceeds 1 MiB')
    keyset = {'v','bank','id','revision','operation','label','confidence','runnerUp','ms'}
    pending = {c['id']: c for c in cases}
    results, times, revisions = [], [], set()
    for line in raw.splitlines():
        if len(line) > 4096:
            raise ValueError('oversized response')
        row = json.loads(line.decode('utf-8'), object_pairs_hook=unique)
        if type(row) is not dict or set(row) != keyset:
            raise ValueError('unexpected prediction fields')
        if type(row['id']) is not str or row['id'] not in pending:
            raise ValueError('unknown or duplicate id')
        case = pending.pop(row['id'])
        if type(row['v']) is not int or row['v'] != VERSION or row['bank'] != case['bank']:
            raise ValueError('schema or bank mismatch')
        if not isinstance(row['revision'], str) or not re.fullmatch('[a-zA-Z0-9._-]{1,80}', row['revision']):
            raise ValueError('invalid revision')
        revisions.add(row['revision'])
        if not number(row['ms'], 60000) or not all(number(row[k], 1) for k in ('confidence','runnerUp')):
            raise ValueError('invalid timing or confidence')
        op, label = row['operation'], row['label']
        if op is None:
            if label is not None or row['confidence'] or row['runnerUp']:
                raise ValueError('abstention must be empty')
        elif op not in ('turnOn','turnOff') or not isinstance(label,str) or not 1 <= len(label) <= 100 or label not in case['goal']:
            raise ValueError('unsupported operation or invented label')
        times.append(row['ms'])
        results.append({k:row[k] for k in ('id','operation','label','confidence','runnerUp')})
    if pending or len(revisions) != 1:
        raise ValueError('missing rows or mixed revisions')
    return results, revisions.pop(), sorted(times)[math.ceil(len(times)*.95)-1]


def evaluate(path):
    env = dict(os.environ, OPEN_COMPUTER_USE_MODEL_HELPERS='0', OPEN_COMPUTER_USE_INTENT_MODE='off')
    env.pop('GODSPEED_TEST_PREDICTIONS', None)
    with tempfile.TemporaryDirectory() as temp:
        if path:
            with path.open('rb') as f:
                rows, rev, p95 = validate(f.read(1024*1024+1), examples())
            print(f'{rev}  reported p95 {p95:.4f} ms  {len(rows)} responses', flush=True)
            if p95 > 100:
                raise ValueError('reported p95 above the 100 ms local intent budget')
            data = Path(temp)/'responses.json'
            data.write_text(json.dumps(rows,allow_nan=False))
            env['GODSPEED_TEST_PREDICTIONS'] = str(data)
        proc = subprocess.run(['swift','test','-j','3','--filter','IntentProviderTests/testOfflineIntentBank'],
                              env=env,cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=600)
        lines = [line for line in proc.stdout.splitlines() if 'INTENT_REPORT total=' in line]
        if proc.returncode or len(lines) != 1:
            print('\n'.join(line[:300] for line in proc.stdout.splitlines() if 'error:' in line or 'INTENT_REPORT' in line)[:2400])
            raise ValueError('benchmark failed or report missing')
        print(lines[0])
        print('Offline check only. No settings changed.')


def revisions(output, release):
    refs = {}
    for line in output.splitlines():
        sha, name = line.split()
        if name in refs or not re.fullmatch('[a-f0-9]{40}', sha):
            raise ValueError('invalid revision or duplicate ref')
        refs[name] = sha
    if 'HEAD' not in refs:
        raise ValueError('missing HEAD')
    if not release:
        return refs['HEAD'], None, None
    tags = {name[10:]: sha for name, sha in refs.items() if re.fullmatch(r'refs/tags/v[0-9]+[.][0-9]+[.][0-9]+', name)}
    if release not in tags:
        raise ValueError('missing reviewed release')
    latest = max(tags, key=lambda version: tuple(map(int,version[1:].split('.'))))
    return refs['HEAD'], refs.get('refs/tags/'+release+'^{}', tags[release]), latest


def upstream():
    drift = failed = False
    for repo, item in json.loads((HERE/'upstreams.json').read_text(),object_pairs_hook=unique).items():
        if not re.fullmatch(r'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+',repo) or not re.fullmatch('[a-f0-9]{40}',item['commit']):
            raise ValueError('invalid upstream record')
        release = item.get('release')
        try:
            refs = ['HEAD'] + (['refs/tags/v*'] if release else [])
            out = subprocess.check_output(['git','ls-remote','--exit-code','https://github.com/'+repo+'.git',*refs],
                                          text=True,timeout=25,env=dict(os.environ,GIT_TERMINAL_PROMPT='0'))
            head, tagged, newest = revisions(out, release)
        except (ValueError, OSError, subprocess.SubprocessError) as error:
            print(repo, 'check failed', error, file=sys.stderr)
            failed = True
            continue
        changed = head != item['commit']
        if release:
            print(repo, 'latest stable', newest, 'reviewed tag', release,
                  'matches' if tagged == item['commit'] else 'MOVED')
            changed |= newest != release or tagged != item['commit']
        drift |= changed
        print(repo,head,'review' if changed else 'unchanged')
        if changed:
            print('https://github.com/'+repo+'/compare/'+item['commit']+'...'+head)
            print('Review',item['license'],*item['review'])
    return 1 if failed else 2 if drift else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    cmd = parser.add_subparsers(dest='command',required=True)
    cmd.add_parser('export')
    cmd.add_parser('upstream')
    cmd.add_parser('evaluate').add_argument('predictions',type=Path,nargs='?')
    args = parser.parse_args()
    if args.command == 'upstream':
        return upstream()
    if args.command == 'export':
        for case in examples():
            print(json.dumps(case,ensure_ascii=False))
    else:
        evaluate(args.predictions)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (OSError,ValueError,subprocess.SubprocessError) as error:
        print(str(error),file=sys.stderr)
        sys.exit(1)
