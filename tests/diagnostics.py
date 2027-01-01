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
            "type mismatch in return value of 'main': expected Int, got Bool\n"
            '\n'
            '2 |   True\n'
            '  |   ^^^^\n',
        )

    def test_compound_type_formatting_and_inner_diff(self):
        self.main.write_text(
            'fn load() -> Result(Int, String) {\n'
            '  Error(True)\n'
            '}\n'
            'pub fn main() -> Int { 0 }\n'
        )
        err = self.run_cli('check').stderr
        self.assertIn("type mismatch in return value of 'load': expected Result(Int, String), got Result(Int, Bool)", err)
        self.assertIn('  Expected: Result(Int, String)\n                        ^^^^^^\n', err)
        self.assertIn('  Found:    Result(Int, Bool)\n                        ^^^^\n', err)

        self.main.write_text(
            'fn pair() -> #(Int, List(String)) {\n'
            '  #(1, [2])\n'
            '}\n'
            'pub fn main() -> Int { 0 }\n'
        )
        tuple_err = self.run_cli('check').stderr
        self.assertNotIn('Tuple$', tuple_err)
        self.assertNotIn('0:', tuple_err)
        self.assertIn('expected #(Int, List(String)), got #(Int, List(Int))', tuple_err)
        self.assertIn('  Expected: #(Int, List(String))\n                        ^^^^^^\n', tuple_err)
        self.assertIn('  Found:    #(Int, List(Int))\n                        ^^^\n', tuple_err)

        self.main.write_text(
            'fn raw() -> BitArray {\n'
            '  1\n'
            '}\n'
            'pub fn main() -> Int { 0 }\n'
        )
        bits_err = self.run_cli('check').stderr
        self.assertIn("expected BitArray, got Int", bits_err)
        self.assertNotIn('flint/bit_array.BitArray', bits_err)

    def test_function_arity_and_rigid_type_variable(self):
        self.main.write_text(
            'fn apply(f: fn(Int) -> Int) -> Int { f(1) }\n'
            'pub fn main() -> Int {\n'
            '  apply(fn() { 1 })\n'
            '}\n'
        )
        arity_err = self.run_cli('check').stderr
        self.assertIn("in 1st argument to 'apply': expected fn(Int) -> Int (arity 1), got fn() -> a (arity 0)", arity_err)
        self.assertIn("Hint: Change the function's parameter list to match the expected number of arguments.\n", arity_err)

        self.main.write_text(
            'fn apply(f: fn(Int) -> Int) -> Int { f(1) }\n'
            'pub fn main() -> Int {\n'
            '  apply(fn() -> Int { 1 })\n'
            '}\n'
        )
        typed_arity_err = self.run_cli('check').stderr
        self.assertIn("in 1st argument to 'apply': expected fn(Int) -> Int (arity 1), got fn() -> Int (arity 0)", typed_arity_err)

        self.main.write_text(
            'fn id(x: a) -> a {\n'
            '  1\n'
            '}\n'
            'pub fn main() -> Int { id(1) }\n'
        )
        rigid_err = self.run_cli('check').stderr
        self.assertIn("type mismatch in return value of 'id': expected a, got Int (rigid type variable)", rigid_err)
        self.assertIn('Hint: A type parameter annotated in a function signature is rigid', rigid_err)

    def test_canonical_unbound_type_vars_avoid_rigid_collision(self):
        self.main.write_text(
            'fn wrap(x: a) -> Result(a, b) {\n'
            '  Ok(1)\n'
            '}\n'
            'pub fn main() -> Int { 0 }\n'
        )
        err = self.run_cli('check').stderr
        self.assertNotIn('?', err)
        self.assertIn('expected Result(a, b), got Result(Int, c) (rigid type variable)', err)

    def test_operator_and_domain_hints(self):
        cases = [
            ('pub fn main() -> Int { 1 + 2.0 }\n', "in '+' expression", "Use '+.' for Float addition"),
            ('pub fn main() -> Float { 1.0 +. 2 }\n', "in '+.' expression", "Use '+' for Int addition"),
            ('pub fn main() -> Int { 1 + "a" }\n', "in '+' expression", "Use '<>' to concatenate String values"),
            ('fn f() -> Int { 1 }\npub fn main() -> Int { f }\n', "in return value of 'main'", "Add '()' to call it"),
            ('pub fn main() -> Int { Ok(1) }\n', "in return value of 'main'", "result.try"),
            ('pub fn main() -> Result(Int, String) { 1 }\n', "in return value of 'main'", "Wrap this value in Ok(...)"),
            ('import flint/option.{type Option, Some}\npub fn main() -> Int { Some(1) }\n', "in return value of 'main'", "option.unwrap"),
            ('import flint/option.{type Option}\npub fn main() -> Option(Int) { 1 }\n', "in return value of 'main'", "Wrap this value in Some(...)"),
            ('pub fn main() -> String { 42 }\n', "in return value of 'main'", "int.to_string"),
            ('pub fn main() -> Int { "42" }\n', "in return value of 'main'", "int.parse"),
            ('pub fn main() -> Int { case True { True -> 1 False -> "no" } }\n', "in case branch", "int.parse"),
            ('pub fn main() -> Int { case True { True -> "a" False -> True } }\n', "in case branch", "bool.to_string"),
            ('pub fn main() -> Int { case True { True -> #(1, 2) False -> #(1, "a") } }\n', "in case branch", "Every branch of a 'case' expression"),
            ('pub fn main() -> Int { case 1 { x if x -> 1 _ -> 2 } }\n', "in case guard", "A case guard after 'if' must evaluate to a Bool"),
            ('pub fn main() -> List(Int) { [1, True] }\n', "in list element", "Every element of a list must have the same type"),
            ('pub fn main() -> Int { let count: Int = True count }\n', "in 'let count' annotation", "expected Int, got Bool"),
        ]
        for code, expected_ctx, expected_hint in cases:
            with self.subTest(ctx=expected_ctx, hint=expected_hint):
                self.main.write_text(code)
                err = self.run_cli('check').stderr
                self.assertIn(expected_ctx, err)
                self.assertIn(expected_hint, err)

    def test_record_update_and_argument_provenance(self):
        self.main.write_text(
            'type User { User(name: String, age: Int) }\n'
            'pub fn main() -> User {\n'
            '  let u = User("Ada", 36)\n'
            '  User(..u, age: "old")\n'
            '}\n'
        )
        err = self.run_cli('check').stderr
        self.assertIn("in 'User' record update", err)
        self.assertIn('expected Int, got String', err)

        self.main.write_text(
            'fn add(a: Int, b: Int) -> Int { a + b }\n'
            'pub fn main() -> Int { add(1, "two") }\n'
        )
        arg_err = self.run_cli('check').stderr
        self.assertIn("in 2nd argument to 'add': expected Int, got String", arg_err)

        self.main.write_text(
            'fn greet(name name: String, times times: Int) -> String { name }\n'
            'pub fn main() -> String { greet(name: "hi", 1) }\n'
        )
        label_err = self.run_cli('check').stderr
        self.assertIn('ARGUMENT MISMATCH [argument_mismatch]', label_err)
        self.assertIn('Put all positional arguments before any labelled arguments', label_err)

    def test_scope_suggestions_imports_and_visibility(self):
        (self.src / 'helper.fl').write_text(
            'type Secret { Secret(Int) }\n'
            'pub opaque type Token { Token(raw: String) }\n'
            'pub type Box { Box(val: Int) }\n'
            'fn hidden() -> Int { 1 }\n'
            'pub fn compute(x: Int) -> Int { x + 1 }\n'
        )
        cases = [
            ('pub fn main() -> Int { let total = 1 totla }\n', 'unknown_name', "Did you mean 'total'?"),
            ('fn calculate(x: Int) -> Int { x }\npub fn main() -> Int { caluclate(1) }\n', 'unknown_name', "Did you mean 'calculate'?"),
            ('pub fn main() -> Bool { true }\n', 'unknown_name', "Did you mean 'True'?"),
            ('import helper\npub fn main() -> Int { helper.comput(1) }\n', 'unknown_name', "Did you mean 'helper.compute'?"),
            ('import flint/io\npub fn main() -> Nil { io.printl("hi") }\n', 'unknown_name', "Did you mean 'io.print'?"),
            ('pub fn main() -> Int { string.length("hi") }\n', 'unknown_module', "Add 'import flint/string' to use 'string'."),
            ('pub fn main() -> Int { channel.oneshot() }\n', 'unknown_module', "Add 'import flint/channel' to use 'channel'."),
            ('pub fn main() -> Int { select.after(1) }\n', 'unknown_module', "Add 'import flint/select' to use 'select'."),
            ('pub fn main() -> Int { helper.compute(1) }\n', 'unknown_module', "Add 'import helper' to use 'helper'."),
            ('import flint/string\npub fn main() -> Int { stirng.length("hi") }\n', 'unknown_module', "Did you mean 'string'?"),
            ('import helper\npub fn main() -> Int { compute(1) }\n', 'unknown_name', "Use 'helper.compute', or import it with 'import helper.{compute}'."),
            ('pub fn main() -> Int { compute(1) }\n', 'unknown_name', "'compute' is defined in 'helper'. Add 'import helper.{compute}' to use it."),
            ('pub fn main() -> Int { let _ = Some(1) 0 }\n', 'unknown_name', "'Some' is defined in 'flint/option'. Add 'import flint/option.{Some}' to use it."),
            ('fn f(x: Stirng) -> Int { 0 }\npub fn main() -> Int { 0 }\n', 'unknown_type', "Did you mean 'String'?"),
            ('import helper\nfn f(x: helper.Tokne) -> Int { 0 }\npub fn main() -> Int { 0 }\n', 'unknown_type', "Did you mean 'helper.Token'?"),
            ('import helper\nfn f(x: Box) -> Int { 0 }\npub fn main() -> Int { 0 }\n', 'unknown_type', "Use 'helper.Box', or import it with 'import helper.{type Box}'."),
            ('fn f(x: Box) -> Int { 0 }\npub fn main() -> Int { 0 }\n', 'unknown_type', "'Box' is defined in 'helper'. Add 'import helper.{type Box}' to use it."),
            ('fn f(x: Option(Int)) -> Int { 0 }\npub fn main() -> Int { 0 }\n', 'unknown_type', "'Option' is defined in 'flint/option'. Add 'import flint/option.{type Option}' to use it."),
            ('import string\npub fn main() -> Int { 0 }\n', 'unknown_module', "Did you mean 'flint/string'?"),
            ('import flint/stirng\npub fn main() -> Int { 0 }\n', 'unknown_module', "Did you mean 'flint/string'?"),
            ('import helpre\npub fn main() -> Int { 0 }\n', 'unknown_module', "Did you mean 'helper'?"),
            ('import helper\npub fn main() -> Int { helper.hidden() }\n', 'private_access', "'hidden' is private to module 'helper'. Mark it 'pub' in 'helper' to export it."),
            ('import helper\nfn f(x: helper.Secret) -> Int { 0 }\npub fn main() -> Int { 0 }\n', 'private_access', "'Secret' is private to module 'helper'. Mark it 'pub type' in 'helper' to export it."),
            ('import helper\npub fn main() -> Int { let _ = helper.Token("x") 0 }\n', 'private_access', "'Token' is declared 'pub opaque type' in 'helper', so its constructors and fields cannot be used outside 'helper'."),
            ('import helper\nfn f(t: helper.Token) -> String { t.raw }\npub fn main() -> Int { 0 }\n', 'private_access', "'Token' is declared 'pub opaque type' in 'helper', so its constructors and fields cannot be used outside 'helper'."),
            ('type User { User(name: String, age: Int) }\npub fn main() -> String { let u = User("Ada", 36) u.naem }\n', 'field_error', "Did you mean '.name'?"),
            ('fn greet(name name: String, times times: Int) -> String { name }\npub fn main() -> String { greet(naem: "hi", times: 1) }\n', 'argument_mismatch', "Did you mean 'name:'?"),
            ('import helper.{comput}\npub fn main() -> Int { 0 }\n', 'unknown_name', "Did you mean 'compute'?"),
            ('import helper.{Token}\npub fn main() -> Int { 0 }\n', 'private_access', "'Token' is declared 'pub opaque type' in 'helper', so its constructors and fields cannot be used outside 'helper'."),
        ]
        for code, expected_code, expected_hint in cases:
            with self.subTest(code=expected_code, hint=expected_hint):
                self.main.write_text(code)
                payload = json.loads(self.run_cli('check', '--format=json').stderr)
                self.assertEqual(payload['code'], expected_code)
                self.assertEqual(payload['hint'], expected_hint)

    def test_non_exhaustive_pattern_witnesses(self):
        cases = [
            ('pub fn main() -> Int { case True { True -> 1 } }\n', 'non-exhaustive case: missing False'),
            ('fn f(x: Result(Bool, Int)) -> Int { case x { Ok(True) -> 0 Error(_) -> 1 } }\npub fn main() -> Int { f(Ok(True)) }\n', 'non-exhaustive case: missing Ok(False)'),
            ('type Pair { Pair(Bool, Bool) }\nfn f(x: Pair) -> Int { case x { Pair(True, True) -> 1 Pair(False, False) -> 2 } }\npub fn main() -> Int { f(Pair(True, True)) }\n', 'non-exhaustive case: missing Pair(False, True), Pair(True, False)'),
            ('fn f(xs: List(Int)) -> Int { case xs { [x] -> x } }\npub fn main() -> Int { f([]) }\n', 'non-exhaustive case: missing [], [_, _, .._]'),
            ('fn f(a: Bool, b: Bool) -> Int { case a, b { True, True -> 1 False, False -> 2 } }\npub fn main() -> Int { f(True, True) }\n', 'non-exhaustive case: missing #(False, True), #(True, False)'),
            ('type Color { Red Green Blue Yellow Orange }\nfn f(c: Color) -> Int { case c { Red -> 1 } }\npub fn main() -> Int { f(Red) }\n', 'non-exhaustive case: missing Green, Blue, Yellow, ...'),
            ('pub fn main() -> Int { case 1 { 0 -> 0 } }\n', 'non-exhaustive case: missing _'),
        ]
        for code, expected_msg in cases:
            with self.subTest(msg=expected_msg):
                self.main.write_text(code)
                err = self.run_cli('check').stderr
                self.assertIn('-- MISSING PATTERNS [non_exhaustive_case]', err)
                self.assertIn(expected_msg, err)
                self.assertIn("Hint: Add arms for the missing patterns, or a catch-all '_' arm.\n", err)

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

    def test_unclosed_delimiters_point_to_opening_span(self):
        cases = [
            (
                'pub fn main() -> Int {\n  let x = 1\n  x\n',
                "expected '}' in function",
                "'{' opened here",
                1,
                22,
                "Add a closing '}' to match the opening '{'.",
            ),
            (
                'pub fn main() -> Int {\n  case True {\n    True -> 1\n',
                "expected '}' in case expression",
                "'{' opened here",
                2,
                13,
                "Add a closing '}' to match the opening '{'.",
            ),
            (
                'import flint/list.{ map\npub fn main() -> Int { 0 }\n',
                "expected '}' in import list",
                "'{' opened here",
                1,
                19,
                "Add a closing '}' to match the opening '{'.",
            ),
            (
                'fn add(a: Int, b: Int) -> Int { a + b }\npub fn main() -> Int { add(1, 2 }\n',
                "expected ')' in call arguments",
                "'(' opened here",
                2,
                27,
                "Add a closing ')' to match the opening '('.",
            ),
            (
                'pub fn main() -> #(Int, Int) { #(1, 2 }\n',
                "expected ')' in tuple",
                "'(' opened here",
                1,
                33,
                "Add a closing ')' to match the opening '('.",
            ),
            (
                'pub fn main() -> List(Int) { [1, 2, 3 }\n',
                "expected ']' in list",
                "'[' opened here",
                1,
                30,
                "Add a closing ']' to match the opening '['.",
            ),
            (
                'pub fn main() -> BitArray { <<1, 2 }\n',
                "expected '>>' in bit array",
                "'<<' opened here",
                1,
                29,
                "Add a closing '>>' to match the opening '<<'.",
            ),
            (
                'pub fn main() -> String {\n  let s = "hello\n  s\n}\n',
                'unterminated string',
                'reached end of file without closing \'"\'',
                5,
                1,
                'Add a closing \'"\' to terminate this string literal.',
            ),
        ]
        for code, expected_msg, expected_note, note_line, note_col, expected_hint in cases:
            with self.subTest(msg=expected_msg):
                self.main.write_text(code)
                human = self.run_cli('check').stderr
                self.assertIn('-- SYNTAX ERROR [syntax_error]', human)
                self.assertIn(expected_msg, human)
                self.assertIn(f'Note: {expected_note} (src/main.fl:{note_line}:{note_col})\n', human)
                self.assertIn(f'Hint: {expected_hint}\n', human)

                payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
                self.assertEqual(payload['code'], 'syntax_error')
                self.assertEqual(payload['message'], expected_msg)
                self.assertEqual(payload['hint'], expected_hint)
                self.assertEqual(len(payload['labels']), 1, payload)
                self.assertEqual(payload['labels'][0]['line'], note_line)
                self.assertEqual(payload['labels'][0]['column'], note_col)
                self.assertEqual(payload['labels'][0]['message'], expected_note)

    def test_high_frequency_syntax_mistakes(self):
        cases = [
            (
                'pub fn main() -> Int {\n  case True {\n    True = 1\n    False -> 0\n  }\n}\n',
                "expected '->' in case arm",
                "Use '->' instead of '=' to separate a case pattern from its body.",
            ),
            (
                'pub fn main() -> Int {\n  if True { 1 } else { 2 }\n}\n',
                "unexpected 'if' outside a case guard",
                "Flint has no 'if'/'else' expressions; use 'case' instead",
            ),
            (
                'pub fn main() -> Int {\n  case True {\n    True -> 1\n    else -> 0\n  }\n}\n',
                "unexpected 'else' in pattern",
                "Use '_' as the catch-all pattern in a case arm, not 'else'.",
            ),
            (
                'pub fn main() -> Int {\n  let x = 1;\n  x\n}\n',
                "unexpected ';'",
                "Flint does not use semicolons to terminate statements. Remove the ';'.",
            ),
            (
                'fn add(a: Int, b: Int) -> Int { a + b }\npub fn main() -> Int { add(1 2) }\n',
                "expected ')' in call arguments",
                "Did you forget a ',' between arguments?",
            ),
            (
                'pub fn main() -> #(Int, Int) { #(1 2) }\n',
                "expected ')' in tuple",
                "Did you forget a ',' between tuple elements?",
            ),
            (
                'pub fn main() -> List(Int) { [1 2] }\n',
                "expected ',' in list",
                "Did you forget a ',' between list elements?",
            ),
            (
                'pub fn main() -> BitArray { <<1 2>> }\n',
                "expected '>>' in bit array",
                "Did you forget a ',' between bit array segments?",
            ),
            (
                'import flint/list.{ map filter }\npub fn main() -> Int { 0 }\n',
                "expected '}' in import list",
                "Did you forget a ',' between imported items?",
            ),
            (
                'fn Bad() -> Int { 1 }\npub fn main() -> Int { 0 }\n',
                'function names cannot start with an uppercase letter',
                "Try renaming 'Bad' to 'bad'.",
            ),
            (
                'type Color { red }\npub fn main() -> Int { 0 }\n',
                'variant names must start with an uppercase letter',
                "Try renaming 'red' to 'Red'.",
            ),
            (
                'type color { Red }\npub fn main() -> Int { 0 }\n',
                'expected an uppercase type name',
                "Try renaming 'color' to 'Color'.",
            ),
        ]
        for code, expected_msg, expected_hint in cases:
            with self.subTest(msg=expected_msg):
                self.main.write_text(code)
                payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
                self.assertEqual(payload['code'], 'syntax_error')
                self.assertEqual(payload['message'], expected_msg)
                self.assertIn(expected_hint, payload['hint'])

    def test_native_only_and_no_suspend_causal_chains(self):
        self.main.write_text(
            'import flint/io\n'
            'import flint/task\n'
            '\n'
            'fn score_row(row: Int) -> Int { read_override(row) }\n'
            'fn read_override(row: Int) -> Int {\n'
            '  let _ = io.read_line()\n'
            '  row\n'
            '}\n'
            'pub fn main() -> Nil {\n'
            '  let _ = task.map_limit([1, 2], fn(row) { score_row(row) }, concurrency: 2)\n'
            '  Nil\n'
            '}\n'
        )
        human = self.run_cli('check', '--color=never').stderr
        self.assertIn('-- WORKER PLACEMENT [native_only_in_worker]', human)
        self.assertIn("Note: calls 'score_row' (src/main.fl:10:", human)
        self.assertIn("Note: 'score_row' calls 'read_override' (src/main.fl:4:", human)
        self.assertIn("Note: 'read_override' calls 'io.read_line', which is @native_only (src/main.fl:6:", human)

        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'native_only_in_worker')
        self.assertEqual(len(payload['labels']), 3)
        self.assertEqual([lbl['line'] for lbl in payload['labels']], [10, 4, 6])

        compact = self.run_cli('check', '--format', 'compact').stderr
        self.assertEqual(len(compact.splitlines()), 1)
        self.assertIn('requires @native_only placement', compact)

        # 6-hop @no_suspend chain is capped at 4 steps (first 2 + last 2).
        self.main.write_text(
            'pub fn wait(x: Int) -> Int { x }\n'
            'fn h5(x: Int) -> Int { wait(x) }\n'
            'fn h4(x: Int) -> Int { h5(x) }\n'
            'fn h3(x: Int) -> Int { h4(x) }\n'
            'fn h2(x: Int) -> Int { h3(x) }\n'
            'fn h1(x: Int) -> Int { h2(x) }\n'
            '@no_suspend pub fn run(x: Int) -> Int { h1(x) }\n'
            'pub fn main() -> Nil { Nil }\n'
        )
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'suspend_in_no_suspend')
        self.assertEqual(len(payload['labels']), 4)
        self.assertIn("'run' calls 'h1'", payload['labels'][0]['message'])
        self.assertIn("'h5' calls 'wait', which may suspend", payload['labels'][-1]['message'])

    def test_borrow_and_noescape_causal_labels(self):
        self.main.write_text(
            'fn store(f) { f }\n'
            'fn bad(@borrow x: Int) -> Int {\n'
            '  let _ = store(fn() { x + 1 })\n'
            '  0\n'
            '}\n'
            'pub fn main() -> Nil { Nil }\n'
        )
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'borrowed_escape')
        self.assertEqual(len(payload['labels']), 2)
        self.assertEqual(payload['labels'][0]['line'], 2)
        self.assertIn("'x' is borrowed here", payload['labels'][0]['message'])
        self.assertEqual(payload['labels'][1]['line'], 3)
        self.assertIn("'x' is captured by this closure", payload['labels'][1]['message'])

        self.main.write_text(
            'fn save(@noescape cb: fn() -> Int) {\n'
            '  let call = cb\n'
            '  fn() { call() }\n'
            '}\n'
            'pub fn main() -> Nil { Nil }\n'
        )
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'borrowed_escape')
        msgs = [lbl['message'] for lbl in payload['labels']]
        self.assertTrue(any("'cb' is declared @noescape here" in m for m in msgs), msgs)
        self.assertTrue(any("'cb' is captured by this closure" in m for m in msgs), msgs)
        self.assertTrue(any("'cb' escapes through this return value" in m for m in msgs), msgs)

    def test_task_rights_causal_labels(self):
        self.main.write_text(
            'import flint/task\n'
            'pub fn main() -> Nil {\n'
            '  let _ = task.scope(fn(s) {\n'
            '    let h = task.start(s, fn() { 1 })\n'
            '    task.discard(h)\n'
            '    task.await(h)\n'
            '  })\n'
            '  Nil\n'
            '}\n'
        )
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'task_right_error')
        self.assertEqual(payload['line'], 6)
        self.assertEqual(len(payload['labels']), 2)
        self.assertEqual(payload['labels'][0]['line'], 4)
        self.assertIn("task handle 'h' was started here", payload['labels'][0]['message'])
        self.assertEqual(payload['labels'][1]['line'], 5)
        self.assertIn("'h' was already consumed here", payload['labels'][1]['message'])

        # Dropping arm is primary even when it appears first.
        self.main.write_text(
            'import flint/task\n'
            'fn run(flag: Bool) {\n'
            '  task.scope(fn(s) {\n'
            '    let h = task.start(s, fn() { 1 })\n'
            '    case flag {\n'
            '      False -> 0\n'
            '      True -> task.await(h)\n'
            '    }\n'
            '  })\n'
            '}\n'
            'pub fn main() -> Nil { Nil }\n'
        )
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'task_right_error')
        self.assertEqual(payload['line'], 6)
        self.assertEqual(len(payload['labels']), 2)
        self.assertEqual(payload['labels'][0]['line'], 4)
        self.assertEqual(payload['labels'][1]['line'], 7)
        self.assertIn("'h' was consumed in another case arm here", payload['labels'][1]['message'])

        self.main.write_text('''import flint/task
pub fn main() -> Nil {
  let _ = task.scope(fn(s) {
    let _ = task.scope(fn(inner) {
      let h = task.start(s, fn() { 1 })
      task.await(h)
    })
    Nil
  })
  Nil
}
''')
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'task_right_error')
        self.assertEqual(payload['line'], 5)
        self.assertEqual(payload['labels'][0]['line'], 3)
        self.assertEqual(payload['labels'][0]['message'], "task scope 's' was introduced here")

    def test_prover_range_and_variant_facts(self):
        self.main.write_text(
            'fn probe(n: Int) {\n'
            '  assert n >= 0\n'
            '  assert n < 0\n'
            '}\n'
            'pub fn main() -> Nil { Nil }\n'
        )
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'false_assertion')
        self.assertEqual(payload['message'], 'assertion is always false')
        self.assertIn("The prover knows 'n' is >= 0 at this point.", payload['hint'])
        self.assertEqual(len(payload['labels']), 1)
        self.assertEqual(payload['labels'][0]['line'], 2)
        self.assertIn("'n' was narrowed to >= 0 here", payload['labels'][0]['message'])

        self.main.write_text(
            'fn probe(n: Int) {\n'
            '  case n {\n'
            '    x if x > 5 && x <= 5 -> 1\n'
            '    _ -> 0\n'
            '  }\n'
            '}\n'
            'pub fn main() -> Nil { Nil }\n'
        )
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'invalid_guard')
        self.assertEqual(payload['message'], 'case guard is always false')
        self.assertIn("The prover knows 'x' is >= 6 at this point.", payload['hint'])
        self.assertEqual(len(payload['labels']), 1)
        self.assertIn("'x' was narrowed to >= 6 here", payload['labels'][0]['message'])

        self.main.write_text(
            'type State { Idle Busy(Int) }\n'
            'fn probe(s: State) {\n'
            '  case s {\n'
            '    Idle -> {\n'
            '      let assert Busy(_) = s\n'
            '      Nil\n'
            '    }\n'
            '    _ -> Nil\n'
            '  }\n'
            '}\n'
            'pub fn main() -> Nil { Nil }\n'
        )
        payload = json.loads(self.run_cli('check', '--format', 'json').stderr)
        self.assertEqual(payload['code'], 'false_assertion')
        self.assertEqual(payload['message'], 'assertion pattern can never match')
        self.assertIn("The prover knows 's' is 'Idle', which cannot match 'Busy'.", payload['hint'])
        self.assertEqual(len(payload['labels']), 1)
        self.assertEqual(payload['labels'][0]['line'], 4)
        self.assertIn("'s' was narrowed to 'Idle' here", payload['labels'][0]['message'])

    def json_errors(self, *args):
        raw = self.run_cli(*args).stderr.strip()
        if not raw:
            return []
        return [json.loads(line) for line in raw.splitlines()]

    def test_phase6_poison_suppresses_cascades(self):
        # Unknown name used across arithmetic, field access, and call should report only 1 error.
        self.main.write_text(
            'pub fn main() -> Int {\n'
            '  let x = unknown_var\n'
            '  let a = x + 1\n'
            '  let b = x.name\n'
            '  let c = x(1, 2)\n'
            '  let _ = b\n'
            '  let _ = c\n'
            '  a\n'
            '}\n'
        )
        items = self.json_errors('check', '--format', 'json')
        self.assertEqual(len(items), 1, items)
        self.assertEqual(items[0]['code'], 'unknown_name')
        self.assertIn('unknown_var', items[0]['message'])

        # Failed let annotation binds poison so downstream use does not cascade.
        self.main.write_text(
            'pub fn main() -> Int {\n'
            '  let n: Int = "not_an_int"\n'
            '  n + 1\n'
            '}\n'
        )
        items = self.json_errors('check', '--format', 'json')
        self.assertEqual(len(items), 1, items)
        self.assertEqual(items[0]['code'], 'type_mismatch')
        self.assertEqual(items[0]['line'], 2)

        # Unannotated broken helper poisons its return type so callers do not cascade.
        self.main.write_text(
            'fn broken() { missing_val }\n'
            'pub fn main() -> Int {\n'
            '  let v = broken()\n'
            '  let _ = v + 1\n'
            '  let _ = v <> "hi"\n'
            '  0\n'
            '}\n'
        )
        items = self.json_errors('check', '--format', 'json')
        self.assertEqual(len(items), 1, items)
        self.assertEqual(items[0]['code'], 'unknown_name')
        self.assertIn('missing_val', items[0]['message'])

        # Case arm mismatch poisons case result so enclosing return annotation does not cascade.
        self.main.write_text(
            'pub fn main() -> Int {\n'
            '  case True {\n'
            '    True -> "a"\n'
            '    False -> 1\n'
            '  }\n'
            '}\n'
        )
        items = self.json_errors('check', '--format', 'json')
        self.assertEqual(len(items), 1, items)
        self.assertEqual(items[0]['code'], 'type_mismatch')
        self.assertIn('case branch', items[0]['message'])

    def test_phase6_multi_error_ordering_and_max_errors(self):
        # Independent errors across multiple modules are reported in deterministic path and line order.
        (self.main.parent / 'a.fl').write_text('pub fn fa() -> Int { "a" }\n')
        (self.main.parent / 'b.fl').write_text('pub fn fb() -> String { 2 }\n')
        self.main.write_text(
            'import b\n'
            'import a\n'
            'pub fn main() -> Int {\n'
            '  let _ = b.fb()\n'
            '  let _ = a.fa()\n'
            '  "main"\n'
            '}\n'
        )
        items = self.json_errors('check', '--format', 'json')
        self.assertEqual(
            [(it['path'], it['line']) for it in items],
            [('src/a.fl', 1), ('src/b.fl', 1), ('src/main.fl', 6)],
        )
        compact = self.run_cli('check', '--format', 'compact').stderr.strip().splitlines()
        self.assertEqual(len(compact), 3)
        self.assertTrue(compact[0].startswith('src/a.fl:1:'))
        self.assertTrue(compact[1].startswith('src/b.fl:1:'))
        self.assertTrue(compact[2].startswith('src/main.fl:6:'))
        human = self.run_cli('check', '--color', 'never').stderr
        self.assertEqual(human.count('-- TYPE MISMATCH [type_mismatch]'), 3)

        # Remove helper files and test default cap of 10 + --max-errors overrides.
        (self.main.parent / 'a.fl').unlink()
        (self.main.parent / 'b.fl').unlink()
        lines = [f'fn f{i}() -> Int {{ "bad_{i}" }}\n' for i in range(1, 13)]
        lines.append('pub fn main() -> Int { 0 }\n')
        self.main.write_text(''.join(lines))

        default_items = self.json_errors('check', '--format', 'json')
        self.assertEqual(len(default_items), 10)
        self.assertEqual([it['line'] for it in default_items], list(range(1, 11)))

        capped_items = self.json_errors('check', '--format', 'json', '--max-errors', '3')
        self.assertEqual(len(capped_items), 3)
        self.assertEqual([it['line'] for it in capped_items], [1, 2, 3])

        eq_items = self.json_errors('check', '--format', 'json', '--max-errors=4')
        self.assertEqual(len(eq_items), 4)
        self.assertEqual([it['line'] for it in eq_items], [1, 2, 3, 4])

        all_items = self.json_errors('check', '--format', 'json', '--max-errors', '0')
        self.assertEqual(len(all_items), 12)
        self.assertEqual([it['line'] for it in all_items], list(range(1, 13)))

    def test_phase6_parser_declaration_recovery(self):
        # Broken declarations recover at top-level keywords without flagging valid ones or syncing on lambdas.
        self.main.write_text(
            'fn first() {\n'
            '  let f = fn(x) { x }\n'
            '  case 1 { 1 = 2 }\n'
            '}\n'
            'fn healthy() -> Int { 42 }\n'
            'pub fn main() -> Int {\n'
            '  case 2 { 2 = 3 }\n'
            '}\n'
        )
        items = self.json_errors('check', '--format', 'json')
        self.assertEqual(len(items), 2, items)
        self.assertEqual([it['line'] for it in items], [3, 7])
        for it in items:
            self.assertEqual(it['code'], 'syntax_error')
            self.assertIn("expected '->' in case arm", it['message'])

        # Multi-file parse errors report both files in deterministic path order.
        (self.main.parent / 'a.fl').write_text('pub fn bad_a() { case 1 { 1 = 2 } }\n')
        (self.main.parent / 'b.fl').write_text('pub fn bad_b() { case 2 { 2 = 3 } }\n')
        self.main.write_text('pub fn main() -> Int { 0 }\n')
        items = self.json_errors('check', '--format', 'json')
        self.assertEqual(
            [(it['path'], it['line']) for it in items],
            [('src/a.fl', 1), ('src/b.fl', 1)],
        )

    def test_invalid_format_and_color_flags(self):
        self.main.write_text('pub fn main() -> Int { 0 }\n')
        for flags in (
            ('check', '--format', 'xml'),
            ('check', '--format'),
            ('check', '--format', 'json', '--format', 'compact'),
            ('check', '--color', 'rainbow'),
            ('check', '--color=always', '--color=never'),
            ('check', '--max-errors', 'abc'),
            ('check', '--max-errors', '-1'),
            ('check', '--max-errors'),
            ('check', '--max-errors=2', '--max-errors=3'),
        ):
            with self.subTest(flags=flags):
                err = self.run_cli(*flags, status=2).stderr
                self.assertIn('usage: flint check', err)


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
