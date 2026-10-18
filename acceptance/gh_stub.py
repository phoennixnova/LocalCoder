"""Offline stand-in for the GitHub CLI, for the acceptance tests.

Point LocalCoder at it with  $env:LOCALCODER_GH = '<this dir>\\gh-stub.cmd'.
State (issues, labels, comments, PRs) lives in the JSON file named by
$env:LOCALCODER_GH_STATE; every invocation is appended to <state>.calls.jsonl.
Implements only the subcommands LocalCoder uses. Standard library only.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile


def load(path):
    if os.path.exists(path):
        with open(path, encoding='utf-8') as f:
            return json.load(f)
    return {'next': 1, 'issues': {}, 'prs': {}, 'labels': []}


def opt(argv, name, many=False):
    vals = [argv[i + 1] for i, a in enumerate(argv[:-1]) if a == name]
    return vals if many else (vals[-1] if vals else None)


def body_of(argv):
    bf = opt(argv, '--body-file')
    if bf:
        with open(bf, encoding='utf-8') as f:
            return f.read()
    return opt(argv, '--body') or ''


def main(argv):
    path = os.environ['LOCALCODER_GH_STATE']
    st = load(path)
    with open(path + '.calls.jsonl', 'a', encoding='utf-8') as f:
        f.write(json.dumps(argv) + '\n')
    out = ''
    cmd = argv[:2]
    if cmd == ['issue', 'create']:
        n = st['next']; st['next'] += 1
        st['issues'][str(n)] = {'number': n, 'title': opt(argv, '--title'), 'body': body_of(argv),
                                'labels': opt(argv, '--label', True), 'state': 'OPEN', 'comments': []}
        out = f'https://github.com/stub/repo/issues/{n}'
    elif cmd == ['issue', 'list']:
        label = opt(argv, '--label')
        items = [i for i in st['issues'].values() if i['state'] == 'OPEN' and (not label or label in i['labels'])]
        out = json.dumps([{'number': i['number'], 'title': i['title'], 'body': i['body']} for i in items])
    elif cmd == ['issue', 'view']:
        i = st['issues'][argv[2]]
        out = json.dumps({'number': i['number'], 'title': i['title'], 'body': i['body'], 'state': i['state']})
    elif cmd == ['issue', 'edit']:
        i = st['issues'][argv[2]]
        for l in opt(argv, '--add-label', True):
            if l not in i['labels']:
                i['labels'].append(l)
        for l in opt(argv, '--remove-label', True):
            if l in i['labels']:
                i['labels'].remove(l)
    elif cmd == ['issue', 'comment']:
        st['issues'][argv[2]]['comments'].append(body_of(argv))
    elif cmd == ['pr', 'list']:
        head = opt(argv, '--head')
        out = json.dumps([p for p in st['prs'].values() if p['head'] == head and p['state'] == 'OPEN'])
    elif cmd == ['pr', 'create']:
        n = st['next']; st['next'] += 1
        url = f'https://github.com/stub/repo/pull/{n}'
        st['prs'][str(n)] = {'number': n, 'url': url, 'head': opt(argv, '--head'), 'base': opt(argv, '--base'),
                             'title': opt(argv, '--title'), 'body': body_of(argv), 'state': 'OPEN'}
        out = url
    elif cmd == ['pr', 'merge']:
        # Squash-merges into the local bare origin named by $LOCALCODER_GH_ORIGIN,
        # the way GitHub would, so the main checkout can fast-forward afterwards.
        pr = st['prs'][argv[2]]
        origin = os.environ['LOCALCODER_GH_ORIGIN']
        tmp = tempfile.mkdtemp(prefix='ghstub-')
        try:
            git = ['git', '-c', 'gc.auto=0', '-c', 'user.name=gh-stub', '-c', 'user.email=gh-stub@example.invalid']
            subprocess.run(git + ['clone', '-q', '-b', pr['base'], origin, tmp], check=True, stdin=subprocess.DEVNULL)
            subprocess.run(git + ['-C', tmp, 'merge', '-q', '--squash', 'origin/' + pr['head']], check=True, stdin=subprocess.DEVNULL)
            subprocess.run(git + ['-C', tmp, 'commit', '-q', '-m', f"{pr['title']} (#{pr['number']})"], check=True, stdin=subprocess.DEVNULL)
            subprocess.run(git + ['-C', tmp, 'push', '-q', 'origin', pr['base']], check=True, stdin=subprocess.DEVNULL)
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
        pr['state'] = 'MERGED'
    elif cmd == ['label', 'create']:
        if argv[2] not in st['labels']:
            st['labels'].append(argv[2])
    elif cmd == ['label', 'list']:
        out = json.dumps([{'name': l} for l in st['labels']])
    elif cmd == ['auth', 'status']:
        out = 'Logged in (stub)'
    else:
        sys.stderr.write('gh stub: unsupported: ' + ' '.join(argv) + '\n')
        return 1
    with open(path, 'w', encoding='utf-8') as f:
        json.dump(st, f, indent=1)
    if out:
        print(out)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
