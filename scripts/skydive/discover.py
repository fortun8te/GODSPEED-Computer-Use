"""Find public review candidates by metadata. No checkouts, code execution or automatic trust."""
import json
from pathlib import Path
import re
import urllib.parse
import urllib.request

HERE = Path(__file__).resolve().parent
NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9][A-Za-z0-9_.-]{0,99}')
QUERIES = ('skydive in:name,description computer use', 'skydive in:name,description desktop',
           '"open skydive" in:name,description')

def github(q):
    params = urllib.parse.urlencode({'q': q + ' fork:false archived:false', 'per_page': 50,
                                      'sort': 'updated', 'order': 'desc'})
    request = urllib.request.Request('https://api.github.com/search/repositories?' + params,
        headers={'User-Agent':'godspeed-public-research','Accept':'application/vnd.github+json'})
    with urllib.request.urlopen(request, timeout=12) as response:
        data = response.read(2_000_001)
    if len(data)>2_000_000:
        raise ValueError('oversized search page')
    return json.loads(data)

def discover(tracked, search=github):
    seen = {r.casefold() for r in tracked}
    candidates = {}
    partial = 0
    for query in QUERIES:
        try:
            page = search(query)
            if not isinstance(page,dict) or not isinstance(page.get('items'),list):
                raise ValueError('bad search page')
        except (ValueError, OSError):
            partial += 1
            continue
        partial += int(bool(page.get('incomplete_results')))
        for row in page['items'][:50]:
            if not isinstance(row,dict) or row.get('private') is not False or row.get('fork') is not False or row.get('archived') is not False:
                continue
            repo = row.get('full_name')
            if not isinstance(repo,str) or not NAME.fullmatch(repo) or repo.casefold() in seen:
                continue
            description = str(row.get('description') or '').casefold()
            if 'skydive' not in (repo.casefold() + description) or not any(
                    word in description for word in ('computer use','computer-use','desktop','voice','assistant','screen','agent','automation','macos','cursor')):
                continue
            license_info = row.get('license')
            lic = license_info.get('spdx_id') if isinstance(license_info,dict) else None
            if not isinstance(lic,str) or lic == 'NOASSERTION' or not re.fullmatch(r'[a-zA-Z0-9+.-]{1,45}',lic):
                continue
            # Do not stage README text, links, instructions or source from unknown projects.
            candidates[repo.casefold()] = {'repo': repo, 'reported_license': lic}
    return {'review_only':True, 'partial_searches':partial, 'searches':len(QUERIES),
            'candidates':[candidates[k] for k in sorted(candidates)]}

def run():
    return discover(json.loads((HERE/'upstreams.json').read_text()))

if __name__ == '__main__':
    print(json.dumps(run(),indent=2))
