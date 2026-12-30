"""Exercise either server: python3 tests/lsp.py path/to/flint or path/to/front --lsp."""

import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time
import unittest


class LanguageServer(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        # A valid outer project must not hide the nearer manifest.
        (self.root / 'flint.toml').write_text('name = "outer"\n')
        (self.root / 'src').mkdir()
        (self.root / 'src/main.fl').write_text('pub fn main() -> Int { 0 }\n')
        self.project = self.root / 'café probe'
        self.src = self.project / 'src'
        self.src.mkdir(parents=True)
        (self.project / 'flint.toml').write_text('name = "probe"\n')
        self.server = subprocess.Popen([FLINT, COMMAND], cwd=self.root,
                                       env=dict(os.environ, PATH=str(self.root)),
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(self.server.stdin.close)
        self.addCleanup(self.server.stdout.close)
        self.addCleanup(self.server.wait, timeout=10)
        self.addCleanup(self.server.kill)
        self.buffer = b''
        self.send('initialize', {'processId': None, 'rootUri': self.root.as_uri(),
                                 'capabilities': {
                                     'general': {'positionEncodings': ['utf-16']},
                                     'textDocument': {'publishDiagnostics': {'versionSupport': True}},
                                 }}, 1)
        caps = self.response(1)['capabilities']
        self.assertEqual(caps.get('positionEncoding', 'utf-16'), 'utf-16')
        sync = caps['textDocumentSync']
        if isinstance(sync, dict):
            self.assertTrue(sync['openClose'])
            self.assertTrue(sync['save'] is True or isinstance(sync['save'], dict))
            sync = sync['change']
        self.assertEqual(sync, 1)  # TextDocumentSyncKind.Full
        self.send('initialized', {})

    def tearDown(self):
        self.send('shutdown', None, 2)
        self.assertIsNone(self.response(2))
        self.send('exit', None)
        self.assertEqual(self.server.wait(timeout=10), 0)
        self.assertFalse((self.project / 'build').exists())
        self.assertFalse((self.root / 'build').exists())

    def send(self, method, params, request_id=None):
        message = {'jsonrpc': '2.0', 'method': method, 'params': params}
        if request_id is not None:
            message['id'] = request_id
        body = json.dumps(message, ensure_ascii=False).encode()
        self.server.stdin.write(f'Content-Length: {len(body)}\r\n\r\n'.encode() + body)
        self.server.stdin.flush()

    def messages(self, expected):
        # One deadline covers partial frames and unrelated notifications alike.
        deadline = time.monotonic() + 10
        last = None
        while time.monotonic() < deadline:
            header, separator, body = self.buffer.partition(b'\r\n\r\n')
            if separator:
                fields = dict(line.lower().split(b':', 1) for line in header.splitlines())
                size = int(fields[b'content-length'])
                if len(body) >= size:
                    self.buffer = body[size:]
                    last = json.loads(body[:size])
                    self.assertEqual(last['jsonrpc'], '2.0')
                    yield last
                    continue
            if not select.select([self.server.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                break
            chunk = os.read(self.server.stdout.fileno(), 65536)
            self.assertTrue(chunk, f'EOF waiting for {expected}; last message: {last}')
            self.buffer += chunk
        self.fail(f'timed out waiting for {expected}; last message: {last}')

    def response(self, request_id):
        for message in self.messages(f'response {request_id}'):
            if message.get('id') == request_id:
                self.assertNotIn('error', message)
                return message['result']

    def open(self, path, version, text):
        self.send('textDocument/didOpen', {'textDocument': {
            'uri': path.as_uri(), 'languageId': 'flint', 'version': version, 'text': text}})

    def change(self, path, version, text):
        self.send('textDocument/didChange', {
            'textDocument': {'uri': path.as_uri(), 'version': version},
            'contentChanges': [{'text': text}]})

    def diagnostics(self, path, version, error=None):
        expected = f'{path.name} v{version}: {error or "clear"}'
        for message in self.messages(expected):
            if message.get('method') != 'textDocument/publishDiagnostics':
                continue
            report = message['params']
            if report['uri'] != path.as_uri() or report.get('version') != version:
                continue
            items = report['diagnostics']
            self.assertLessEqual(len(items), 1, report)
            if not items:
                if error is None:
                    return
            elif error and error in items[0]['message']:
                self.assertEqual(items[0]['severity'], 1)
                return items[0]['range']

    def test_unsaved_rename(self):
        main = self.src / 'main.fl'
        dep = self.src / 'price.fl'
        caller = 'import price\npub fn main() -> Int { price.original() }\n'
        callee = 'pub fn original() -> Int { 42 }\n'
        main.write_text(caller)
        dep.write_text(callee)
        self.open(main, 7, caller.replace('original', 'renamed'))
        self.diagnostics(main, 7, 'renamed')
        self.open(dep, 1, callee.replace('original', 'renamed'))
        self.diagnostics(main, 7)

        # Force a fresh check of the caller after the out-of-order edit.
        self.change(main, 6, caller)
        self.change(dep, 2, callee.replace('original', 'latest'))
        self.diagnostics(main, 7, 'renamed')
        self.change(main, 9, caller.replace('original', 'latest'))
        self.diagnostics(main, 9)
        self.assertEqual(main.read_text(), caller)
        self.assertEqual(dep.read_text(), callee)

        self.send('textDocument/didClose', {'textDocument': {'uri': dep.as_uri()}})
        self.diagnostics(main, 9, 'latest')
        dep.write_text(callee.replace('original', 'latest'))
        self.send('workspace/didChangeWatchedFiles', {'changes': [{'uri': dep.as_uri(), 'type': 2}]})
        self.diagnostics(main, 9)
        dep.write_text(callee)
        main.write_text(caller.replace('original', 'latest'))
        self.send('textDocument/didSave', {'textDocument': {'uri': main.as_uri()}})
        self.diagnostics(main, 9, 'latest')

    def test_utf16_and_recovery(self):
        main = self.src / 'main.fl'
        good = 'pub fn main() -> Int { 0 }\n'
        main.write_text(good)
        # The accented letter and astral character distinguish bytes, scalars and UTF-16.
        prefix = '  let label = "é🪨" '
        self.open(main, 1, 'pub fn main() -> Int {\n' + prefix + 'missing + other\n}\n')
        span = self.diagnostics(main, 1, 'missing')
        column = len(prefix.encode('utf-16-le')) // 2
        self.assertEqual(span['start'], {'line': 1, 'character': column})
        self.assertEqual(span['end']['line'], 1)
        self.assertTrue(column <= span['end']['character'] <= column + len('missing'), span)
        self.change(main, 2, good.replace('0', 'False'))
        self.diagnostics(main, 2, 'type mismatch')
        self.change(main, 3, good)
        self.diagnostics(main, 3)

    def test_manifest_and_cached_parse_error(self):
        main = self.src / 'main.fl'
        manifest = self.project / 'flint.toml'
        self.open(main, 1, 'pub fn main() -> Int { "unfinished')
        first = self.diagnostics(main, 1, 'unterminated string')
        self.open(manifest, 1, 'name = "bad name"')
        self.diagnostics(manifest, 1, 'name')
        self.send('textDocument/didClose', {'textDocument': {'uri': manifest.as_uri()}})
        self.assertEqual(self.diagnostics(main, 1, 'unterminated string'), first)
        self.change(main, 2, 'pub fn main() -> Int { 0 }')
        self.diagnostics(main, 2)
        self.assertFalse(main.exists())
        self.assertEqual(manifest.read_text(), 'name = "probe"\n')

    def test_library(self):
        api = self.src / 'api.fl'
        good = '@export(c, "negative") pub fn below(n: Int) -> Bool { n < 0 }\n'
        api.write_text(good)
        self.open(api, 1, good.replace('n < 0', 'missing'))
        self.diagnostics(api, 1, 'missing')
        self.change(api, 2, good)
        self.diagnostics(api, 2)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    COMMAND = sys.argv.pop(1) if sys.argv[1:2] == ['--lsp'] else 'lsp'
    unittest.main()
