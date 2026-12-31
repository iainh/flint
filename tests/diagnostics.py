"""Verify Elm-style human, compact, and JSON CLI diagnostics and colour controls."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class Diagnostics(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.project = Path(tmp.name)
        self.src = self.project / 'src'
        self.src.mkdir()
        self.manifest = self.project / 'flint.toml'
        self.manifest.write_text('name = "probe"\n')
        self.main = self.src / 'main.fl'

    def run_cli(self, *args, status=1, env=None):
        merged = dict(os.environ, **(env or {}))
        p = subprocess.run([FLINT, *args], cwd=self.project, capture_output=True,
                           text=True, env=merged, timeout=30)
        self.assertEqual(p.returncode, status, (args, p.stdout, p.stderr))
        return p

    def test_human_type_mismatch_and_caret_alignment(self):
        self.main.write_text('pub fn main() -> Int {\n  True\n}\n')
        err = self.run_cli('check').stderr
        self.assertEqual(
            err,
            '-- TYPE MISMATCH [type_mismatch] --------------------------- src/main.fl:2:3\n'
            '\n'
            'type mismatch: expected Int, got Bool\n'
            '\n'
            '2 |   True\n'
            '  |   ^^^^\n',
        )

    def test_utf8_and_tab_caret_alignment(self):
        self.main.write_text('pub fn main() -> Int {\n\tlet label = "é🪨" missing + 1\n}\n')
        err = self.run_cli('check').stderr
        lines = err.splitlines()
        source_line = [l for l in lines if l.startswith('2 |')][0]
        caret_line = lines[lines.index(source_line) + 1]
        self.assertEqual(source_line.index('missing'), caret_line.index('^'))
        self.assertIn('^' * len('missing'), caret_line)

    def test_duplicate_declaration_secondary_note(self):
        self.main.write_text(
            'fn cost() -> Int { 1 }\n'
            'fn cost() -> Int { 2 }\n'
            'pub fn main() -> Int { cost() }\n'
        )
        err = self.run_cli('check').stderr
        self.assertIn('-- DUPLICATE DECLARATION [duplicate_declaration]', err)
        self.assertIn('2 | fn cost() -> Int { 2 }\n  |    ^^^^\n', err)
        self.assertIn('Note: first declared here (src/main.fl:1:4)\n1 | fn cost() -> Int { 1 }\n  |    ----\n', err)

        raw = self.run_cli('check', '--format=json').stderr
        payload = json.loads(raw)
        self.assertEqual(payload['code'], 'duplicate_declaration')
        self.assertEqual(payload['severity'], 'error')
        self.assertEqual(payload['line'], 2)
        self.assertEqual(payload['column'], 4)
        self.assertEqual(payload['length'], 4)
        self.assertEqual(payload['labels'], [{
            'path': 'src/main.fl',
            'line': 1,
            'column': 4,
            'length': 4,
            'message': 'first declared here',
        }])

    def test_contract_hint_in_cli_and_json(self):
        self.main.write_text(
            'import flint/io\n'
            'import flint/task\n'
            'fn read(n: Int) -> Int { let _ = io.read_line() n }\n'
            'pub fn main() -> Nil { let _ = task.map([1], fn(x) { read(x) }) Nil }\n'
        )
        human = self.run_cli('check').stderr
        self.assertIn('-- WORKER PLACEMENT [native_only_in_worker]', human)
        self.assertIn('Hint: Run native-only work on the caller before starting the worker, then pass the result.\n', human)

        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'native_only_in_worker')
        self.assertEqual(payload['title'], 'WORKER PLACEMENT')
        self.assertIn('Run native-only work on the caller', payload['hint'])

        compact = self.run_cli('check', '--format', 'compact').stderr
        self.assertRegex(compact, r'^src/main\.fl:4:\d+: .*requires @native_only placement.*\n$')

    def test_warnings_in_human_compact_and_json(self):
        self.main.write_text(
            '@deprecated("Use current instead") fn old() -> Int { 1 }\n'
            'pub fn main() -> Int { let _ = old() todo }\n'
        )
        human = self.run_cli('check', status=0).stderr
        self.assertIn('-- DEPRECATED [deprecated]', human)
        self.assertIn('-- TODO [todo_warning]', human)
        self.assertIn('  |                                ^^^\n', human)
        self.assertIn('  |                                      ^^^^\n', human)

        compact = self.run_cli('check', '--format', 'compact', status=0).stderr
        self.assertEqual(compact.count('warning: '), 2, compact)

        json_lines = [json.loads(line) for line in self.run_cli('check', '--format', 'json', status=0).stderr.splitlines()]
        self.assertCountEqual([item['code'] for item in json_lines], ['deprecated', 'todo_warning'])
        self.assertEqual([item['severity'] for item in json_lines], ['warning', 'warning'])

    def test_color_flags_and_no_color(self):
        self.main.write_text('pub fn main() -> Int { True }\n')
        plain = self.run_cli('check').stderr
        self.assertNotIn('\x1b[', plain)

        colored = self.run_cli('check', '--color', 'always').stderr
        self.assertIn('\x1b[36m-- TYPE MISMATCH', colored)
        self.assertIn('\x1b[1;31m^^^^\x1b[0m', colored)

        never = self.run_cli('check', '--color=never').stderr
        self.assertEqual(never, plain)

        no_color = self.run_cli('check', env={'NO_COLOR': '1'}).stderr
        self.assertEqual(no_color, plain)

    def test_manifest_snippet(self):
        self.manifest.write_text('name = "bad name"\n')
        self.main.write_text('pub fn main() -> Int { 0 }\n')
        err = self.run_cli('check').stderr
        self.assertIn('flint.toml:1:', err)
        self.assertIn('1 | name = "bad name"\n', err)

    def test_invalid_format_and_color_flags(self):
        self.main.write_text('pub fn main() -> Int { 0 }\n')
        for flags in (
            ('check', '--format', 'xml'),
            ('check', '--format'),
            ('check', '--format', 'json', '--format', 'compact'),
            ('check', '--color', 'rainbow'),
            ('check', '--color=always', '--color=never'),
        ):
            with self.subTest(flags=flags):
                err = self.run_cli(*flags, status=2).stderr
                self.assertIn('usage: flint check', err)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
