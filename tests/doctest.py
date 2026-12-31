"""Verify standard-library documentation coverage and test all doc examples.

Usage: python3 tests/doctest.py path/to/flint
"""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
STDLIB_DIR = ROOT / 'src'
DECL_RE = re.compile(r'^pub\s+(?:opaque\s+)?(fn|type|const)\s+([A-Za-z_][A-Za-z0-9_]*)')
TOP_LEVEL_RE = re.compile(r'^(?:pub\s+)?(?:opaque\s+)?(?:type|fn|const)\b|^@')


def strip_doc_prefix(line, prefix):
    body = line[len(prefix):]
    return body[1:] if body.startswith(' ') else body


def parse_doc_file(path):
    """Extract module doc, documented public declarations, and fenced flint blocks."""
    lines = path.read_text().splitlines()
    has_module_doc = False
    missing_docs = []
    missing_examples = []
    detached_docs = []
    blocks = []

    doc_lines = []
    in_attrs = False
    for lineno, raw in enumerate(lines, 1):
        s = raw.strip()
        if s.startswith('////'):
            has_module_doc = True
            continue
        if s.startswith('///'):
            doc_lines.append(strip_doc_prefix(s, '///'))
            continue
        if s == '':
            continue
        if s.startswith('//'):
            if doc_lines and not in_attrs:
                detached_docs.append(f'{path.relative_to(ROOT)}:{lineno}')
            doc_lines = []
            in_attrs = False
            continue
        if s.startswith('@'):
            # Attributes can share a line with the declaration (`@no_suspend pub fn ...`).
            rest = re.sub(r'^(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s*)+', '', s)
            if not rest:
                in_attrs = True
                continue
            s = rest
        m = DECL_RE.match(s)
        if m:
            kind, name = m.group(1), m.group(2)
            rel = f'{path.relative_to(ROOT)}:{lineno}'
            if not doc_lines:
                missing_docs.append(f'{rel}: pub {kind} {name}')
            elif kind in ('fn', 'const') and '```flint' not in '\n'.join(doc_lines):
                missing_examples.append(f'{rel}: pub {kind} {name}')
        doc_lines = []
        in_attrs = False

    # Extract fenced code blocks from consecutive //// or /// runs.
    in_fence = False
    fence_info = ''
    fence_start = 0
    fence_lines = []
    fence_kind = ''
    for lineno, raw in enumerate(lines, 1):
        s = raw.strip()
        prefix = '////' if s.startswith('////') else ('///' if s.startswith('///') else None)
        if prefix is None or (in_fence and prefix != fence_kind):
            if in_fence:
                raise AssertionError(f'unclosed code fence at {path.relative_to(ROOT)}:{fence_start}')
            if prefix is None:
                continue
        text = strip_doc_prefix(s, prefix)
        if not in_fence:
            if text.startswith('```'):
                in_fence = True
                fence_info = text[3:].strip()
                fence_start = lineno
                fence_lines = []
                fence_kind = prefix
        else:
            if text.startswith('```'):
                if fence_info.startswith('flint'):
                    tags = fence_info.split()[1:]
                    blocks.append({
                        'path': path,
                        'rel': str(path.relative_to(ROOT)),
                        'line': fence_start,
                        'no_run': 'no_run' in tags,
                        'code': '\n'.join(fence_lines),
                    })
                in_fence = False
            else:
                fence_lines.append(text)
    if in_fence:
        raise AssertionError(f'unclosed code fence at {path.relative_to(ROOT)}:{fence_start}')

    return {
        'has_module_doc': has_module_doc,
        'missing_docs': missing_docs,
        'missing_examples': missing_examples,
        'detached_docs': detached_docs,
        'blocks': blocks,
    }


def wrap_example(code):
    """Turn a doc code block into a standalone Flint module exposing `pub fn run()`."""
    imports = []
    top_decls = []
    body = []
    lines = code.splitlines()
    i = 0
    while i < len(lines):
        line = lines[i]
        stripped = line.strip()
        if stripped.startswith('import '):
            imports.append(line)
            i += 1
            continue
        if TOP_LEVEL_RE.match(line):
            # Capture top-level item (single line or brace-delimited block).
            depth = line.count('{') - line.count('}')
            top_decls.append(line)
            i += 1
            while i < len(lines) and depth > 0:
                top_decls.append(lines[i])
                depth += lines[i].count('{') - lines[i].count('}')
                i += 1
            continue
        body.append(line)
        i += 1

    # Trim leading/trailing blank lines from body.
    while body and not body[0].strip():
        body.pop(0)
    while body and not body[-1].strip():
        body.pop()

    parts = []
    if imports:
        parts.append('\n'.join(imports))
    if top_decls:
        parts.append('\n'.join(top_decls))
    indented = '\n'.join(('  ' + l) if l.strip() else '' for l in body)
    if indented:
        parts.append(f'@native_only pub fn run() -> Nil {{\n{indented}\n  Nil\n}}')
    else:
        parts.append('@native_only pub fn run() -> Nil { Nil }')
    return '\n\n'.join(parts) + '\n'


def module_id(block, index):
    stem = block['rel'].removeprefix('src/').removesuffix('.fl').replace('/', '_')
    return f'd_{index:03d}_{stem}_{block["line"]}'


def needs_group(block):
    code = block['code']
    if re.search(r'(?m)^import\s+raylib\b', code):
        return 'raylib'
    if re.search(r'(?m)^import\s+(?:sqlite|flint/lookup)\b', code):
        return 'sqlite'
    return 'core'


class StdlibDocs(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.files = sorted(STDLIB_DIR.rglob('*.fl'))
        cls.parsed = {p: parse_doc_file(p) for p in cls.files}
        cls.blocks = [b for p in cls.files for b in cls.parsed[p]['blocks']]

    def test_coverage(self):
        self.assertGreaterEqual(len(self.files), 30)
        missing_mod = [str(p.relative_to(ROOT)) for p, info in self.parsed.items() if not info['has_module_doc']]
        missing_docs = [item for info in self.parsed.values() for item in info['missing_docs']]
        missing_ex = [item for info in self.parsed.values() for item in info['missing_examples']]
        detached = [item for info in self.parsed.values() for item in info['detached_docs']]
        self.assertEqual(missing_mod, [], f'modules missing //// docs: {missing_mod}')
        self.assertEqual(missing_docs, [], f'public declarations missing /// docs: {missing_docs}')
        self.assertEqual(missing_ex, [], f'public functions/constants missing ```flint examples: {missing_ex}')
        self.assertEqual(detached, [], f'plain // comment detaching /// docs: {detached}')

    def run_group(self, name, blocks, *, extra_toml='', check_only=False, env_extra=None):
        with tempfile.TemporaryDirectory(prefix=f'flint-doctest-{name}-') as tmp:
            project = Path(tmp)
            src = project / 'src'
            src.mkdir()
            (project / 'flint.toml').write_text(
                f'name = "doctest_{name}"\nversion = "0.1.0"\n' + extra_toml
            )
            mod_names = []
            runnable_mods = []
            mod_map = {}
            for idx, block in enumerate(blocks):
                mid = module_id(block, idx)
                mod_names.append(mid)
                mod_map[mid] = f'{block["rel"]}:{block["line"]}'
                if not block['no_run']:
                    runnable_mods.append(mid)
                (src / f'{mid}.fl').write_text(wrap_example(block['code']))

            imports = '\n'.join(f'import {m}' for m in mod_names)
            calls = '\n'.join(f'  {m}.run()' for m in runnable_mods)
            # Reference no_run modules too so every doc block is type-checked.
            no_run_refs = '\n'.join(
                f'  let _ = {m}.run' for m in mod_names if m not in runnable_mods
            )
            main_body = '\n'.join(part for part in (calls, no_run_refs, '  Nil') if part)
            (src / 'main.fl').write_text(
                f'{imports}\n\n@native_only pub fn main() -> Nil {{\n{main_body}\n}}\n'
            )

            env = dict(os.environ, FLINT_WORKERS='2')
            if env_extra:
                env.update(env_extra)
            cmd = [FLINT, 'check' if check_only else 'build']
            built = subprocess.run(cmd, cwd=project, env=env, capture_output=True, text=True, timeout=180)
            if built.returncode != 0:
                # Annotate compiler errors with original stdlib file:line.
                diag = built.stderr
                for mid, orig in mod_map.items():
                    if mid in diag:
                        diag += f'\n  [{mid} came from {orig}]'
                self.fail(f'{name} {"check" if check_only else "build"} failed:\n{diag}')

            if check_only or not runnable_mods:
                return

            with tempfile.TemporaryDirectory(prefix=f'flint-doctest-run-{name}-') as work:
                ran = subprocess.run(
                    [project / f'build/doctest_{name}'],
                    cwd=work,
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=60,
                )
                if ran.returncode != 0:
                    diag = ran.stderr + ran.stdout
                    for mid, orig in mod_map.items():
                        if mid in diag:
                            diag += f'\n  [{mid} came from {orig}]'
                    self.fail(f'{name} doctest execution failed (exit {ran.returncode}):\n{diag}')

    def test_core_examples(self):
        blocks = [b for b in self.blocks if needs_group(b) == 'core']
        self.assertGreater(len(blocks), 400)
        self.run_group('core', blocks)

    def test_sqlite_examples(self):
        blocks = [b for b in self.blocks if needs_group(b) == 'sqlite']
        self.assertGreater(len(blocks), 0)
        self.run_group(
            'sqlite',
            blocks,
            extra_toml='\n[c.sqlite]\nheaders = ["sqlite3.h"]\nlink = ["sqlite3"]\n',
        )

    def test_raylib_examples(self):
        blocks = [b for b in self.blocks if needs_group(b) == 'raylib']
        self.assertGreater(len(blocks), 0)
        with tempfile.TemporaryDirectory(prefix='flint-raylib-hdr-') as hdr:
            (Path(hdr) / 'raylib.h').write_text('void InitWindow(int, int, const char *);\n')
            cpath = os.environ.get('CPATH', '')
            env_extra = {'CPATH': f'{hdr}:{cpath}' if cpath else hdr}
            self.run_group(
                'raylib',
                blocks,
                extra_toml='\n[c.raylib]\nheaders = ["raylib.h"]\nlink = ["raylib"]\n',
                check_only=True,
                env_extra=env_extra,
            )


if __name__ == '__main__':
    FLINT = Path(sys.argv.pop(1)).resolve()
    unittest.main()
