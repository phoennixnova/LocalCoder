"""Offline stand-in for an inference server, for the acceptance tests.

Serves, on one port:
  GET  /api/v1/models       LM Studio native status route (load state, context)
  GET  /api/v0/models       LM Studio fallback route
  GET  /v1/models           OpenAI-compatible model list
  POST /v1/chat/completions a canned Aider SEARCH/REPLACE edit (or a commit message)

Every request is appended to --log as one JSON line, so a test can prove which
routes were (and were not) hit. Standard library only.

  python fake_server.py --port 18234 --model qwen/test --state unloaded --log req.jsonl
  --state: unloaded | loaded:<context> | none   (none = no /api routes: a
           provider without a read-only status route)
  --edit:  normal | protected   (protected also edits .gitignore)
  --api-key KEY: every route answers 401 unless sent 'Authorization: Bearer KEY'
                 (a local server with authentication turned on)
"""
import argparse
import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

EDIT = '''calc.py
```python
<<<<<<< SEARCH
def add(a, b):
    return a + b
=======
def add(a, b):
    return a + b


def subtract(a, b):
    return a - b
>>>>>>> REPLACE
```

test_calc.py
```python
<<<<<<< SEARCH
from calc import add
=======
from calc import add, subtract


def test_subtract():
    assert subtract(5, 3) == 2
>>>>>>> REPLACE
```
'''

PROTECTED_EDIT = EDIT + '''
.gitignore
```
<<<<<<< SEARCH
__pycache__/
=======
__pycache__/
.aider*
>>>>>>> REPLACE
```
'''


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--port', type=int, default=18234)
    ap.add_argument('--model', default='qwen/test')
    ap.add_argument('--state', default='unloaded')
    ap.add_argument('--log', required=True)
    ap.add_argument('--edit', default='normal', choices=['normal', 'protected'])
    ap.add_argument('--api-key', default='')
    args = ap.parse_args()

    def log(entry):
        with open(args.log, 'a', encoding='utf-8') as f:
            f.write(json.dumps(entry) + '\n')

    class H(BaseHTTPRequestHandler):
        def _send(self, code, body):
            data = json.dumps(body).encode()
            self.send_response(code)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *a):
            pass

        def _auth(self):
            # 'none' (no key required), 'ok', 'missing' or 'wrong'. The key itself is never logged.
            if not args.api_key:
                return 'none'
            h = self.headers.get('Authorization') or ''
            if not h:
                return 'missing'
            return 'ok' if h == 'Bearer ' + args.api_key else 'wrong'

        def do_GET(self):
            auth = self._auth()
            log({'method': 'GET', 'path': self.path, 'auth': auth, 't': time.time()})
            if auth in ('missing', 'wrong'):
                return self._send(401, {'error': 'unauthorized'})
            loaded = args.state.startswith('loaded')
            ctx = int(args.state.split(':')[1]) if loaded else None
            if self.path == '/api/v1/models' and args.state != 'none':
                inst = [{'id': args.model, 'config': {'context_length': ctx}}] if loaded else []
                return self._send(200, {'models': [{'type': 'llm', 'key': args.model, 'loaded_instances': inst}]})
            if self.path == '/api/v0/models' and args.state != 'none':
                m = {'id': args.model, 'type': 'llm', 'state': 'loaded' if loaded else 'not-loaded'}
                if loaded:
                    m['loaded_context_length'] = ctx
                return self._send(200, {'data': [m]})
            if self.path == '/v1/models':
                return self._send(200, {'object': 'list', 'data': [{'id': args.model, 'object': 'model'}]})
            return self._send(404, {'error': 'not found'})

        def do_POST(self):
            n = int(self.headers.get('Content-Length') or 0)
            raw = self.rfile.read(n).decode('utf-8', 'replace') if n else ''
            auth = self._auth()
            log({'method': 'POST', 'path': self.path, 'auth': auth, 't': time.time()})
            if auth in ('missing', 'wrong'):
                return self._send(401, {'error': 'unauthorized'})
            if not self.path.endswith('/chat/completions'):
                return self._send(404, {'error': 'not found'})
            text = PROTECTED_EDIT if args.edit == 'protected' else EDIT
            if 'commit message' in raw.lower():
                text = 'feat: add subtract'
            return self._send(200, {
                'id': 'fake-1', 'object': 'chat.completion', 'created': int(time.time()), 'model': args.model,
                'choices': [{'index': 0, 'message': {'role': 'assistant', 'content': text}, 'finish_reason': 'stop'}],
                'usage': {'prompt_tokens': 10, 'completion_tokens': 10, 'total_tokens': 20},
            })

    ThreadingHTTPServer(('127.0.0.1', args.port), H).serve_forever()


if __name__ == '__main__':
    main()
