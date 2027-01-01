"""Exercise either server: python3 tests/lsp.py path/to/flint or path/to/front --lsp."""

import json
import os
from pathlib import Path
import queue
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from urllib.parse import unquote, urlsplit
from urllib.request import url2pathname


def token(text, name, occurrence=0):
    start = -1
    for _ in range(occurrence + 1):
        start = text.index(name, start + 1)
    line = text.count('\n', 0, start)
    prefix = text[text.rfind('\n', 0, start) + 1:start]
    column = len(prefix.encode('utf-16-le')) // 2
    return {'start': {'line': line, 'character': column},
            'end': {'line': line, 'character': column + len(name)}}


def uri_path(uri):
    # url2pathname maps file:///D:/x to D:\x on Windows and unquotes.
    return Path(url2pathname(urlsplit(uri).path))


def pipe_buf(fd):
    # Windows has no fpathconf. Python creates pipes with a 4 KiB buffer.
    return os.fpathconf(fd, 'PC_PIPE_BUF') if hasattr(os, 'fpathconf') else 4096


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
        # select() only accepts sockets on Windows. A reader thread works on
        # both; it queues b'' at EOF.
        self.chunks = queue.Queue()
        threading.Thread(target=self.read, daemon=True).start()
        self.send('initialize', {'processId': None, 'rootUri': self.root.as_uri(),
                                 'capabilities': {
                                     'general': {'positionEncodings': ['utf-16']},
                                     'textDocument': {
                                         'publishDiagnostics': {'versionSupport': True, 'relatedInformation': True},
                                         'completion': {'completionItem': {'insertReplaceSupport': True}},
                                         'signatureHelp': {'signatureInformation': {
                                             'activeParameterSupport': True,
                                             'parameterInformation': {'labelOffsetSupport': True},
                                         }},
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
        if self.server.stdin.closed:
            return
        self.send('shutdown', None, 2)
        self.assertIsNone(self.response(2))
        self.send('exit', None)
        self.assertEqual(self.server.wait(timeout=10), 0)
        self.assertFalse((self.project / 'build').exists())
        self.assertFalse((self.root / 'build').exists())

    def read(self):
        stdout = self.server.stdout
        while True:
            try:
                chunk = stdout.read1(65536)
            except (OSError, ValueError):
                chunk = b''
            self.chunks.put(chunk)
            if not chunk:
                return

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
            try:
                chunk = self.chunks.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                break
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

    def diagnostics(self, path, version, error=None, *, full=False, severity=1):
        expected = f'{path.name} v{version}: {error or "clear"}'
        for message in self.messages(expected):
            if message.get('method') != 'textDocument/publishDiagnostics':
                continue
            report = message['params']
            if report['uri'] != path.as_uri() or report.get('version') != version:
                continue
            items = report['diagnostics']
            if not items:
                if error is None:
                    return
            elif error:
                for item in items:
                    if error in item['message']:
                        self.assertEqual(item['severity'], severity)
                        return item if full else item['range']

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

    def actions(self, path, source, selected, kind):
        result = self.request('textDocument/codeAction', textDocument={'uri': path.as_uri()},
                              range=token(source, selected), context={'diagnostics': [], 'only': [kind]})
        self.assertTrue(all(action['kind'] == kind for action in result), result)
        return {action['title']: action['edit']['changes'][path.as_uri()] for action in result}

    def test_quick_fixes(self):
        main = self.src / 'main.fl'
        (self.src / 'price.fl').write_text('pub fn tax() -> Int { 42 }')
        cases = [
            ('pub fn main() -> Int { price.tax() }', 'tax', 'Import price', 'import price'),
            ('import flint/list\npub fn main() -> Int { 0 }', 'list', 'Remove unused import flint/list', ''),
            ('pub fn main() -> Int { case True { True -> 3 } }', 'case', 'Add missing case arms', 'False ->'),
            ('fn f(x: Result(Bool, Int)) -> Int { case x { Ok(True) -> 0 Error(_) -> 1 } }\npub fn main() -> Int { f(Ok(True)) }', 'case', 'Add missing case arms', 'Ok(False) ->'),
            ('type Pair { Pair(Bool, Bool) }\nfn f(p: Pair) -> Int { case p { Pair(True, True) -> 1 Pair(False, False) -> 2 } }\npub fn main() -> Int { f(Pair(True, True)) }', 'case', 'Add missing case arms', 'Pair(False, True) -> 0  Pair(True, False) -> 0'),
            ('fn f(xs: List(Int)) -> Int { case xs { [x] -> x } }\npub fn main() -> Int { f([]) }', 'case', 'Add missing case arms', '[] -> 0  [_, _, .._] -> 0'),
            ('pub fn main() -> Int { missing(2) }', 'missing', 'Create function missing', 'fn missing('),
            ('fn read(t: Thing) -> Int { 1 }\npub fn main() -> Int { 0 }', 'Thing', 'Create type Thing', 'type Thing'),
        ]
        self.open(main, 1, 'pub fn main() -> Int { 0 }')
        for version, (source, word, title, expected) in enumerate(cases, 2):
            with self.subTest(title=title):
                self.change(main, version, source)
                edit, = self.actions(main, source, word, 'quickfix')[title]
                if expected:
                    self.assertIn(expected, edit['newText'])
                else:
                    self.assertEqual(edit['newText'], '')
                    self.assertEqual(edit['range'], {'start': {'line': 0, 'character': 0},
                                                     'end': {'line': 1, 'character': 0}})
        self.assertFalse(main.exists())

    def test_rewrite_signature_and_calls(self):
        self.assertIn('refactor.rewrite', self.caps['codeActionProvider']['codeActionKinds'])
        main = self.src / 'main.fl'
        nested = 'sub(inc(8), inc(2))'
        source = ('fn inc(x) { x + 1 }\nfn sub(a: Int, b: Int) -> Int { a - b }\n'
                  'pub fn main() -> Int { let label = "🪨" let n = ' + nested + ' let m = 2 n + m }')
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        for name, after, value in [('inc', 'inc(x)', ' -> Int'), ('x', 'x', ': Int')]:
            end = token(source, after)['end']
            self.assertEqual(self.actions(main, source, name, 'refactor.rewrite')['Add inferred type annotation'],
                             [{'range': {'start': end, 'end': end}, 'newText': value}])
        self.assertEqual(self.actions(main, source, 'sub', 'refactor.rewrite'), {})
        self.assertEqual(self.actions(main, source, nested, 'refactor.rewrite')['Convert to pipeline'],
                         [{'range': token(source, nested), 'newText': 'inc(8) |> sub(inc(2))'}])
        pipe = '8 |> inc |> sub(inc(2))'
        source = source.replace(nested, pipe)
        self.change(main, 2, source)
        self.assertEqual(self.actions(main, source, pipe, 'refactor.rewrite')['Convert to nested calls'],
                         [{'range': token(source, pipe), 'newText': nested}])
        self.assertEqual(self.actions(main, source, 'inc |> sub(inc(2))', 'refactor.rewrite'), {})

    def test_pipeline_rewrites_keep_meaning(self):
        main = self.src / 'main.fl'
        source = ('import flint/bool\nfn f(a: Int, b: Int) -> Int { a - b }\nfn g(n: Int) -> Int { n * 2 }\n'
                  'fn y() -> Int { 3 }\nfn shout(s: String) -> String { s }\n'
                  'pub fn main() -> Int { let x = 4 let flag = bool.negate(x == 2) '
                  'let r = y() |> f(1, _) |> g let s = "a" <> "b" |> shout '
                  'let p = x |> f(_, 1) let q = x |> f(1, _) |> g let total = p + q + r '
                  'case flag && s == "ab" { True -> total False -> 0 } }')
        self.open(main, 1, source)
        self.diagnostics(main, 1)

        def rewrite(selected, title):
            edits = self.actions(main, source, selected, 'refactor.rewrite')
            return edits[title][0]['newText'] if title in edits else None

        # == binds looser than |>, so the input needs parentheses.
        self.assertEqual(rewrite('bool.negate(x == 2)', 'Convert to pipeline'), '(x == 2) |> bool.negate')
        self.assertEqual(rewrite('x |> f(_, 1)', 'Convert to nested calls'), 'f(x, 1)')
        self.assertEqual(rewrite('x |> f(1, _) |> g', 'Convert to nested calls'), 'g(f(1, x))')
        # The pipe calls y() before it evaluates 1, and the input of shout is "b".
        self.assertIsNone(rewrite('y() |> f(1, _) |> g', 'Convert to nested calls'))
        self.assertIsNone(rewrite('"a" <> "b" |> shout', 'Convert to nested calls'))

    def test_invalid_module_names(self):
        # Qualified names split at the first '.', and "" and 0closures belong
        # to the compiler. Never add such a buffer to the project.
        main = self.src / 'main.fl'
        bad = {self.src / name for name in ('.fl', 'foo.test.fl', '0closures.fl')}
        for path in bad:
            self.open(path, 1, 'pub fn main() -> Int { missing }')
        self.open(main, 1, 'pub fn main() -> Int { 0 }')
        for message in self.messages('main.fl v1: clear'):
            if message.get('method') != 'textDocument/publishDiagnostics':
                continue
            report = message['params']
            self.assertNotIn(report['uri'], {path.as_uri() for path in bad})
            if report['uri'] == main.as_uri() and report.get('version') == 1:
                self.assertEqual(report['diagnostics'], [])
                break

    def test_extract_expression(self):
        main = self.src / 'main.fl'
        source = 'pub fn main() -> Int { let extracted = 3 let x = 5 extracted + x * 2 }\n'
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        self.assertEqual(self.actions(main, source, 'extracted + x', 'refactor.extract'), {})
        edits = self.actions(main, source, 'x * 2', 'refactor.extract')
        self.assertIn('let extracted2 = x * 2', edits['Extract binding'][0]['newText'])
        call, helper = edits['Extract function']
        self.assertEqual(call, {'range': token(source, 'x * 2'), 'newText': 'extracted2(x)'})
        self.assertIn('fn extracted2(x)', helper['newText'])
        self.change(main, 2, source.replace('x * 2', call['newText']) + helper['newText'])
        self.diagnostics(main, 2)

    def test_navigation_capabilities(self):
        for name in ('hover', 'definition', 'typeDefinition', 'references', 'documentHighlight',
                     'documentSymbol', 'workspaceSymbol', 'callHierarchy', 'foldingRange'):
            with self.subTest(provider=name):
                value = self.caps.get(name + 'Provider')
                self.assertTrue(value is True or isinstance(value, dict), self.caps)

    def test_unsaved_formatting(self):
        provider = self.caps.get('documentFormattingProvider')
        self.assertTrue(provider is True or isinstance(provider, dict), self.caps)
        main = self.src / 'main.fl'
        disk = 'pub fn main()->Int{0}'
        main.write_text(disk)

        def edits():
            result = self.request('textDocument/formatting', textDocument={'uri': main.as_uri()},
                                  options={'tabSize': 2, 'insertSpaces': True})
            self.assertEqual(main.read_text(), disk)
            return result

        # No final LF: the end column distinguishes UTF-16 from bytes and scalars.
        source = 'pub fn main()->Int{42}\n// é🪨'
        clean = 'pub fn main() -> Int { 42 }\n// é🪨\n'
        self.open(main, 1, disk)
        self.change(main, 2, source)
        span = {'start': {'line': 0, 'character': 0}, 'end': token(source + '|', '|')['start']}
        self.assertEqual(edits(), [{'range': span, 'newText': clean}])
        self.change(main, 3, clean)
        self.assertEqual(edits(), [])
        self.change(main, 4, 'pub fn main()->Int{')
        self.assertEqual(edits(), [])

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

    def test_documentation_hover(self):
        main, dep = self.src / 'main.fl', self.src / 'price.fl'
        caller = ('import price as rates\npub fn main() -> Nil {\n'
                  '  let band: rates.Band = rates.High\n'
                  '  let total = rates.score(band) + rates.base + rates.extra\n  Nil\n}\n')
        callee = ('//// Prices in €\n//// Per day.\n'
                  '/// A tariff.\n@internal pub type Band {\n  /// Peak.\n  High\n}\n'
                  '@internal\n/// Daily minimum.\npub const base = 1\n'
                  '/// Detached.\n// Implementation detail.\npub const extra = 0\n'
                  '/// Compute.\n///\n///   Example.\n@internal\npub fn score(b: Band) -> Int { 2 }\n'
                  'pub const text = "not docs\n//// inside a string"\n')
        main.write_text(caller)
        dep.write_text(callee)
        self.open(main, 1, caller)
        self.diagnostics(main, 1)

        def docs(word, occurrence=0):
            value = self.at('hover', main, token(caller, word, occurrence))['contents']['value']
            return value.partition('\n\n')[2]

        self.assertEqual(docs('price'), 'Prices in €\nPer day.')
        self.assertEqual(docs('rates', 1), 'Prices in €\nPer day.')
        self.assertEqual(docs('Band'), 'A tariff.')
        self.assertEqual(docs('High'), 'Peak.')
        self.assertEqual(docs('base'), 'Daily minimum.')
        self.assertEqual(docs('extra'), '')
        self.assertEqual(docs('score'), 'Compute.\n\n  Example.')
        self.open(dep, 1, callee.replace('Prices', 'Costs').replace('Compute.', 'Calculate.'))
        self.diagnostics(dep, 1)
        self.assertEqual(docs('price'), 'Costs in €\nPer day.')
        self.assertEqual(docs('score'), 'Calculate.\n\n  Example.')

    def test_index_after_dependency_change(self):
        main, dep = self.src / 'main.fl', self.src / 'price.fl'
        caller = 'import price\npub fn main() -> Int { let rate = price.current() 0 }\n'
        original = 'pub fn current() -> Int { 42 }\n'
        updated = '\n\npub fn current() -> Bool { True }\n'
        dep.write_text(original)
        (self.src / 'other.fl').write_text('import price\npub fn other() -> Nil { let x = price.current() Nil }\n')
        self.open(main, 1, caller)
        self.diagnostics(main, 1)
        call = token(caller, 'current')

        def check_index(text, ty):
            # The caller never changes. A file-local request must refresh its
            # inferred type, then a global search must also find the closed file.
            hints = self.request('textDocument/inlayHint', textDocument={'uri': main.as_uri()},
                                 range=dict(start=token(caller, 'rate')['start'], end=call['end']))
            self.assertEqual([h['label'].strip() for h in hints], [': ' + ty])
            self.assertEqual(self.definition(main, call), (dep.as_uri(), token(text, 'current')))
            refs = self.at('references', main, call, context={'includeDeclaration': False})
            self.assertCountEqual([r['uri'] for r in refs], [main.as_uri(), (self.src / 'other.fl').as_uri()])

        check_index(original, 'Int')
        self.open(dep, 1, updated)
        self.diagnostics(dep, 1)
        check_index(updated, 'Bool')
        self.send('textDocument/didClose', {'textDocument': {'uri': dep.as_uri()}})
        self.diagnostics(dep, None)
        check_index(original, 'Int')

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

    def test_rename_workspace(self):
        self.assertEqual(self.caps['renameProvider'], {'prepareProvider': True})
        main, caller, dep, callee = self.navigation_project()
        call = token(caller, 'score', 1)
        self.assertEqual(self.at('prepareRename', main, call), {'range': call, 'placeholder': 'score'})
        edits = self.at('rename', main, call, newName='rate_2')['changes']
        self.assertEqual(set(edits), {main.as_uri(), dep.as_uri()})
        self.assertEqual(edits[dep.as_uri()], [{'range': token(callee, 'score'), 'newText': 'rate_2'}])
        self.assertCountEqual(edits[main.as_uri()], [
            {'range': token(caller, 'score', i), 'newText': 'rate_2'} for i in range(2)])
        for name in ('', '_', 'fn', 'Other', '3bad', 'a.b', 'x ', 'café', 'choose'):
            with self.subTest(newName=name):
                self.assertIsNone(self.at('rename', main, call, newName=name))
        self.assertIsNone(self.at('prepareRename', main, token(caller, 'price')))

    def test_search_closed_importers(self):
        main = self.src / 'main.fl'
        dep = self.src / 'price.fl'
        closed = self.src / 'sale.fl'
        dep.write_text('pub fn tax() -> Int { 2 }')
        closed.write_text('import price\npub fn total() -> Int { price.tax() }')
        source = 'import price\nimport sale\npub fn main() -> Int { price.tax() + sale.total() }'
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        for name, paths in [('tax', [main, dep, closed]), ('total', [main, closed])]:
            site = token(source, name)
            edits = self.at('rename', main, site, newName='amount')['changes']
            self.assertEqual(set(edits), {path.as_uri() for path in paths})
            refs = self.at('references', main, site, context={'includeDeclaration': True})
            self.assertCountEqual([ref['uri'] for ref in refs], [path.as_uri() for path in paths])

    def test_rename_shadowing(self):
        main = self.src / 'main.fl'
        source = ('import flint/string\nfn add(value: Int) -> Int { value + 1 }\n'
                  'pub fn main() -> Int {\n  let note = string.append("value", "!")\n'
                  '  let value = 3\n  let total = add(value)\n'
                  '  let value = value + total\n  value // value\n}\n')
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        binding = token(source, 'value', 3)
        edits = self.at('rename', main, binding, newName='initial')['changes']
        self.assertEqual(set(edits), {main.as_uri()})
        self.assertCountEqual(edits[main.as_uri()], [
            {'range': token(source, 'value', i), 'newText': 'initial'} for i in (3, 4, 6)])
        for span, name in [(binding, 'total'), (binding, 'add'), (token(source, 'total'), 'value'),
                           (token(source, 'add'), 'value'), (token(source, 'append'), 'combine')]:
            with self.subTest(span=span, name=name):
                self.assertIsNone(self.at('rename', main, span, newName=name))
        self.assertIsNone(self.at('prepareRename', main, token(source, 'append')))

    def test_rename_type_and_constructor(self):
        dep = self.src / 'wrap.fl'
        body = 'pub type Box { Box(Int) Empty }\npub fn make() -> Box { Box(3) }\n'
        dep.write_text(body)
        main = self.src / 'main.fl'
        source = ('import wrap\nfn read(box: wrap.Box) -> Int {\n'
                  '  case box { wrap.Box(num) -> num wrap.Empty -> 0 }\n}\n'
                  'pub fn main() -> Int { read(wrap.make()) }\n')
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        for i, invalid in [(0, 'List'), (1, 'Empty')]:
            with self.subTest(index=i):
                site = token(source, 'Box', i)
                edits = self.at('rename', main, site, newName='Crate')['changes']
                self.assertEqual(edits[main.as_uri()], [{'range': site, 'newText': 'Crate'}])
                self.assertCountEqual(edits[dep.as_uri()], [
                    {'range': token(body, 'Box', j), 'newText': 'Crate'} for j in (i, i + 2)])
                self.assertIsNone(self.at('rename', main, site, newName=invalid))
                self.assertIsNone(self.at('rename', main, site, newName='crate'))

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

    def test_tokens_and_hints(self):
        main = self.src / 'main.fl'
        source = ('import flint/string\npub fn main() -> Nil {\n'
                  '  let text = string.append("é🪨", "b") let equal = text == "x"\n'
                  '  let both = string.append(text, text)\n  Nil\n}\n')
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        doc = {'uri': main.as_uri()}
        provider = self.caps['semanticTokensProvider']
        self.assertTrue(provider['full'])
        legend = provider['legend']
        declaration = 1 << legend['tokenModifiers'].index('declaration')
        data = self.request('textDocument/semanticTokens/full', textDocument=doc)['data']
        line = col = end = 0
        decoded = []
        for i in range(0, len(data), 5):
            delta, offset, length, kind, flags = data[i:i + 5]
            line += delta
            col = offset if delta else col + offset
            self.assertGreaterEqual(col, 0 if delta else end)
            self.assertGreater(length, 0)
            end = col + length
            decoded.append((dict(line=line, character=col), length, legend['tokenTypes'][kind], bool(flags & declaration)))
        self.assertIn((token(source, 'main')['start'], 4, 'function', True), decoded)
        self.assertIn((token(source, 'equal')['start'], 5, 'variable', True), decoded)
        self.assertIn((token(source, 'text', 1)['start'], 4, 'variable', False), decoded)
        self.assertTrue(self.caps['inlayHintProvider'])
        bounds = dict(start=token(source, 'text')['end'], end=token(source, 'Nil', 1)['start'])
        hints = self.request('textDocument/inlayHint', textDocument=doc, range=bounds)
        self.assertEqual([(h['position'], h['label'].strip()) for h in hints], [
            (bounds['start'], ': String'), (token(source, 'equal')['end'], ': Bool'),
            (token(source, 'text', 1)['start'], 'borrow'), (token(source, 'both')['end'], ': String'),
            (token(source, 'text', 2)['start'], 'retain'), (token(source, 'text', 3)['start'], 'transfer')])
        bounds = dict(start=token(source, 'text', 2)['start'], end=token(source, 'text', 3)['start'])
        self.assertEqual(self.request('textDocument/inlayHint', textDocument=doc, range=bounds), hints[-2:-1])

    def test_typing_capabilities(self):
        for name in ('completionProvider', 'signatureHelpProvider'):
            with self.subTest(provider=name):
                self.assertIsInstance(self.caps.get(name), dict, self.caps)

    def complete(self, main, version, marked):
        self.change(main, version, marked.replace('|', ''))
        result = self.request('textDocument/completion', textDocument={'uri': main.as_uri()},
                              position=token(marked, '|')['start'])
        items = result['items'] if isinstance(result, dict) else result
        self.assertTrue(items, marked)
        return items

    def test_local_completion(self):
        main = self.src / 'main.fl'
        source = ('fn other(rate_elsewhere: Int) -> Int { rate_elsewhere }\n'
                  'fn total(rate_base: Int) -> Int {\n'
                  '  let rate_extra = case True {\n'
                  '    True -> { let rate_inner = 2 rate_inner }\n'
                  '    False -> 0\n  }\n'
                  '  let amount = rate_base + rate_extra\n'
                  '  let rate_later = 3\n  amount + rate_later\n}\n'
                  'pub fn main() -> Int { total(1) }\n')
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        marked = source.replace('rate_extra', 'rate_bonus').replace('rate_base + rate_bonus', 'rate_|')
        labels = {item['label'] for item in self.complete(main, 2, marked)}
        self.assertTrue({'rate_base', 'rate_bonus'} <= labels, labels)
        self.assertFalse({'rate_extra', 'rate_later', 'rate_elsewhere', 'rate_inner'} & labels, labels)

    def test_qualified_completion(self):
        main, caller, dep, callee = self.navigation_project()
        self.change(dep, 3, callee + 'fn secret() -> Int { 1 }\ntype Hidden { HiddenBand }\n'
                    'pub opaque type Token { HiddenToken(Int) }\n')
        self.diagnostics(dep, 3)
        marked = caller.split('price.choose')[0] + 'price.|'
        labels = {item['label'].removeprefix('price.') for item in self.complete(main, 3, marked)}
        self.assertTrue({'choose', 'score', 'High', 'Low'} <= labels, labels)
        self.assertFalse({'original', 'points', 'secret', 'HiddenBand', 'HiddenToken'} & labels, labels)
        items = self.complete(main, 4, caller.replace('price.choose', 'price.ch|oose'))
        choice = next(item for item in items if item['label'] == 'choose')
        self.assertEqual(choice['textEdit'], {'range': token(caller, 'choose'), 'newText': 'choose'})

    def test_import_completion(self):
        main, _, _, _ = self.navigation_project()
        for version, marked, expected in [(3, 'import pri|', 'price'),
                                          (4, 'import flint/str|', 'string')]:
            with self.subTest(source=marked):
                labels = {item['label'].split('/')[-1] for item in self.complete(main, version, marked)}
                self.assertIn(expected, labels)

    def test_automatic_import(self):
        main = self.src / 'main.fl'
        (self.src / 'rates.fl').write_text('pub fn winter_rate() -> Int { 42 }\n')
        source = 'import flint/string\npub fn main() -> Int { string.byte_length("é🪨") + 0 }\n'
        main.write_text(source)
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        marked = source.replace('0', 'wint|()')
        items = self.complete(main, 2, marked)
        matches = [item for item in items if item['label'].split('.')[-1] == 'winter_rate']
        self.assertTrue(matches, items)
        item = matches[0]
        self.assertTrue(item.get('additionalTextEdits'), item)
        text = marked.replace('|', '')
        primary = item.get('textEdit', {'range': token(text, 'wint'),
                                        'newText': item.get('insertText', item['label'])})

        # All positions refer to the original UTF-16 buffer, even after the import shifts lines.
        lines = text.splitlines(keepends=True)

        def offset(pos):
            prefix = ''.join(lines[:pos['line']])
            return len(prefix.encode('utf-16-le')) + 2 * pos['character']

        edits = []
        for edit in [primary, *item['additionalTextEdits']]:
            span = edit['range'] if 'range' in edit else edit['replace']
            edits.append((offset(span['start']), offset(span['end']), edit['newText']))
        data = text.encode('utf-16-le')
        limit = len(data)
        for start, end, replacement in sorted(edits, reverse=True):
            self.assertTrue(0 <= start <= end <= limit, edits)
            data = data[:start] + replacement.encode('utf-16-le') + data[end:]
            limit = start
        edited = data.decode('utf-16-le')
        self.assertIn('rates.winter_rate()', edited)
        self.change(main, 3, edited)
        self.diagnostics(main, 3)
        self.assertEqual(main.read_text(), source)

    def test_signature_help(self):
        main = self.src / 'main.fl'
        (self.src / 'rates.fl').write_text('pub fn add(left: Int, right: Int) -> Int { left + right }\n')
        prefix = ('import rates\nfn total(a: Int, b: Int, c: Int) -> Int { a + b + c }\n'
                  'pub fn main() -> Int { total(1, rates.add(')
        self.open(main, 1, prefix + '2, 3), 4) }\n')
        self.diagnostics(main, 1)
        for version, suffix, name, active in [(2, '', 'add', 0), (3, '2, ', 'add', 1),
                                              (4, '2, 3), ', 'total', 2)]:
            with self.subTest(suffix=suffix):
                text = prefix + suffix
                self.change(main, version, text)
                result = self.request('textDocument/signatureHelp', textDocument={'uri': main.as_uri()},
                                      position=token(text + '|', '|')['start'])
                self.assertTrue(result and result['signatures'], result)
                signature = result['signatures'][result.get('activeSignature', 0)]
                self.assertIn(name, signature['label'])
                self.assertEqual(signature.get('activeParameter', result.get('activeParameter', 0)),
                                 active, result)

    def test_labelled_signature_help(self):
        main = self.src / 'main.fl'
        (self.src / 'rates.fl').write_text('pub type Rate { Rate(base: Int, extra: Int) }\n'
                                          'pub fn raise(by amount: Int, from base: Int) { base + amount }\n')
        self.open(main, 1, 'import rates\npub fn main() { rates.raise(1, 2) }\n')
        self.diagnostics(main, 1)
        for version, call, parameter in [(2, 'raise(from: ', 'from base: Int'), (3, 'Rate(extra: ', 'extra: Int')]:
            text = 'import rates\npub fn main() { rates.' + call
            self.change(main, version, text)
            result = self.request('textDocument/signatureHelp', textDocument={'uri': main.as_uri()},
                                  position=token(text + '|', '|')['start'])
            signature = result['signatures'][0]
            self.assertEqual(signature['parameters'][1]['label'], parameter)
            self.assertEqual(result['activeParameter'], 1)

    def test_deprecation_clears_after_edit(self):
        main = self.src / 'main.fl'
        source = ('@deprecated("Use current instead") fn old() { 1 }\n'
                  'fn current() { 2 }\npub fn main() { old() }\n')
        self.open(main, 1, source)
        warning = self.diagnostics(main, 1, 'Use current instead', full=True, severity=2)
        self.assertEqual(warning['range'], token(source, 'old', 1))
        self.assertIn(2, warning['tags'])
        self.change(main, 2, source.replace('{ old() }', '{ current() }'))
        self.diagnostics(main, 2)

    def test_assertion_proof_after_edit(self):
        main = self.src / 'main.fl'
        source = 'pub fn main() {\n  let limit = 3 * 4\n  assert limit >= 12\n}\n'
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        self.change(main, 2, source.replace('3 * 4', '3 * 3'))
        item = self.diagnostics(main, 2, 'assertion is always false', full=True)
        self.assertEqual(item['code'], 'false_assertion')
        self.assertEqual(item['range'], token(source, 'assert'))
        self.change(main, 3, source)
        self.diagnostics(main, 3)

    def test_todo_warning(self):
        main = self.src / 'main.fl'
        source = 'pub fn main() -> Int { todo as "finish this" }\n'
        self.open(main, 1, source)
        warning = self.diagnostics(main, 1, 'todo', full=True, severity=2)
        self.assertEqual(warning['range'], token(source, 'todo'))
        self.assertNotIn(2, warning.get('tags', []))
        self.change(main, 2, source.replace('todo', 'panic'))
        self.diagnostics(main, 2)

    def test_duplicate_location(self):
        main = self.src / 'main.fl'
        source = ('fn cost() -> Int { 1 }\nfn cost() -> Int { 2 }\n'
                  'pub fn main() -> Int { cost() }\n')
        self.open(main, 1, source)
        item = self.diagnostics(main, 1, 'duplicate declaration', full=True)
        self.assertEqual(item['code'], 'duplicate_declaration')
        self.assertEqual(item['range']['start']['line'], 1)
        self.assertTrue(any(info['location']['uri'] == main.as_uri() and
                            info['location']['range']['start']['line'] == 0
                            for info in item.get('relatedInformation', [])), item)

    def test_unclosed_delimiter_related_information(self):
        main = self.src / 'main.fl'
        cases = [
            ('pub fn main() -> Int {\n  let x = 1\n  x\n', "expected '}' in function", "'{' opened here", 0, 21),
            ('pub fn main() -> List(Int) {\n  [1, 2, 3\n}\n', "expected ']' in list", "'[' opened here", 1, 2),
            ('pub fn main() -> String {\n  let s = "hello\n  s\n}\n', 'unterminated string', 'reached end of file without closing \'"\'', 4, 0),
        ]
        for version, (source, expected_msg, expected_rel, rel_line, rel_col) in enumerate(cases, 1):
            with self.subTest(msg=expected_msg):
                if version == 1:
                    self.open(main, version, source)
                else:
                    self.change(main, version, source)
                item = self.diagnostics(main, version, expected_msg, full=True)
                self.assertEqual(item['code'], 'syntax_error')
                related = item.get('relatedInformation', [])
                self.assertEqual(len(related), 1, item)
                self.assertEqual(related[0]['message'], expected_rel)
                self.assertEqual(related[0]['location']['uri'], main.as_uri())
                self.assertEqual(related[0]['location']['range']['start']['line'], rel_line)
                self.assertEqual(related[0]['location']['range']['start']['character'], rel_col)

    def test_stdlib_definition(self):
        main = self.src / 'main.fl'
        source = 'import flint/string\npub fn main() -> Int { let s = string.append("a", "b") 0 }\n'
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        uri, span = self.definition(main, token(source, 'append'))
        target = urlsplit(uri)
        self.assertTrue(target.scheme, uri)
        self.assertNotEqual(uri, main.as_uri())
        if target.scheme == 'file':
            text = uri_path(uri).read_text()
        else:
            self.assertIn('string', unquote(uri))
            text = (Path(__file__).resolve().parents[1] / 'src/string.fl').read_text()
        decl = token(text, 'pub fn append')
        decl_name = {'line': decl['start']['line'], 'character': decl['start']['character'] + len('pub fn ')}
        self.assertTrue(contains(span, decl_name), span)

    def test_stdlib_docs_and_sources(self):
        main = self.src / 'main.fl'
        source = (
            'import flint/dynamic\n'
            'import flint/dynamic/decode\n'
            'import flint/io\n'
            'import flint/string\n'
            '@native_only pub fn main() -> Nil {\n'
            '  let s = string.append("a", "b")\n'
            '  let _ = decode.run(dynamic.string(s), decode.string)\n'
            '  io.println(s)\n'
            '}\n'
        )
        self.open(main, 1, source)
        self.diagnostics(main, 1)

        # Hover renders Markdown with fenced Flint signatures and stdlib docs/examples.
        for word, occ, expected in [
            ('flint/string', 0, 'UTF-8 string operations'),
            ('flint/io', 0, 'Standard input, standard output'),
            ('flint/dynamic/decode', 0, 'Composable decoders'),
            ('append', 0, 'Appends `second` to the end of `first`'),
            ('run', 0, 'Runs `decoder` on `data`'),
            ('println', 0, 'Writes `text` followed by a newline'),
        ]:
            with self.subTest(hover=word):
                hover = self.at('hover', main, token(source, word, occ))
                self.assertIsNotNone(hover, word)
                contents = hover['contents']
                self.assertEqual(contents['kind'], 'markdown', contents)
                self.assertTrue(contents['value'].startswith('```flint\n'), contents)
                self.assertIn(expected, contents['value'])
                self.assertIn('```flint', contents['value'].partition('\n\n')[2])

        # Go-to-definition resolves nested stdlib modules (dynamic/decode.fl) and io.fl on disk.
        for word, suffix, decl_prefix in [
            ('run', 'dynamic/decode.fl', 'pub fn run'),
            ('println', 'io.fl', 'pub fn println'),
        ]:
            with self.subTest(definition=word):
                uri, span = self.definition(main, token(source, word))
                target = uri_path(uri)
                self.assertTrue(target.as_posix().endswith(suffix), uri)
                self.assertTrue(target.is_file(), target)
                text = target.read_text()
                decl = token(text, decl_prefix)
                decl_name = {'line': decl['start']['line'], 'character': decl['start']['character'] + len('pub fn ')}
                self.assertTrue(contains(span, decl_name), span)

        # Completion items carry Markdown documentation for functions and module imports.
        items = self.complete(main, 2, source.replace('io.println(s)', 'io.pri|'))
        println_item = next(i for i in items if i['label'] == 'println')
        self.assertEqual(println_item['documentation']['kind'], 'markdown')
        self.assertIn('Writes `text` followed by a newline', println_item['documentation']['value'])

        imp_items = self.complete(main, 3, source.replace('import flint/string', 'import flint/str|'))
        str_item = next(i for i in imp_items if i['label'] == 'flint/string')
        self.assertEqual(str_item['documentation']['kind'], 'markdown')
        self.assertIn('UTF-8 string operations', str_item['documentation']['value'])

        # Signature help includes Markdown documentation for stdlib functions including flint/io.
        sig_src = source.split('io.println(')[0] + 'io.println('
        self.change(main, 4, sig_src)
        sig = self.request('textDocument/signatureHelp', textDocument={'uri': main.as_uri()},
                           position=token(sig_src + '|', '|')['start'])
        self.assertTrue(sig and sig['signatures'], sig)
        self.assertEqual(sig['signatures'][0]['documentation']['kind'], 'markdown')
        self.assertIn('Writes `text` followed by a newline', sig['signatures'][0]['documentation']['value'])

    def test_standalone_stdlib_navigation(self):
        # Resolve installed stdlib source relative to the server binary without opening any project.
        candidates = [
            FLINT.parent / 'src/list.fl',
            FLINT.parent.parent / 'lib/flint/list.fl',
            FLINT.parent.parent / 'lib64/flint/list.fl',
            FLINT.parent.parent.parent / 'src/list.fl',
        ]
        stdlib_list = next((Path(os.path.normpath(p)) for p in candidates if p.is_file()), None)
        self.assertIsNotNone(stdlib_list, candidates)
        text = stdlib_list.read_text()
        doc = {'uri': stdlib_list.as_uri()}

        symbols = self.request('textDocument/documentSymbol', textDocument=doc)
        names = {s['name'] for s in symbols}
        self.assertTrue({'map', 'fold', 'filter', 'reverse'} <= names, names)

        decl = token(text, 'pub fn reverse')
        pos = {'line': decl['start']['line'], 'character': decl['start']['character'] + len('pub fn ')}
        hover = self.request('textDocument/hover', textDocument=doc, position=pos)
        self.assertIsNotNone(hover)
        self.assertEqual(hover['contents']['kind'], 'markdown')
        self.assertIn('reverse', hover['contents']['value'])

        # Jumping from a reference to another stdlib module inside list.fl resolves its installed file.
        order_ref = token(text, 'order.Order')
        order_pos = {'line': order_ref['start']['line'], 'character': order_ref['start']['character'] + len('order.')}
        defn = self.request('textDocument/definition', textDocument=doc, position=order_pos)
        self.assertIsNotNone(defn)
        item = defn[0] if isinstance(defn, list) else defn
        target = uri_path(item.get('uri', item.get('targetUri')))
        self.assertTrue(target.as_posix().endswith('order.fl'), item)
        self.assertTrue(target.is_file(), target)

    def test_c_definition(self):
        # Only this test allows the importer to invoke Clang. Windows searches
        # PATH for clang.exe.
        (self.root / ('clang.exe' if os.name == 'nt' else 'clang')).symlink_to(shutil.which('clang'))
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
        self.assertLessEqual(len(data), pipe_buf(fd))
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
            self.assertLessEqual(len(data), pipe_buf(fd))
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

    def test_truncated_header_at_end(self):
        # The check after an edit polls without blocking and keeps the partial
        # header line. End of input then truncates that header.
        main = self.src / 'main.fl'
        good = 'pub fn main() -> Int { 0 }\n'
        self.open(main, 1, good)
        self.diagnostics(main, 1)
        data = self.frame('textDocument/didChange', {
            'textDocument': {'uri': main.as_uri(), 'version': 2},
            'contentChanges': [{'text': good}]}) + b'Content-Le'
        fd = self.server.stdin.fileno()
        self.assertLessEqual(len(data), pipe_buf(fd))
        self.assertEqual(os.write(fd, data), len(data))
        self.diagnostics(main, 2)
        self.server.stdin.close()
        self.assertEqual(self.server.wait(timeout=10), 1)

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

    def test_imported_proof_after_body_edit(self):
        main = self.src / 'main.fl'
        dep = self.src / 'maths.fl'
        main.write_text('import maths\npub fn main() { assert maths.bump(3) == 4 }\n')
        good = 'pub fn bump(n: Int) -> Int { n + 1 }\n'
        self.open(dep, 1, good)
        self.diagnostics(dep, 1)
        self.change(dep, 2, good.replace('+ 1', '+ 2'))
        self.diagnostics(main, None, 'assertion is always false')
        self.change(dep, 3, good)
        self.diagnostics(main, None)
        self.diagnostics(dep, 3)

    def test_imported_constant_and_alias_edits(self):
        main = self.src / 'main.fl'
        dep = self.src / 'config.fl'
        main.write_text('import config.{type Size, width as w}\n'
                        'pub fn main() { let n: Size = w n + 1 }\n')
        good = 'pub type Size = Int\npub const width = 7\n'
        self.open(dep, 1, good)
        self.diagnostics(dep, 1)
        for version, bad in [(2, good.replace('Int', 'Bool')), (4, good.replace('7', 'True'))]:
            self.change(dep, version, bad)
            self.diagnostics(main, None, 'type mismatch')
            self.change(dep, version + 1, good)
            self.diagnostics(main, None)
            self.diagnostics(dep, version + 1)

    def test_inferred_dependency_edits(self):
        main = self.src / 'main.fl'
        middle = self.src / 'middle.fl'
        leaf = self.src / 'leaf.fl'
        main.write_text('import middle\npub fn main() -> Int { middle.value() + 1 }\n')
        middle.write_text('import leaf\npub fn value() { leaf.value() }\n')
        good = 'pub fn value() { 1 }\n'
        self.open(leaf, 1, good)
        self.diagnostics(leaf, 1)
        self.change(leaf, 2, 'pub fn value() { True }\n')
        self.diagnostics(main, None, 'type mismatch')
        self.change(leaf, 3, good)
        self.diagnostics(main, None)
        self.diagnostics(leaf, 3)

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
        error = self.diagnostics(middle, None, '@no_suspend', full=True)
        self.assertIn('cannot wait', error['message'])
        self.change(leaf, 3, good)
        self.diagnostics(middle, None)
        self.diagnostics(leaf, 3)
        self.change(leaf, 4, '@no_suspend pub fn value() -> Bool { True }\n')
        self.diagnostics(middle, None, 'type mismatch')
        self.change(leaf, 5, good)
        self.diagnostics(middle, None)
        self.diagnostics(leaf, 5)

        # Returning to the caller promotes its dependencies. A second edit
        # should check only that caller, not rebuild the entire project.
        caller = main.read_text()
        self.open(main, 1, caller)
        self.diagnostics(main, 1)
        self.change(main, 2, caller.replace('middle.value()', 'middle.value() + 7'))
        self.diagnostics(main, 2)
        report = self.request('flint/checkStats', textDocument={'uri': main.as_uri()})
        self.assertEqual(report['checked'], 1)
        self.change(leaf, 6, good.replace('pub ', ''))
        self.diagnostics(middle, None, 'private')
        self.change(leaf, 7, good)
        self.diagnostics(middle, None)
        self.diagnostics(leaf, 7)
        self.change(main, 3, caller)
        self.diagnostics(main, 3)
        self.change(leaf, 8, good.replace('@no_suspend ', ''))
        self.diagnostics(middle, None, '@no_suspend')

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
            error = self.diagnostics(dep, None, 'shareable', full=True)
            self.assertIn('Pass immutable data', error['message'])
            self.change(main, version + 1, good)
            self.diagnostics(dep, None)
            self.diagnostics(main, version + 1)

        # Removing the call must also retire its worker-transfer check.
        changed = good.replace('Box(Int)', 'Box(fn(Int) -> Int)')
        self.change(main, 6, changed.replace('workers.run(Box(1))', 'Nil').replace('import workers\n', ''))
        self.diagnostics(main, 6)
        self.change(main, 7, changed.replace('Box(1)', 'Box(id)'))
        self.diagnostics(dep, None, 'shareable')

    def lint_report(self, path, version):
        for message in self.messages(f'{path.name} v{version} lint'):
            if message.get('method') != 'textDocument/publishDiagnostics':
                continue
            report = message['params']
            if report['uri'] == path.as_uri() and report.get('version') == version:
                return report['diagnostics']

    def test_lint_fixes(self):
        main = self.src / 'main.fl'
        source = ('import flint/string\nimport flint/int\n\n'
                  'fn add(x, y) { x + y }\n\nfn same(x) { x }\n\nfn wrap(s) { [s] }\n\n'
                  'pub fn main() -> Int {\n  let _ = wrap("🙂")\n  add(int.absolute_value(1), same(2))\n}\n')
        # The CLI fix on a saved copy is the reference for every editor edit.
        main.write_text(source)
        copy = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, copy)
        shutil.copytree(self.project, copy, dirs_exist_ok=True)
        subprocess.run([FLINT, 'lint', '--fix'], cwd=copy, check=True, capture_output=True)
        default_fixed = (copy / 'src/main.fl').read_text()
        (copy / 'src/main.fl').write_text(source)
        subprocess.run([FLINT, 'lint', '--warn', 'missing_annotation', '--fix'], cwd=copy, check=True, capture_output=True)
        expected = (copy / 'src/main.fl').read_text()
        self.assertNotEqual(default_fixed, expected)
        self.assertNotEqual(expected, source)
        # A didChange queued behind didOpen cancels the first check: its
        # findings and fixes for the older text must never appear.
        older = 'import flint/list\n' + source.replace('fn same(x) { x }', 'fn same(z: Int) -> Int { z }')
        data = self.frame('textDocument/didOpen', {'textDocument': {
            'uri': main.as_uri(), 'languageId': 'flint', 'version': 1, 'text': older}})
        data += self.frame('textDocument/didChange', {
            'textDocument': {'uri': main.as_uri(), 'version': 2}, 'contentChanges': [{'text': source}]})
        fd = self.server.stdin.fileno()
        self.assertLessEqual(len(data), pipe_buf(fd))
        self.assertEqual(os.write(fd, data), len(data))
        for message in self.messages('main v2 lint'):
            params = message.get('params', {})
            if message.get('method') != 'textDocument/publishDiagnostics' or params['uri'] != main.as_uri():
                continue
            self.assertEqual(params['version'], 2, message)
            self.assertEqual([(d['code'], d['range']['start']['line']) for d in params['diagnostics']], [('unused_import', 0)])
            break

        def at(text, needle, skip=0):
            i = text.index(needle) + skip
            line = text.count('\n', 0, i)
            column = len(text[text.rfind('\n', 0, i) + 1:i].encode('utf-16-le')) // 2
            return {'line': line, 'character': column}

        def actions(kind, start, end=None):
            result = self.request('textDocument/codeAction', textDocument={'uri': main.as_uri()},
                                  range={'start': start, 'end': end or start}, context={'diagnostics': [], 'only': [kind]})
            out = {}
            for action in result:
                edit = action['edit']
                # Clients that support versioned edits refuse stale ones.
                self.assertEqual(edit['documentChanges'][0]['textDocument'], {'uri': main.as_uri(), 'version': 2})
                self.assertEqual(edit['documentChanges'][0]['edits'], edit['changes'][main.as_uri()])
                out[action['title']] = edit['changes'][main.as_uri()]
            return out

        removal = actions('quickfix', at(source, 'flint/string'))
        self.assertEqual(list(removal), ['Remove unused import flint/string'])
        self.assertEqual(actions('quickfix', at(source, 'flint/int')), {})
        edits = list(removal['Remove unused import flint/string'])
        for needle, skip in [('add(x', 0), ('add(x', 4), ('x, y', 3), ('same(x', 5), ('same(x', 0), ('wrap(s', 5), ('wrap(s', 2)]:
            found = actions('refactor.rewrite', at(source, needle, skip))
            edits += found['Add inferred type annotation']
        # Every edit is disjoint; applying them all matches `lint --fix`.
        def offset(p):
            lines = source.split('\n')
            prefix = '\n'.join(lines[:p['line']]) + ('\n' if p['line'] else '')
            units = lines[p['line']].encode('utf-16-le')[:2 * p['character']].decode('utf-16-le')
            return len(prefix) + len(units)
        def apply(edits):
            unique = {(offset(e['range']['start']), offset(e['range']['end']), e['newText']) for e in edits}
            out = source
            for start, end, text in sorted(unique, reverse=True):
                out = out[:start] + text + out[end:]
            return out
        fixed = apply(edits)
        self.assertEqual(fixed, expected)

        # Fix all applies what the policy enables, as `lint --fix` does.
        def fix_all(kind='source.fixAll'):
            result = self.request('textDocument/codeAction', textDocument={'uri': main.as_uri()},
                                  range={'start': at(source, 'fn add'), 'end': at(source, 'fn add')},
                                  context={'diagnostics': [], 'only': [kind]})
            self.assertEqual([(a['title'], a['kind']) for a in result], [('Apply safe lint fixes', 'source.fixAll.flint')])
            edit = result[0]['edit']
            self.assertEqual(edit['documentChanges'][0]['textDocument']['version'], 2)
            return apply(edit['changes'][main.as_uri()])
        self.assertIn('source.fixAll.flint', self.caps['codeActionProvider']['codeActionKinds'])
        self.assertEqual(fix_all(), default_fixed)
        manifest = self.project / 'flint.toml'
        self.open(manifest, 1, 'name = "probe"\n[lint]\nmissing_annotation = "warn"\n')
        self.assertIn('missing_annotation', [d['code'] for d in self.lint_report(main, 2)])
        self.assertEqual(fix_all('source.fixAll.flint'), expected)
        self.send('textDocument/didClose', {'textDocument': {'uri': manifest.as_uri()}})
        self.assertNotIn('missing_annotation', [d['code'] for d in self.lint_report(main, 2)])
        self.assertEqual(fix_all(), default_fixed)
        # A second pass finds nothing to fix.
        self.change(main, 3, fixed)
        self.assertEqual(self.lint_report(main, 3), [])
        self.assertEqual(actions('refactor.rewrite', at(fixed, 'add')), {})
        self.assertEqual(actions('quickfix', {'line': 0, 'character': 0}, {'line': 20, 'character': 0}), {})
        # After a type error, syntax rules still report and fix; typed ones wait.
        broken = 'import flint/list\n' + fixed.replace('same(2))', 'same(2)) + True')
        self.change(main, 4, broken)
        report = self.lint_report(main, 4)
        self.assertEqual([(d.get('source'), d['code']) for d in report][1:], [('flint lint', 'unused_import')])
        self.assertEqual(report[0]['severity'], 1)
        found = self.request('textDocument/codeAction', textDocument={'uri': main.as_uri()},
                           range={'start': at(broken, 'flint/list'), 'end': at(broken, 'flint/list')},
                           context={'diagnostics': [], 'only': ['quickfix']})
        self.assertEqual([a['title'] for a in found], ['Remove unused import flint/list'])
        self.assertEqual(found[0]['edit']['documentChanges'][0]['textDocument']['version'], 4)
        # Like the CLI, wait for imports to resolve before suggesting removals.
        self.change(main, 5, 'import unknown_module\n' + fixed)
        report = self.lint_report(main, 5)
        self.assertEqual([d['severity'] for d in report], [1], report)
        self.assertIn('unknown_module', report[0]['message'])
        self.change(main, 6, 'import flint/list\n' + fixed)
        self.assertEqual([d['code'] for d in self.lint_report(main, 6)], ['unused_import'])

    def test_lint_diagnostics(self):
        main = self.src / 'main.fl'
        dep = self.src / 'helper.fl'
        manifest = self.project / 'flint.toml'
        dep.write_text('pub fn value() -> Int { 1 }\n')
        other = self.src / 'other.fl'
        other.write_text('fn noisy() -> Result(Int, Nil) { Ok(1) }\npub fn run() -> Int {\n  noisy()\n  1\n}\n')
        source = ('import flint/string\nimport helper\n'
                  'fn parse(s: String) -> Result(Int, Nil) { Ok(1) }\n'
                  'pub fn main() -> Int { let s = "🙂é" parse(s) helper.value() }\n')
        self.open(main, 1, source)
        items = self.lint_report(main, 1)
        self.assertEqual([(d['code'], d['severity'], d['source']) for d in items],
                         [('unused_import', 2, 'flint lint'), ('discarded_result', 2, 'flint lint')])
        self.assertEqual(items[0]['range'], {'start': {'line': 0, 'character': 0}, 'end': {'line': 0, 'character': 19}})
        # Columns count UTF-16 code units: the emoji takes two.
        start = len('pub fn main() -> Int { let s = "') + 2 + 1 + len('" ')
        self.assertEqual(items[1]['range'], {'start': {'line': 3, 'character': start},
                                             'end': {'line': 3, 'character': start + len('parse(s)')}})
        self.assertIn('Ok(value)', items[1]['message'])
        # Unsaved edits clear the warning. A superseded revision never
        # publishes after the newer one, and unchanged modules keep theirs.
        fixed = source.replace('import flint/string\n', '').replace('parse(s) ', 'let _ = parse(s) ')
        self.change(main, 2, source.replace('parse(s) ', ''))
        self.change(main, 3, fixed)
        self.assertEqual(self.lint_report(main, 3), [])
        self.send('textDocument/hover', {'textDocument': {'uri': main.as_uri()}, 'position': {'line': 0, 'character': 0}}, 9)
        for message in self.messages('hover after v3'):
            if message.get('id') == 9:
                break
            params = message.get('params', {})
            if message.get('method') == 'textDocument/publishDiagnostics' and params['uri'] == main.as_uri():
                self.assertEqual(params.get('version'), 3, message)
            if message.get('method') == 'textDocument/publishDiagnostics' and params['uri'] == other.as_uri():
                self.assertEqual([d['code'] for d in params['diagnostics']], ['discarded_result'])
        self.assertFalse(main.exists())
        # A dependency's unsaved signature change affects its callers.
        self.open(dep, 1, 'pub fn value() -> Result(Int, Nil) { Ok(1) }\n')
        caller = fixed.replace('helper.value() }', 'helper.value()\n  0 }')
        self.change(main, 4, caller)
        self.assertEqual([d['code'] for d in self.lint_report(main, 4)], ['discarded_result'])
        # Cached findings for an unchanged caller follow its dependency both ways.
        for version, signature, codes in [(2, 'pub fn value() -> Int { 1 }\n', []),
                                          (3, 'pub fn value() -> Result(Int, Nil) { Ok(1) }\n', ['discarded_result'])]:
            self.change(dep, version, signature)
            self.assertEqual([d['code'] for d in self.lint_report(main, 4)], codes, version)
        # Manifest changes take effect without saving, including denial.
        self.open(manifest, 1, 'name = "probe"\n[lint]\ncorrectness = "deny"\n')
        self.change(main, 5, caller)
        self.assertEqual([(d['code'], d['severity']) for d in self.lint_report(main, 5)], [('discarded_result', 1)])
        self.change(manifest, 2, 'name = "probe"\n[lint]\ncorrectness = "loud"\n')
        self.assertEqual([d['message'] for d in self.lint_report(manifest, 2)][0].split('\n')[0],
                         "invalid lint level 'loud' for 'correctness'")
        self.send('textDocument/didClose', {'textDocument': {'uri': manifest.as_uri()}})
        self.change(main, 6, caller.replace('helper.value()\n', 'let _ = helper.value()\n'))
        self.assertEqual(self.lint_report(main, 6), [])
        self.assertEqual(manifest.read_text(), 'name = "probe"\n')

    def test_resident_result_types(self):
        main = self.src / 'main.fl'
        source = ('fn first() -> Int { let n = 1 0 }\n'
                  'fn keep() -> Result(Int, String) { Ok(7) }\n'
                  'pub fn main() -> Int { case keep() { Ok(n) -> n Error(_) -> first() } }\n')
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        # Introduce another Result layout before the cached function, then
        # change the cached signature without touching its caller.
        edited = source.replace('let n = 1', 'let n = case True { True -> Ok(False) False -> Error(2) }')
        self.change(main, 2, edited)
        self.diagnostics(main, 2)
        self.change(main, 3, edited.replace('Result(Int, String)', 'Result(Bool, String)').replace('Ok(7)', 'Ok(True)'))
        self.diagnostics(main, 3, 'type mismatch')
        self.change(main, 4, source)
        self.diagnostics(main, 4)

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
        self.assertEqual(span['end'], {'line': 1, 'character': column + len('missing')})
        self.change(main, 2, good.replace('0', 'False'))
        self.diagnostics(main, 2, 'type mismatch')
        self.change(main, 3, good)
        self.diagnostics(main, 3)

    def test_check_stats(self):
        main = self.src / 'main.fl'
        dep = self.src / 'price.fl'
        source = 'import price\npub fn main() -> Int { price.get() }\n'
        price = 'pub fn get() -> Int { 42 }\n'
        dep.write_text(price)

        def stats(path=main):
            return self.request('flint/checkStats', textDocument={'uri': path.as_uri()})

        self.assertIsNone(stats())
        self.open(main, 1, source)
        self.diagnostics(main, 1)
        cold = stats()
        self.assertIs(cold['ok'], True)
        self.assertGreater(cold['elapsedNs'], 0)
        self.assertEqual(cold['parsedFiles'], 2)
        self.assertEqual(cold['unit'], 'modules' if COMMAND == '--lsp' else 'functions')
        self.assertEqual(cold['checked'], 2)
        self.assertIn('cold', cold['reason'])
        self.assertIsNone(stats(dep))  # Not open, even though it was parsed.
        self.assertEqual(stats(), cold)  # Reading the report never starts a check.

        self.change(main, 2, source)
        self.diagnostics(main, 2)
        warm = stats()
        self.assertEqual(warm['parsedFiles'], 0)
        self.assertEqual(warm['checked'], 1 if COMMAND == '--lsp' else 0)
        self.assertIn('reused', warm['reason'])

        self.open(dep, 1, price.replace('42', '43'))
        self.diagnostics(dep, 1)
        edited = stats(dep)
        self.assertEqual(stats(), edited)  # Last completed check for the project.
        self.assertEqual(edited['parsedFiles'], 1)
        self.assertEqual(edited['checked'], 2 if COMMAND == '--lsp' else 1)
        self.assertIn('inputs changed' if COMMAND == '--lsp' else 'body and dependencies', edited['reason'])

        self.change(main, 3, source.replace('price.get()', 'price.get() + 1'))
        self.diagnostics(main, 3)
        if COMMAND == '--lsp':
            self.assertIn('reused', stats()['reason'])

        self.change(main, 4, 'pub fn main() -> Int { "unfinished')
        self.diagnostics(main, 4, 'unterminated string')
        failed = stats()
        self.assertIs(failed['ok'], False)
        self.assertEqual(failed['parsedFiles'], 1)
        self.assertEqual(failed['checked'], 0)
        self.assertIn('failed', failed['reason'])
        self.send('textDocument/didClose', {'textDocument': {'uri': main.as_uri()}})
        self.assertIsNone(stats())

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

    def test_aliases_labels_and_patterns(self):
        dep = self.src / 'dep.fl'
        dep_src = (
            'pub type Cents = Int\n'
            'pub type Box { Box(value: Cents, tag: String) Empty }\n'
            'pub fn add_fee(amount base: Cents, fee extra: Cents) -> Cents { base + extra }\n'
        )
        dep.write_text(dep_src)
        main = self.src / 'main.fl'
        main_src = (
            'import dep.{type Cents as Money, type Box as Crate, Box as MakeBox, add_fee as with_fee} as d\n'
            'pub fn work(item: Crate, limit: Money) -> Int {\n'
            '  let amount = 10\n'
            '  let fee = 2\n'
            '  let total = with_fee(amount: // keep this comment\n'
            '    , fee: fee)\n'
            '  let updated = case item {\n'
            '    MakeBox(value: v, tag:) as whole if v > limit -> {\n'
            '      let copy = d.Box(..whole, value: v + total)\n'
            '      copy.value\n'
            '    }\n'
            '    MakeBox(value: v, ..) -> v\n'
            '    d.Empty -> 0\n'
            '  }\n'
            '  let #(left, right) = #(updated, total)\n'
            '  let bits = case <<4:8, 1, 2, 3, 4>> {\n'
            '    <<len:8, _body:bytes-size(len)>> -> len\n'
            '    _ -> 0\n'
            '  }\n'
            '  left + right + bits\n'
            '}\n'
            'pub fn alt(x: Result(Int, Int)) -> Int {\n'
            '  case x {\n'
            '    Ok(item) | Error(item) -> item + 1\n'
            '  }\n'
            '}\n'
            'pub fn main() -> Int { alt(Ok(1)) }\n'
        )
        self.open(main, 1, main_src)
        self.diagnostics(main, 1)
        self.open(dep, 1, dep_src)
        self.diagnostics(dep, 1)

        # Navigation and completion across module and selective aliases.
        self.assertEqual(self.definition(main, token(main_src, 'Money', 1)), (dep.as_uri(), token(dep_src, 'Cents')))
        self.assertEqual(self.definition(main, token(main_src, 'with_fee', 1)), (dep.as_uri(), token(dep_src, 'add_fee')))
        self.assertEqual(self.definition(main, token(main_src, 'MakeBox', 1)), (dep.as_uri(), token(dep_src, 'Box', 1)))
        items = {item['label'] for item in self.request(
            'textDocument/completion', textDocument={'uri': main.as_uri()}, position=token(main_src, 'with_fee', 1)['start'])}
        self.assertTrue({'Money', 'Crate', 'MakeBox', 'with_fee', 'd'}.issubset(items), items)

        # Renaming a selectively aliased function updates the import list only.
        self.assertIsNone(self.at('prepareRename', main, token(main_src, 'with_fee', 1)))
        renamed_fn = self.at('rename', dep, token(dep_src, 'add_fee'), newName='plus_fee')['changes']
        self.assertEqual(renamed_fn[dep.as_uri()], [{'range': token(dep_src, 'add_fee'), 'newText': 'plus_fee'}])
        self.assertEqual(renamed_fn[main.as_uri()], [{'range': token(main_src, 'add_fee'), 'newText': 'plus_fee'}])

        # Renaming locals used in shorthand calls or patterns expands the label.
        amt_edits = self.at('rename', main, token(main_src, 'amount', 0), newName='base_amt')['changes'][main.as_uri()]
        amt_end = token(main_src, 'amount:')['end']
        self.assertIn({'range': {'start': amt_end, 'end': amt_end}, 'newText': ' base_amt'}, amt_edits)
        tag_edits = self.at('rename', main, token(main_src, 'tag', 0), newName='label_val')['changes'][main.as_uri()]
        tag_end = token(main_src, 'tag:')['end']
        self.assertEqual(tag_edits, [{'range': {'start': tag_end, 'end': tag_end}, 'newText': ' label_val'}])

        # Alternative patterns share one binding across branches and body.
        alt_sites = [token(main_src, 'item', i) for i in (2, 3, 4)]
        alt_edits = self.at('rename', main, alt_sites[0], newName='num')['changes'][main.as_uri()]
        self.assertCountEqual(alt_edits, [{'range': span, 'newText': 'num'} for span in alt_sites])
        alt_refs = self.at('references', main, alt_sites[2], context={'includeDeclaration': True})
        self.assertCountEqual([r['range'] for r in alt_refs], alt_sites)

        # Bit-array length binding and record-update constructor hover.
        len_sites = [token(main_src, 'len', i) for i in (0, 1, 2)]
        len_edits = self.at('rename', main, len_sites[0], newName='size_n')['changes'][main.as_uri()]
        self.assertCountEqual(len_edits, [{'range': span, 'newText': 'size_n'} for span in len_sites])
        box_hover = self.at('hover', main, token(main_src, 'Box', 4))
        self.assertIn('Box', box_hover['contents']['value'])
        self.assertNotIn('String', box_hover['contents']['value'].split('(')[0])

    def test_causal_chain_related_information(self):
        dep = self.src / 'dep.fl'
        main = self.src / 'main.fl'
        dep.write_text('pub fn wait(x: Int) -> Int { x }\n')
        self.open(dep, 1, 'pub fn wait(x: Int) -> Int { x }\n')
        self.diagnostics(dep, 1)

        # Cross-file @no_suspend causal chain
        self.open(
            main,
            1,
            'import dep\n'
            'fn first(x: Int) -> Int { second(x) }\n'
            'fn second(x: Int) -> Int { dep.wait(x) }\n'
            '@no_suspend pub fn run(x: Int) -> Int { first(x) }\n'
            'pub fn main() -> Nil { Nil }\n',
        )
        item = self.diagnostics(main, 1, 'may suspend', full=True)
        self.assertEqual(item['code'], 'suspend_in_no_suspend')
        related = item.get('relatedInformation', [])
        self.assertEqual(len(related), 3)
        self.assertIn("'run' calls 'first'", related[0]['message'])
        self.assertIn("'first' calls 'second'", related[1]['message'])
        self.assertIn("'second' calls 'dep.wait', which may suspend", related[2]['message'])
        self.assertEqual(related[0]['location']['uri'], main.as_uri())

        # @borrow capture escape: declaration + capture in relatedInformation
        self.change(
            main,
            2,
            'fn store(f) { f }\n'
            'fn bad(@borrow x: Int) -> Int {\n'
            '  let _ = store(fn() { x + 1 })\n'
            '  0\n'
            '}\n'
            'pub fn main() -> Nil { Nil }\n',
        )
        item = self.diagnostics(main, 2, 'escapes through store', full=True)
        self.assertEqual(item['code'], 'borrowed_escape')
        related = item.get('relatedInformation', [])
        self.assertEqual(len(related), 2)
        self.assertIn("'x' is borrowed here", related[0]['message'])
        self.assertEqual(related[0]['location']['range']['start']['line'], 1)
        self.assertIn("'x' is captured by this closure", related[1]['message'])
        self.assertEqual(related[1]['location']['range']['start']['line'], 2)

        # task_rights double consume: task.start + prior consumption
        self.change(
            main,
            3,
            'import flint/task\n'
            'pub fn main() -> Nil {\n'
            '  let _ = task.scope(fn(s) {\n'
            '    let h = task.start(s, fn() { 1 })\n'
            '    task.discard(h)\n'
            '    task.await(h)\n'
            '  })\n'
            '  Nil\n'
            '}\n',
        )
        item = self.diagnostics(main, 3, 'already consumed', full=True)
        self.assertEqual(item['code'], 'task_right_error')
        related = item.get('relatedInformation', [])
        self.assertEqual(len(related), 2)
        self.assertIn("task handle 'h' was started here", related[0]['message'])
        self.assertEqual(related[0]['location']['range']['start']['line'], 3)
        self.assertIn("'h' was already consumed here", related[1]['message'])
        self.assertEqual(related[1]['location']['range']['start']['line'], 4)

        # Prover range narrowing: derived fact in message + narrowing site in relatedInformation
        self.change(
            main,
            4,
            'fn probe(n: Int) {\n'
            '  assert n >= 0\n'
            '  assert n < 0\n'
            '}\n'
            'pub fn main() -> Nil { Nil }\n',
        )
        item = self.diagnostics(main, 4, 'assertion is always false', full=True)
        self.assertEqual(item['code'], 'false_assertion')
        self.assertIn("The prover knows 'n' is >= 0 at this point.", item['message'])
        related = item.get('relatedInformation', [])
        self.assertEqual(len(related), 1)
        self.assertIn("'n' was narrowed to >= 0 here", related[0]['message'])
        self.assertEqual(related[0]['location']['range']['start']['line'], 1)

        # Cross-file direct @native_only reference resolves URI and range in dep.fl
        self.change(dep, 2, 'pub fn wait(x: Int) -> Int { x }\n@native_only pub fn blocked(x: Int) -> Int { x }\n')
        self.diagnostics(dep, 2)
        self.change(
            main,
            5,
            'import dep\n'
            'import flint/task\n'
            'pub fn main() -> Nil {\n'
            '  let _ = task.map([1], dep.blocked)\n'
            '  Nil\n'
            '}\n',
        )
        item = self.diagnostics(main, 5, 'requires @native_only placement', full=True)
        self.assertEqual(item['code'], 'native_only_in_worker')
        related = item.get('relatedInformation', [])
        self.assertEqual(len(related), 1)
        self.assertEqual(related[0]['location']['uri'], dep.as_uri())
        self.assertEqual(related[0]['location']['range']['start']['line'], 1)
        self.assertIn("'dep.blocked' is marked @native_only", related[0]['message'])

    def all_diagnostics(self, path, version, min_count=1):
        expected = f'{path.name} v{version}: >={min_count} diagnostics'
        for message in self.messages(expected):
            if message.get('method') != 'textDocument/publishDiagnostics':
                continue
            report = message['params']
            if report['uri'] != path.as_uri() or report.get('version') != version:
                continue
            items = report['diagnostics']
            if len(items) >= min_count:
                return items

    def test_phase6_multi_error_diagnostics(self):
        dep = self.src / 'dep.fl'
        main = self.src / 'main.fl'
        dep.write_text('pub fn helper() -> Int { 1 }\n')
        main.write_text('pub fn main() -> Int { 0 }\n')

        # Multiple independent errors in one file are published together in source order.
        self.open(
            main,
            1,
            'fn first() -> Int { "one" }\n'
            'fn second() -> String { 2 }\n'
            'pub fn main() -> Int { 0 }\n',
        )
        items = self.all_diagnostics(main, 1, min_count=2)
        self.assertEqual(len(items), 2, items)
        self.assertEqual([it['range']['start']['line'] for it in items], [0, 1])

        # Multi-file independent errors publish diagnostics to both files and clear independently.
        self.open(dep, 1, 'pub fn helper() -> Int { "bad_dep" }\n')
        self.change(
            main,
            2,
            'import dep\n'
            'pub fn main() -> String { dep.helper() }\n',
        )
        dep_items = self.all_diagnostics(dep, 1, min_count=1)
        self.assertIn('type mismatch', dep_items[0]['message'])
        main_items = self.all_diagnostics(main, 2, min_count=1)
        self.assertIn('type mismatch', main_items[0]['message'])

        # Fixing dep clears dep's diagnostic while keeping main's.
        self.change(dep, 2, 'pub fn helper() -> Int { 1 }\n')
        self.diagnostics(dep, 2)
        self.change(main, 3, 'import dep\npub fn main() -> Int { dep.helper() }\n')
        self.diagnostics(main, 3)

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
