"""Linux stdio latency: python3 bench/editor.py path/to/flint [path/to/front]"""

import json
import os
from pathlib import Path
import re
from select import select
import shutil
from statistics import median
import sys
from tempfile import TemporaryDirectory
from time import perf_counter_ns

from environment import report_environment
from frontend import generate, ROOT
from incremental import resident


def send(proc, method, params, **fields):
    body = json.dumps(dict(jsonrpc='2.0', method=method, params=params, **fields)).encode()
    proc.stdin.write(f'Content-Length: {len(body)}\r\n\r\n'.encode() + body)
    proc.stdin.flush()


def receive(proc):
    # Keep coalesced notifications in our own buffer: select() cannot see
    # bytes prefetched by a BufferedReader, especially with multiple open files.
    if not hasattr(proc, '_editor_buffer'):
        proc._editor_buffer = bytearray()
    data = proc._editor_buffer
    deadline = perf_counter_ns() + 30_000_000_000
    while True:
        end = data.find(b'\r\n\r\n')
        if end >= 0:
            header = bytes(data[:end])
            assert header.startswith(b'Content-Length: '), header
            size = int(header.split(b':')[1])
            if len(data) >= end + 4 + size:
                body = bytes(data[end + 4:end + 4 + size])
                del data[:end + 4 + size]
                return json.loads(body)
        remaining = (deadline - perf_counter_ns()) / 1e9
        if remaining <= 0 or not select([proc.stdout], [], [], remaining)[0]:
            raise TimeoutError(proc.args)
        chunk = os.read(proc.stdout.fileno(), 65536)
        if not chunk:
            raise EOFError(f'LSP closed its output: {proc.args}')
        data.extend(chunk)


def diagnostic(proc, uri, version, kind='valid'):
    while True:
        message = receive(proc)
        assert message.get('method') == 'textDocument/publishDiagnostics', message
        report = message['params']
        if (report['uri'], report.get('version')) != (uri, version):
            assert not report['diagnostics'], report
            continue  # An edit can also republish a dependent file's diagnostics.
        errors = report['diagnostics']
        if kind == 'type-error':
            assert len(errors) == 1 and 'type mismatch' in errors[0]['message'], report
        elif kind == 'incomplete':
            assert errors, report
        else:
            assert not errors, report
        return


def response(proc, request_id):
    while True:
        message = receive(proc)
        if message.get('method') == 'textDocument/publishDiagnostics':
            continue
        assert message.get('id') == request_id and 'result' in message, message
        return message['result']


def target_position(source, target):
    module, _, name = target.rpartition('.')
    prefix = source[:source.rindex(target) + len(target) - len(name)]
    return module, name, {'line': prefix.count('\n'), 'character': len(prefix.split('\n')[-1])}


def validate_tokens(result, text, legend, position, name, probe):
    data = result['data']
    assert data and len(data) % 5 == 0, result
    lines = text.splitlines()
    line = character = 0
    previous_end = (0, 0)
    found = set()
    for i in range(0, len(data), 5):
        delta, column, length, token_type, modifiers = data[i:i + 5]
        assert all(isinstance(value, int) and value >= 0 for value in data[i:i + 5]), data[i:i + 5]
        line += delta
        character = column if delta else character + column
        assert line < len(lines) and length > 0 and token_type < len(legend['tokenTypes']), data[i:i + 5]
        encoded = lines[line].encode('utf-16-le')
        assert (line, character) >= previous_end and 2 * (character + length) <= len(encoded), data[i:i + 5]
        spelling = encoded[2 * character:2 * (character + length)].decode('utf-16-le')
        previous_end = line, character + length
        if legend['tokenTypes'][token_type] == 'function':
            if (line, character, spelling) == (position['line'], position['character'], name):
                found.add(name)
            if spelling == probe:
                declaration = legend['tokenModifiers'].index('declaration')
                assert modifiers & (1 << declaration), (spelling, modifiers)
                found.add(probe)
    assert found == {name, probe}, (name, probe, found)


def measure_after_edits(compiler, project, command, target):
    """Replay the same edits in one independent session per first request kind."""
    path = project / 'src/main.fl'
    source = path.read_text()
    module, name, _ = target_position(source, target)
    dependency = project / 'src' / f'{module}.fl' if module else None
    original = dependency.read_text() if dependency else None
    kinds = ['valid', 'type-error', 'incomplete', 'repair']
    if dependency:
        kinds += ['disk-dependency', 'unsaved-dependency']
    else:
        print('after-edit dependency cases: skipped (single-source C fixture)')
    for method in ('definition', 'completion', 'semanticTokens/full'):
        if dependency:
            dependency.write_text(original)
        print('after-edit first request:', method, flush=True)
        try:
            with resident(compiler, project, command) as proc:
                send(proc, 'initialize', {'capabilities': {}, 'rootUri': project.as_uri()}, id=1)
                initialized = response(proc, 1)
                legend = initialized['capabilities']['semanticTokensProvider']['legend']
                send(proc, 'initialized', {})
                send(proc, 'textDocument/didOpen', {'textDocument': {
                    'uri': path.as_uri(), 'languageId': 'flint', 'version': 1, 'text': source}})
                diagnostic(proc, path.as_uri(), 1)
                version = 1
                dependency_open = False
                disk_text = original
                rows = {kind: [] for kind in kinds}
                # Three observations, no discarded warm-up; every edit is unique.
                # Repair immediately follows incomplete input in every round.
                for repetition in range(3):
                    for kind in kinds:
                        version += 1
                        probe = f'{name}_editor_probe_{version}'
                        value = 'False' if kind == 'type-error' else str(version)
                        text = '\n' * version + source + f'\nfn {probe}() -> Int {{ {value} }}\n'
                        if kind == 'incomplete':
                            text += '\nfn unfinished_editor_probe() -> Int { (\n'
                        if kind == 'disk-dependency' and dependency_open:
                            send(proc, 'textDocument/didClose', {'textDocument': {'uri': dependency.as_uri()}})
                            diagnostic(proc, dependency.as_uri(), None)
                            dependency_open = False
                        # Prepare disk contents before the timer, then deliver a
                        # watcher notification as a client would after a save.
                        if kind == 'disk-dependency':
                            disk_text = '\n' * version + original + f'\npub fn {probe}() -> Int {{ {version} }}\n'
                            dependency.write_text(disk_text)
                        edit_start = perf_counter_ns()
                        if kind == 'disk-dependency':
                            send(proc, 'workspace/didChangeWatchedFiles', {'changes': [
                                {'uri': dependency.as_uri(), 'type': 2}]})
                        if kind == 'unsaved-dependency':
                            dependency_text = '\n' * (version + 10) + original + f'\npub fn {probe}() -> Int {{ {version} }}\n'
                            doc = {'uri': dependency.as_uri(), 'version': version}
                            if dependency_open:
                                send(proc, 'textDocument/didChange', {'textDocument': doc,
                                     'contentChanges': [{'text': dependency_text}]})
                            else:
                                send(proc, 'textDocument/didOpen', {'textDocument': dict(
                                    doc, languageId='flint', text=dependency_text)})
                                dependency_open = True
                            diagnostic(proc, dependency.as_uri(), version)
                        send(proc, 'textDocument/didChange', {'textDocument': {
                            'uri': path.as_uri(), 'version': version}, 'contentChanges': [{'text': text}]})
                        diagnostic(proc, path.as_uri(), version, kind)
                        checked = perf_counter_ns()
                        _, _, position = target_position('\n' * version + source, target)
                        # No definition/hover/etc. may precede this request after
                        # the edit: each method must pay its own lazy-index cost.
                        params = {'textDocument': {'uri': path.as_uri()}}
                        if method != 'semanticTokens/full':
                            params['position'] = dict(position, character=position['character'] + 1)
                        start = perf_counter_ns()
                        send(proc, 'textDocument/' + method, params, id=version)
                        result = response(proc, version)
                        finished = perf_counter_ns()
                        dest = dependency or path
                        dest_text = (dependency_text if dependency_open else disk_text) if dependency else text
                        if method == 'definition':
                            loc = result
                            if isinstance(loc, list):
                                loc, = loc
                            prefix = dest_text[:dest_text.index('fn ' + name + '(') + 3]
                            expected = {'line': prefix.count('\n'), 'character': len(prefix.split('\n')[-1])}
                            assert loc['uri'] == dest.as_uri() and loc['range']['start'] == expected, (kind, loc, expected)
                        elif method == 'completion':
                            items = result['items'] if isinstance(result, dict) else result
                            labels = {item['label'] for item in items}
                            assert name in labels, (kind, name, labels)
                            # New names in the current module or changed import
                            # distinguish a fresh completion from a stale cache.
                            if not module or kind in ('disk-dependency', 'unsaved-dependency'):
                                assert probe in labels, (kind, probe, labels)
                        else:
                            validate_tokens(result, text, legend, position, name, probe)
                        rows[kind].append({'check_ms': (checked - edit_start) / 1e6,
                                           'request_ms': (finished - start) / 1e6,
                                           'edit_to_result_ms': (finished - edit_start) / 1e6})
                for kind, samples in rows.items():
                    print('after-edit', method, kind, json.dumps({
                        'samples': samples,
                        'median_ms': {key: median(row[key] for row in samples) for key in samples[0]},
                        'request_max_ms': max(row['request_ms'] for row in samples)}, sort_keys=True), flush=True)
                send(proc, 'shutdown', None, id=2)
                assert response(proc, 2) is None
                send(proc, 'exit', None)
        finally:
            if dependency:
                dependency.write_text(original)
        assert not (project / 'build').exists() and path.read_text() == source


def expected_sites(src, target):
    # Each fixture uses direct calls, one definition and no aliased imports.
    module, _, name = target.rpartition('.')
    sites = []
    for file in src.glob('*.fl'):
        pattern = re.escape(target)
        if module and file.stem == module:
            pattern = 'fn ' + name
        for line, text in enumerate(file.read_text().splitlines()):
            for match in re.finditer(r'\b' + pattern + r'\(', text):
                end = len(text[:match.end() - 1].encode('utf-16-le')) // 2
                sites.append((file.as_uri(), line, end - len(name), line, end))
    assert len(sites) >= 2, sites
    return sorted(sites)


def validate_sites(result, expected, new_name=None):
    if new_name:
        edits = result['changes']
        assert all(group and all(e['newText'] == new_name for e in group) for group in edits.values()), edits
        ranges = [(uri, edit['range']) for uri, group in edits.items() for edit in group]
    else:
        ranges = [(loc['uri'], loc['range']) for loc in result]
    actual = sorted((uri, span['start']['line'], span['start']['character'],
                     span['end']['line'], span['end']['character']) for uri, span in ranges)
    assert actual == expected, (actual, expected)


def measure_diagnostics(proc, path, source, module, version):
    uri = path.as_uri()

    def change(file_uri, version, text):
        send(proc, 'textDocument/didChange', {'textDocument': {'uri': file_uri, 'version': version},
                                              'contentChanges': [{'text': text}]})

    samples = {'incomplete': [], 'unchanged': []}
    for i in range(21):
        version += 1
        text = source + f'\nfn unfinished_editor_probe() -> Int {{ {version} + (\n'
        start = perf_counter_ns()
        change(uri, version, text)
        diagnostic(proc, uri, version, 'incomplete')
        samples['incomplete'].append((perf_counter_ns() - start) / 1e6)
        version += 1
        change(uri, version, source)
        diagnostic(proc, uri, version)
        version += 1
        start = perf_counter_ns()
        change(uri, version, source)
        diagnostic(proc, uri, version)
        samples['unchanged'].append((perf_counter_ns() - start) / 1e6)

    if module:
        dependency = path.with_name(module + '.fl')
        original = dependency.read_text()
        dep_uri = dependency.as_uri()
        signature = original + '\npub fn editor_signature() -> '
        send(proc, 'textDocument/didOpen', {'textDocument': {'uri': dep_uri, 'languageId': 'flint',
                                             'version': 1, 'text': signature + 'Int { 0 }\n'}})
        diagnostic(proc, dep_uri, 1)
        samples.update({'two-unsaved': [], 'second-caller': [], 'signature-error': [], 'signature-repair': []})
        dep_version = 1
        for i in range(21):
            version += 1
            text = source + f'\nfn editor_caller() -> Int {{ {module}.editor_signature() + {version} }}\n'
            start = perf_counter_ns()
            change(uri, version, text)
            diagnostic(proc, uri, version)
            samples['two-unsaved'].append((perf_counter_ns() - start) / 1e6)
            version += 1
            text = source + f'\nfn editor_caller() -> Int {{ {module}.editor_signature() + {version} }}\n'
            start = perf_counter_ns()
            change(uri, version, text)
            diagnostic(proc, uri, version)
            samples['second-caller'].append((perf_counter_ns() - start) / 1e6)
            # Only the imported buffer changes. Both servers publish the
            # caller's new error (or its clearance) before the edited file.
            for kind, body in [('signature-error', f'Bool {{ {version} == 0 }}\n'),
                               ('signature-repair', f'Int {{ {version} }}\n')]:
                dep_version += 1
                updated = signature + body
                start = perf_counter_ns()
                change(dep_uri, dep_version, updated)
                diagnostic(proc, uri, version, 'type-error' if kind == 'signature-error' else 'valid')
                diagnostic(proc, dep_uri, dep_version)
                samples[kind].append((perf_counter_ns() - start) / 1e6)
        assert dependency.read_text() == original
    for kind, values in samples.items():
        print(f'{kind} median / p95: {median(values[1:]):.2f} / {sorted(values[1:])[18]:.2f} ms')


def measure(compiler, project, command, target):
    path = project / 'src/main.fl'
    source = path.read_text()
    uri = path.as_uri()
    start = perf_counter_ns()
    with resident(compiler, project, command) as proc:
        send(proc, 'initialize', {'capabilities': {}, 'rootUri': project.as_uri()}, id=1)
        assert receive(proc)['id'] == 1
        send(proc, 'initialized', {})
        send(proc, 'textDocument/didOpen', {'textDocument': {
            'uri': uri, 'languageId': 'flint', 'version': 1, 'text': source}})
        report = receive(proc)['params']
        assert report['uri'] == uri and not report['diagnostics'], report
        print(f'launch to first check: {(perf_counter_ns() - start) / 1e6:.2f} ms')
        samples = {'error': [], 'repair': []}
        for version in range(2, 44):
            kind = 'repair' if version % 2 else 'error'
            value = str(version) if kind == 'repair' else 'False'
            text = source + f'\nfn edit_probe() -> Int {{ {value} }}\n'
            start = perf_counter_ns()
            send(proc, 'textDocument/didChange', {'textDocument': {'uri': uri, 'version': version},
                                                  'contentChanges': [{'text': text}]})
            report = receive(proc)['params']
            elapsed = (perf_counter_ns() - start) / 1e6
            assert (report['uri'], report['version']) == (uri, version), report
            errors = report['diagnostics']
            if kind == 'error':
                assert len(errors) == 1 and 'type mismatch' in errors[0]['message'], report
            else:
                assert not errors, report
            if version >= 4:
                samples[kind].append(elapsed)
        # Keep lazy indexing out of the edit loop and measure its first use.
        module, _, name = target.rpartition('.')
        prefix = source[:source.rindex(target) + len(target) - len(name)]
        position = {'line': prefix.count('\n'), 'character': len(prefix.split('\n')[-1]) + 1}
        dest = project / 'src' / f'{module}.fl' if module else path
        lines = dest.read_text().splitlines()
        times = []
        for i in range(21):
            start = perf_counter_ns()
            send(proc, 'textDocument/definition', {'textDocument': {'uri': uri}, 'position': position}, id=i + 3)
            reply = receive(proc)
            times.append((perf_counter_ns() - start) / 1e6)
            assert reply['id'] == i + 3, reply
            loc = reply['result']
            if isinstance(loc, list):
                loc, = loc
            assert loc['uri'] == dest.as_uri() and name in lines[loc['range']['start']['line']], loc
        print(f'definition first / warm median / p95: {times[0]:.2f} / {median(times[1:]):.2f} / {sorted(times[1:])[18]:.2f} ms')
        # Rename is the first cross-file search. Don't apply the edits.
        sites = expected_sites(path.parent, target)
        for method in ('completion', 'hover', 'rename', 'references'):
            params = {'textDocument': {'uri': uri}, 'position': position}
            if method == 'rename':
                params['newName'] = name + '_renamed'
            elif method == 'references':
                params['context'] = {'includeDeclaration': True}
            times = []
            for i in range(21):
                start = perf_counter_ns()
                send(proc, 'textDocument/' + method, params, id=i + 24)
                reply = receive(proc)
                times.append((perf_counter_ns() - start) / 1e6)
                assert reply['id'] == i + 24, reply
                result = reply['result']
                if method == 'completion':
                    items = result['items'] if isinstance(result, dict) else result
                    assert any(item['label'] == name for item in items), items
                elif method == 'hover':
                    assert name in str(result['contents']), result
                else:
                    validate_sites(result, sites, params.get('newName'))
            warm = f'{median(times[1:]):.2f} / {sorted(times[1:])[18]:.2f} ms'
            if method == 'rename':
                print(f'rename first / warm median / p95: {times[0]:.2f} / {warm}')
            else:
                print(f'{method} warm median / p95: {warm}')
        measure_diagnostics(proc, path, source, module, version)
        send(proc, 'shutdown', None, id=2)
        assert receive(proc) == {'jsonrpc': '2.0', 'id': 2, 'result': None}
        send(proc, 'exit', None)
    for kind, values in samples.items():
        print(f'{kind} median / p95: {median(values):.2f} / {sorted(values)[18]:.2f} ms')
    assert not (project / 'build').exists() and path.read_text() == source


if __name__ == '__main__':
    servers = [(Path(sys.argv[1]).resolve(), 'lsp')]
    if len(sys.argv) > 2:
        servers.append((Path(sys.argv[2]).resolve(), '--lsp'))
    for compiler, _ in servers:
        report_environment(compiler)
    print('Warm timings: 1 warm-up + 20 samples. Rename is the first cross-file search, before references.')
    print('Two-unsaved and second-caller edit the caller twice; signature-error and signature-repair edit only its unsaved import.')
    print('After-edit: 3 unique edits per case/method;')
    print('independent sessions for definition, completion and semantic tokens; no preceding navigation request.')
    print('check_ms includes edit delivery and diagnostics; request_ms is the first request after diagnostics;')
    print('edit_to_result_ms includes both. Disk writes are prepared outside timers; filesystem stays warm.')
    for case, target in [('examples/receipt', 'pricing.calculate_tax'), ('compiler', 'resolve.manifest'),
                         ('generated', 'part_0.add_0'), ('examples/directory', 'find_user')]:
        print(case)
        with TemporaryDirectory() as tmp:
            project = Path(tmp).resolve()
            if case == 'generated':
                generate(project)
            else:
                shutil.copy(ROOT / case / 'flint.toml', project)
                shutil.copytree(ROOT / case / 'src', project / 'src')
            for compiler, command in servers:
                if case == 'examples/directory' and command == '--lsp':
                    continue  # front rejects C imports before type checking.
                print(compiler.name, command)
                measure(compiler, project, command, target)
                measure_after_edits(compiler, project, command, target)
