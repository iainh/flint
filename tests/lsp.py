"""Exercise either server: python3 tests/lsp.py path/to/flint or path/to/front --lsp."""

import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from urllib.parse import unquote, urlsplit


def token(text, name, occurrence=0):
    start = -1
    for _ in range(occurrence + 1):
        start = text.index(name, start + 1)
    line = text.count('\n', 0, start)
    prefix = text[text.rfind('\n', 0, start) + 1:start]
    column = len(prefix.encode('utf-16-le')) // 2
    return {'start': {'line': line, 'character': column},
            'end': {'line': line, 'character': column + len(name)}}


def contains(span, position):
    def key(p):
        return p['line'], p['character']
    return key(span['start']) <= key(position) < key(span['end'])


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
                                     'textDocument': {
                                         'publishDiagnostics': {'versionSupport': True, 'relatedInformation': True},
                                         'definition': {'linkSupport': True},
                                         'typeDefinition': {'linkSupport': True},
                                         'documentSymbol': {'hierarchicalDocumentSymbolSupport': True},
                                     },
                                 }}, 1)
        caps = self.response(1)['capabilities']
        self.caps = caps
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

    def frame(self, method, params, request_id=None):
        message = {'jsonrpc': '2.0', 'method': method, 'params': params}
        if request_id is not None:
            message['id'] = request_id
        body = json.dumps(message, ensure_ascii=False).encode()
        return f'Content-Length: {len(body)}\r\n\r\n'.encode() + body

    def send(self, method, params, request_id=None):
        self.server.stdin.write(self.frame(method, params, request_id))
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

    def diagnostics(self, path, version, error=None, *, full=False):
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
                return items[0] if full else items[0]['range']

    def request(self, method, **params):
        self.send(method, params, 3)
        return self.response(3)

    def at(self, method, path, span, **params):
        position = dict(span['start'])
        position['character'] += 1
        return self.request('textDocument/' + method, textDocument={'uri': path.as_uri()},
                            position=position, **params)

    def definition(self, path, span, method='definition'):
        result = self.at(method, path, span)
        if isinstance(result, list):
            self.assertEqual(len(result), 1, result)
            result = result[0]
        self.assertIsInstance(result, dict)
        if 'targetUri' in result:
            return result['targetUri'], result['targetSelectionRange']
        return result['uri'], result['range']

    def navigation_project(self):
        main = self.src / 'main.fl'
        dep = self.src / 'price.fl'
        caller = ('import price\npub fn main() -> Int {\n'
                  '  let label = "é🪨🪨🪨🪨🪨🪨" let band = price.choose()\n'
                  '  price.score(band) + price.score(band)\n}\n')
        callee = ('pub type Band { Low High }\n'
                  '/// Choose the winter rate.\n'
                  'pub fn choose() -> Band { High }\n'
                  'pub fn score(band: Band) -> Int {\n'
                  '  case band { Low -> 1 High -> 2 }\n}\n')
        for path, text in [(main, caller), (dep, callee)]:
            path.write_text(text.replace('choose', 'original').replace('score', 'points'))
        self.open(main, 1, main.read_text())
        self.diagnostics(main, 1)
        self.open(dep, 1, dep.read_text())
        self.diagnostics(dep, 1)
        self.change(dep, 2, callee)
        self.change(main, 2, caller)
        self.diagnostics(main, 2)
        return main, caller, dep, callee

    def test_navigation_capabilities(self):
        for name in ('hover', 'definition', 'typeDefinition', 'references', 'documentHighlight',
                     'documentSymbol', 'workspaceSymbol', 'callHierarchy', 'foldingRange'):
            with self.subTest(provider=name):
                value = self.caps.get(name + 'Provider')
                self.assertTrue(value is True or isinstance(value, dict), self.caps)

    def test_navigation(self):
        main, caller, dep, callee = self.navigation_project()
        local = token(caller, 'band', 1)
        call = token(caller, 'choose')
        for method, source, path, target in [
                ('definition', call, dep, token(callee, 'choose')),
                ('definition', local, main, token(caller, 'band')),
                ('typeDefinition', local, dep, token(callee, 'Band'))]:
            with self.subTest(method=method, source=source):
                uri, span = self.definition(main, source, method)
                self.assertEqual(uri, path.as_uri())
                self.assertTrue(contains(span, target['start']), span)
        for source, expected in [(local, 'Band'), (call, 'winter rate')]:
            with self.subTest(hover=expected):
                contents = self.at('hover', main, source)['contents']
                parts = contents if isinstance(contents, list) else [contents]
                self.assertIn(expected, '\n'.join(p if isinstance(p, str) else p['value'] for p in parts))

    def test_occurrences(self):
        main, caller, dep, callee = self.navigation_project()
        calls = [token(caller, 'score', i) for i in range(2)]
        for include in (False, True):
            with self.subTest(includeDeclaration=include):
                refs = self.at('references', main, calls[0], context={'includeDeclaration': include})
                expected = [(main.as_uri(), span) for span in calls]
                if include:
                    expected.append((dep.as_uri(), token(callee, 'score')))
                self.assertEqual(len(refs), len(expected))
                for uri, span in expected:
                    self.assertTrue(any(r['uri'] == uri and contains(r['range'], span['start'])
                                        for r in refs), refs)
        bands = [token(caller, 'band', i) for i in range(3)]
        highlights = self.at('documentHighlight', main, bands[0])
        self.assertCountEqual([h['range'] for h in highlights], bands)

    def test_symbols_and_folding(self):
        _, _, dep, callee = self.navigation_project()
        doc = {'uri': dep.as_uri()}
        with self.subTest(method='documentSymbol'):
            outline = self.request('textDocument/documentSymbol', textDocument=doc)
            for symbol in outline:
                outline.extend(symbol.get('children', []))
            for name in ('Band', 'choose', 'score'):
                self.assertTrue(any(name in s['name'] and contains(
                    s['selectionRange'] if 'selectionRange' in s else s['location']['range'],
                    token(callee, name)['start']) for s in outline), outline)
        with self.subTest(method='workspace/symbol'):
            symbols = self.request('workspace/symbol', query='choos')
            self.assertTrue(any('choose' in s['name'] and s['location']['uri'] == dep.as_uri()
                                and contains(s['location']['range'], token(callee, 'choose')['start'])
                                for s in symbols), symbols)
        folds = self.request('textDocument/foldingRange', textDocument=doc)
        line = token(callee, 'score')['start']['line']
        self.assertTrue(any(f['startLine'] == line and f['endLine'] in (line + 1, line + 2)
                            for f in folds), folds)

    def test_calls(self):
        main, caller, dep, callee = self.navigation_project()
        calls = [token(caller, 'score', i) for i in range(2)]
        for direction, path, text, name, field, other, target in [
                ('incomingCalls', dep, callee, 'score', 'from', main, 'main'),
                ('outgoingCalls', main, caller, 'main', 'to', dep, 'score')]:
            with self.subTest(direction=direction):
                items = self.at('prepareCallHierarchy', path, token(text, name))
                self.assertEqual(len(items), 1)
                self.assertEqual(items[0]['uri'], path.as_uri())
                edges = self.request('callHierarchy/' + direction, item=items[0])
                ranges = [span for edge in edges if edge[field]['uri'] == other.as_uri()
                          and target in edge[field]['name'] for span in edge['fromRanges']]
                for call in calls:
                    self.assertTrue(any(contains(r, call['start']) for r in ranges), edges)

    def test_incomplete_navigation(self):
        main, caller, dep, callee = self.navigation_project()
        broken = 'fn unfinished() -> Int { "unfinished'
        for version, text, error in [(3, '\n' + callee + broken, 'unterminated string'),
                                     (4, broken + '\n\n' + callee, 'unterminated string'),
                                     (5, callee, None)]:
            with self.subTest(version=version):
                self.change(dep, version, text)
                self.diagnostics(dep, version, error)
                uri, span = self.definition(main, token(caller, 'choose'))
                self.assertEqual(uri, dep.as_uri())
                self.assertTrue(contains(span, token(text, 'choose')['start']), span)

    def test_duplicate_location(self):
        main = self.src / 'main.fl'
        source = ('fn cost() -> Int { 1 }\nfn cost() -> Int { 2 }\n'
                  'pub fn main() -> Int { cost() }\n')
        self.open(main, 1, source)
        item = self.diagnostics(main, 1, 'duplicate declaration', full=True)
        self.assertEqual(item['range']['start']['line'], 1)
        self.assertTrue(any(info['location']['uri'] == main.as_uri() and
                            info['location']['range']['start']['line'] == 0
                            for info in item.get('relatedInformation', [])), item)

    def test_stdlib_definition(self):
        main = self.src / 'main.fl'
        source = 'import flint/string\npub fn main() -> Int { let s = string.concat("a", "b") 0 }\n'
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        uri, span = self.definition(main, token(source, 'concat'))
        target = urlsplit(uri)
        self.assertTrue(target.scheme, uri)
        self.assertNotEqual(uri, main.as_uri())
        if target.scheme == 'file':
            text = Path(unquote(target.path)).read_text()
        else:
            self.assertIn('string', unquote(uri))
            text = (Path(__file__).resolve().parents[1] / 'src/string.fl').read_text()
        self.assertTrue(contains(span, token(text, 'concat')['start']), span)

    def test_c_definition(self):
        if COMMAND == '--lsp':
            self.skipTest('front does not import C headers')
        # Only this test allows the importer to invoke Clang.
        (self.root / 'clang').symlink_to(shutil.which('clang'))
        (self.project / 'flint.toml').write_text('name="probe"\n[c.lib]\nheaders=["api.h"]\n')
        (self.project / 'api.h').write_text('#include "nested.h"\n')
        header = self.project / 'nested.h'
        main = self.src / 'main.fl'
        source = 'import c/lib\n@native_only @no_suspend\npub fn main() -> Int { unsafe { lib.convert(42) } }\n'
        for version in (1, 2):
            text = '\n' * version + 'int other(int);\nint convert(int);\n'
            header.write_text(text)
            (self.open if version == 1 else self.change)(main, version, source)
            self.diagnostics(main, version)
            self.assertEqual(self.definition(main, token(source, 'convert')),
                             (header.as_uri(), token(text, 'convert')))

    def test_superseded_open(self):
        # didOpen starts a check without draining didChange notifications.
        # Queue both atomically so even a fast check sees the replacement.
        uri = (self.src / 'main.fl').as_uri()
        data = self.frame('textDocument/didOpen', {'textDocument': {
            'uri': uri, 'languageId': 'flint', 'version': 1,
            'text': 'pub fn main() -> Int { missing }'}})
        data += self.frame('textDocument/didChange', {
            'textDocument': {'uri': uri, 'version': 2},
            'contentChanges': [{'text': 'pub fn main() -> Int { 42 }'}]})
        fd = self.server.stdin.fileno()
        self.assertLessEqual(len(data), os.fpathconf(fd, 'PC_PIPE_BUF'))
        self.assertEqual(os.write(fd, data), len(data))
        report = next(self.messages('replacement'))['params']
        self.assertEqual((report['uri'], report['version'], report['diagnostics']), (uri, 2, []))

    def test_queued_changes(self):
        main = self.src / 'main.fl'
        other = self.root / 'src/main.fl'
        good = 'pub fn main() -> Int { 0 }\n'
        bad = good.replace('0', 'missing')
        for path in (main, other):
            self.open(path, 1, good)
            self.diagnostics(path, 1)

        def change(version, text, path=main):
            return self.frame('textDocument/didChange', {
                'textDocument': {'uri': path.as_uri(), 'version': version},
                'contentChanges': [{'text': text}]})

        def burst(data):
            # One atomic write queues every frame before the first check.
            fd = self.server.stdin.fileno()
            self.assertLessEqual(len(data), os.fpathconf(fd, 'PC_PIPE_BUF'))
            self.assertEqual(os.write(fd, data), len(data))

        def report(path, version, error=False):
            message = next(self.messages(f'version {version}'))
            self.assertEqual(message['method'], 'textDocument/publishDiagnostics')
            params = message['params']
            self.assertEqual((params['uri'], params['version']), (path.as_uri(), version))
            self.assertEqual(bool(params['diagnostics']), error)

        ranged = self.frame('textDocument/didChange', {
            'textDocument': {'uri': main.as_uri(), 'version': 100},
            'contentChanges': [{'range': {}, 'text': good}]})
        burst(change(2, good) + change(4, bad) + change(3, good) + change(4, good) + ranged
              + self.frame('unknown', {}, 99) + change(5, good)
              + change(2, good, other) + change(6, good))
        report(main, 4, True)
        self.assertEqual(next(self.messages('request barrier'))['id'], 99)
        report(main, 5)
        report(other, 2)
        report(main, 6)

        # The completed edit must publish before we finish the next header
        # or UTF-8 scalar, and the partial bytes must survive that check.
        for v in (7, 9):
            following = change(v + 1, good + '// é\n')
            cut = 8 if v == 7 else following.index('é'.encode()) + 1
            burst(change(v, bad) + following[:cut])
            try:
                report(main, v, True)
            finally:
                burst(following[cut:])
            report(main, v + 1)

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

    def test_dependency_edits(self):
        main = self.src / 'main.fl'
        middle = self.src / 'middle.fl'
        leaf = self.src / 'leaf.fl'
        main.write_text('import middle\n@no_suspend pub fn main() -> Int { middle.value() }\n')
        middle.write_text('import leaf\n@no_suspend pub fn value() -> Int { leaf.value() }\n')
        good = '@no_suspend pub fn value() -> Int { 1 }\n'
        self.open(leaf, 1, good)
        self.diagnostics(leaf, 1)
        self.change(leaf, 2, 'pub fn value() -> Int { 1 }\n')
        self.diagnostics(middle, None, '@no_suspend')
        self.change(leaf, 3, good)
        self.diagnostics(middle, None)
        self.diagnostics(leaf, 3)
        self.change(leaf, 4, '@no_suspend pub fn value() -> Bool { True }\n')
        self.diagnostics(middle, None, 'type mismatch')
        self.change(leaf, 5, good)
        self.diagnostics(middle, None)

    def test_task_import_changes_unchanged_io_contract(self):
        main = self.src / 'main.fl'
        dep = self.src / 'console.fl'
        dep.write_text('import flint/io\npub fn read() -> Nil { let x = io.read_line() Nil }\n')
        serial = 'import console\npub fn main() -> Nil { console.read() }\n'
        self.open(main, 1, serial)
        self.diagnostics(main, 1)
        self.change(main, 2, 'import flint/task\n' + serial)
        self.diagnostics(dep, None, '@native_only')
        self.change(main, 3, serial)
        self.diagnostics(dep, None)
        self.diagnostics(main, 3)

    def test_generic_worker_transfer(self):
        main = self.src / 'main.fl'
        dep = self.src / 'workers.fl'
        dep.write_text('import flint/task\n'
                       'pub fn run(x: a) -> Nil { let rows = task.map([x], fn(_) { 1 }) Nil }\n')
        good = ('import workers\ntype Box { Box(Int) }\nfn id(n: Int) -> Int { n }\n'
                'pub fn main() -> Nil { workers.run(Box(1)) }\n')
        self.open(main, 1, good)
        self.diagnostics(main, 1)
        # First change the representation behind the same nominal signature,
        # then request a new instance of the unchanged generic function.
        for version, bad in [(2, good.replace('Box(Int)', 'Box(fn(Int) -> Int)').replace('Box(1)', 'Box(id)')),
                             (4, good.replace('Box(1)', 'id'))]:
            self.change(main, version, bad)
            self.diagnostics(dep, None, 'shareable')
            self.change(main, version + 1, good)
            self.diagnostics(dep, None)
            self.diagnostics(main, version + 1)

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
